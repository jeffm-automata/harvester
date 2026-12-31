#!/bin/bash
# shellcheck disable=SC2016,SC2034  # the checks are strings that ok() evaluates (they read rc and the case variables)
# C80: a Harvester Upgrade of a node that runs Elemental 3 brings the release's harvester-host extension to the new
# snapshot, and a fallback to the previous snapshot runs the previous extension again (e3m-convert ext-current,
# ext-prepare, ext-bind, ext-confirm and the boot unit harvester-host-extension.service).
# Part A runs the e3m-convert steps on fake node roots (E3M_TEST_ROOT; a fresh and a migrated node) and then the
# boot script they install, as each snapshot would at boot; where the host has systemd-sysext, "systemd-sysext list
# --root" shows which image systemd would merge. Offline.
# Usage: extension-on-upgrade-test.sh [harvester checkout]     exit 0 when every check passes
set -u
top="${1:-$(cd "$(dirname "$0")/../../.." && pwd)}"
conv="$top/package/upgrade/elemental3-interim/e3m-convert"
T=$(mktemp -d); [ -n "${KEEP_T:-}" ] || trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass + 1)); echo "PASS $1"; else fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/    | /' "$T/out" 2>/dev/null; fi; }

mkdir -p "$T/bin"
cat > "$T/bin/systemctl" <<'STUB'
#!/bin/sh
echo "systemctl $*" >> "${E3M_TEST_ROOT:-/nonexistent}/calls" 2>/dev/null
exit 0
STUB
printf '#!/bin/sh\nexit 0\n' > "$T/bin/restorecon"
chmod 755 "$T/bin/systemctl" "$T/bin/restorecon"

# three extension images with different content (systemd-sysext list only reads the names)
for v in A B C; do head -c 65536 /dev/zero > "$T/ext-$v.raw"; printf 'harvester-host 1.9.0-e3f.%s\n' "$v" >> "$T/ext-$v.raw"; done
shaA=$(sha256sum < "$T/ext-A.raw" | cut -d' ' -f1); shaB=$(sha256sum < "$T/ext-B.raw" | cut -d' ' -f1)
shaC=$(sha256sum < "$T/ext-C.raw" | cut -d' ' -f1)

# node <root> fresh|migrated <A|B|C>: a node with extension <v> where harv-install-e3 or migrate-hook.sh put it
node() {
  local r="$1" kind="$2" v="$3" s
  mkdir -p "$r/var/lib/extensions" "$r/etc/systemd/system/sysinit.target.wants" "$r/usr/local/.state" "$r/run" "$r/proc" "$r/usr/lib"
  echo 'ID=sles' > "$r/usr/lib/os-release"
  cp "$T/ext-$v.raw" "$r/var/lib/extensions/harvester-host.raw"
  printf '[Unit]\nDescription=Reload systemd units provided by sysexts\n' > "$r/etc/systemd/system/ensure-sysext.service"
  ln -s ../ensure-sysext.service "$r/etc/systemd/system/sysinit.target.wants/ensure-sysext.service"
  if [ "$kind" = migrated ]; then
    s="$r/usr/local/.state/etc-systemd.bind/system"; mkdir -p "$s/rke2-server.service.d"
    printf '[Service]\nExecStart=/opt/rke2/bin/rke2 server\n' > "$s/rke2-server.service"
    mkdir -p "$r/var/lib/e3m"; touch "$r/var/lib/e3m/relabel-done"
  else
    mkdir -p "$r/etc/harvester"; printf '#!/bin/sh\n' > "$r/etc/harvester/boot-commands.sh"
  fi
}
# step <root> <booted snapshot> <function> [args]: an e3m-convert step on that root, booted from that snapshot
step() {
  local r="$1" n="$2"; shift 2
  printf 'BOOT_IMAGE=/vmlinuz root=LABEL=SYSTEM rootflags=subvol=@/.snapshots/%s/snapshot quiet\n' "$n" > "$r/cmdline"
  ( export PATH="$T/bin:$PATH" E3M_TEST_ROOT="$r" E3M_CMDLINE_FILE="$r/cmdline" E3M_SOURCE_ONLY=1
    # shellcheck source=/dev/null
    . "$conv"
    "$@" ) > "$T/out" 2>&1
}
# boot <root> <snapshot>: what the installed boot script does on a boot of that snapshot (/run is empty at boot)
boot() {
  local r="$1" n="$2"
  rm -rf "$r/run/extensions"
  printf 'BOOT_IMAGE=/vmlinuz root=LABEL=SYSTEM rootflags=subvol=@/.snapshots/%s/snapshot\n' "$n" > "$r/proc/cmdline"
  if [ -f "$r/etc/harvester/host-extension-select.sh" ]; then
    EXT_SELECT_ROOT="$r" sh "$r/etc/harvester/host-extension-select.sh" > "$T/out" 2>&1
  else : > "$T/out"; fi
}
# runs <root>: which extension the boot selected: A, B, C (by content) of the link in /run/extensions, else of
# /var/lib/extensions, as systemd-sysext would take it
runs() {
  local r="$1" f="$1/var/lib/extensions/harvester-host.raw"
  if [ -L "$r/run/extensions/harvester-host.raw" ]; then f="$r$(readlink "$r/run/extensions/harvester-host.raw")"; fi
  tail -c 2 "$f" 2>/dev/null | head -c 1
}
# sysext <root>: the file systemd-sysext would merge as harvester-host, relative to the root ("-" without the tool)
have_sysext=0; command -v systemd-sysext > /dev/null 2>&1 && have_sysext=1
sysext() {
  [ "$have_sysext" = 1 ] || { echo -; return 0; }
  systemd-sysext list --root="$1" --json=short 2>/dev/null |
    python3 -I -c 'import json,sys; print(" ".join(i["path"] for i in json.load(sys.stdin) if i["name"] == "harvester-host"))' |
    sed "s|^$1||"
}
store() { ( cd "$1/var/lib/harvester-host-ext" 2>/dev/null && find . -type f | sed 's|^\./||' | LC_ALL=C sort | paste -sd' ' - ); }
live() { tail -c 2 "$1/var/lib/extensions/harvester-host.raw" | head -c 1; }

echo "== A. e3m-convert steps and the boot script"
for kind in fresh migrated; do
  R="$T/$kind"; node "$R" "$kind" A
  step "$R" 3 step_ext_current; rc=$?
  ok "$kind: ext-current prints the running extension's sha256" '[ "$rc" = 0 ] && [ "$(tail -n 1 "$T/out")" = "$shaA" ]'
  step "$R" 3 step_ext_prepare "$shaB" "$T/ext-B.raw"; rc=$?
  ok "$kind: ext-prepare succeeds" '[ "$rc" = 0 ]'
  ok "$kind: /var/lib/extensions is not written before the confirm" '[ "$(live "$R")" = A ]'
  ok "$kind: the store keeps the running extension and the release's" \
    '[ "$(store "$R")" = "$(printf "%s\n" "$shaA.raw" "$shaB.raw" pending snapshot/3 | LC_ALL=C sort | paste -sd" " -)" ]'
  ok "$kind: snapshot 3 (running, the fallback) is recorded with the running extension" '[ "$(cat "$R/var/lib/harvester-host-ext/snapshot/3")" = "$shaA" ]'
  ok "$kind: the boot unit, its enablement and its script are in the running /etc (the merge carries them)" \
    '[ -f "$R/etc/systemd/system/harvester-host-extension.service" ] && [ "$(readlink "$R/etc/systemd/system/sysinit.target.wants/harvester-host-extension.service")" = ../harvester-host-extension.service ] && [ -f "$R/etc/harvester/host-extension-select.sh" ] && [ "$(stat -c %a "$R/etc/harvester/host-extension-select.sh")" = 755 ]'
  step "$R" 3 step_ext_bind 4; rc=$?
  ok "$kind: ext-bind records snapshot 4 (the trial) with the release's extension" \
    '[ "$rc" = 0 ] && [ "$(cat "$R/var/lib/harvester-host-ext/snapshot/4")" = "$shaB" ] && [ "$(cat "$R/var/lib/harvester-host-ext/pending")" = "$shaB 3 4" ]'
  boot "$R" 4
  ok "$kind: the trial boot (snapshot 4) runs the NEW extension" '[ "$(runs "$R")" = B ]'
  ok "$kind: systemd-sysext would merge the new extension on the trial boot (or no systemd-sysext here)" \
    '[ "$have_sysext" = 0 ] || [ "$(sysext "$R")" = "/var/lib/harvester-host-ext/$shaB.raw" ]'
  boot "$R" 3
  ok "$kind: after a fallback (snapshot 3) the PREVIOUS extension runs again" '[ "$(runs "$R")" = A ]'
  ok "$kind: systemd-sysext would merge the previous extension after the fallback (or no systemd-sysext here)" \
    '[ "$have_sysext" = 0 ] || [ "$(sysext "$R")" = "/var/lib/harvester-host-ext/$shaA.raw" ]'
  boot "$R" 9
  ok "$kind: a snapshot without a record runs /var/lib/extensions" '[ ! -e "$R/run/extensions/harvester-host.raw" ] && [ "$(runs "$R")" = A ] && grep -q "no extension record" "$T/out"'
  # the confirm, on the trial boot of snapshot 4
  boot "$R" 4
  mkdir -p "$R/usr/local/e3-migration/download"; cp "$T/ext-B.raw" "$R/usr/local/e3-migration/download/harvester-host.raw"
  step "$R" 4 step_ext_confirm; rc=$?
  ok "$kind: ext-confirm succeeds" '[ "$rc" = 0 ]'
  ok "$kind: after the confirm /var/lib/extensions holds the release's extension" '[ "$(live "$R")" = B ]'
  ok "$kind: after the confirm only the previous snapshot's record and file are kept" '[ "$(store "$R")" = "$shaA.raw snapshot/3" ]'
  ok "$kind: the confirm removes the link of the running boot and the job's download" \
    '[ ! -e "$R/run/extensions/harvester-host.raw" ] && [ ! -e "$R/usr/local/e3-migration/download/harvester-host.raw" ]'
  boot "$R" 4
  ok "$kind: the confirmed snapshot boots with /var/lib/extensions (the new extension)" '[ "$(runs "$R")" = B ] && [ ! -e "$R/run/extensions/harvester-host.raw" ]'
  boot "$R" 3
  ok "$kind: a boot of the previous snapshot from the menu still runs its own extension" '[ "$(runs "$R")" = A ]'
  step "$R" 4 step_ext_confirm; rc=$?
  ok "$kind: a second ext-confirm changes nothing" '[ "$rc" = 0 ] && grep -q "no extension change pending" "$T/out" && [ "$(store "$R")" = "$shaA.raw snapshot/3" ] && [ "$(live "$R")" = B ]'
  step "$R" 4 step_ext_current
  ok "$kind: the confirmed snapshot reports the new extension" '[ "$(tail -n 1 "$T/out")" = "$shaB" ]'
  # the next Upgrade (B -> C): the store moves on by one snapshot
  step "$R" 4 step_ext_prepare "$shaC" "$T/ext-C.raw" && step "$R" 4 step_ext_bind 5 && boot "$R" 5 && step "$R" 5 step_ext_confirm; rc=$?
  ok "$kind: next Upgrade: confirmed snapshot 5 runs C, only snapshot 4's B is kept" \
    '[ "$rc" = 0 ] && [ "$(live "$R")" = C ] && [ "$(store "$R")" = "$shaB.raw snapshot/4" ]'
  boot "$R" 4
  ok "$kind: next Upgrade: snapshot 4 keeps B" '[ "$(runs "$R")" = B ]'
done
ok "fresh and migrated nodes end in the same state" \
  '[ "$(store "$T/fresh")" = "$(store "$T/migrated")" ] && cmp -s "$T/fresh/var/lib/extensions/harvester-host.raw" "$T/migrated/var/lib/extensions/harvester-host.raw" && diff -r "$T/fresh/etc/systemd/system" "$T/migrated/etc/systemd/system" > /dev/null'

# a node that runs the release's extension already: nothing is written
R="$T/same"; node "$R" fresh B
step "$R" 3 step_ext_prepare "$shaB"; rc=$?
ok "same extension: ext-prepare does nothing (no store, no unit, /var/lib/extensions unchanged)" \
  '[ "$rc" = 0 ] && grep -q "already; nothing to do" "$T/out" && [ ! -e "$R/var/lib/harvester-host-ext" ] && [ ! -e "$R/etc/systemd/system/harvester-host-extension.service" ] && [ "$(live "$R")" = B ]'

# a trial that fell back, then Upgrades again
R="$T/fallback"; node "$R" fresh A
step "$R" 3 step_ext_prepare "$shaB" "$T/ext-B.raw" && step "$R" 3 step_ext_bind 4
boot "$R" 3
step "$R" 3 step_ext_confirm; rc=$?
ok "fallback: ext-confirm on the fallen-back snapshot does nothing" \
  '[ "$rc" = 0 ] && grep -q "for snapshot 4; this boot runs snapshot 3" "$T/out" && [ "$(live "$R")" = A ] && [ -f "$R/var/lib/harvester-host-ext/pending" ]'
ok "fallback: the fallen-back snapshot runs the previous extension" '[ "$(runs "$R")" = A ]'
step "$R" 3 step_ext_prepare "$shaA"; rc=$?
ok "fallback: an Upgrade to a release with the running extension writes nothing and drops the stale pending record" \
  '[ "$rc" = 0 ] && [ ! -e "$R/var/lib/harvester-host-ext/pending" ] && [ "$(live "$R")" = A ]'
step "$R" 3 step_ext_prepare "$shaC" "$T/ext-C.raw" && step "$R" 3 step_ext_bind 5 && step "$R" 5 step_ext_confirm; rc=$?
ok "fallback: the next successful Upgrade removes the failed trial's record and file" \
  '[ "$rc" = 0 ] && [ "$(live "$R")" = C ] && [ "$(store "$R")" = "$shaA.raw snapshot/3" ]'

# a confirm whose ext-confirm did not run (it only warns): the snapshot's record still names what it runs
R="$T/noconfirm"; node "$R" migrated A
step "$R" 3 step_ext_prepare "$shaB" "$T/ext-B.raw" && step "$R" 3 step_ext_bind 4
step "$R" 4 step_ext_current
ok "without ext-confirm: the confirmed snapshot still reports (and boots) its own extension" '[ "$(tail -n 1 "$T/out")" = "$shaB" ] && boot "$R" 4 && [ "$(runs "$R")" = B ]'
step "$R" 4 step_ext_prepare "$shaC" "$T/ext-C.raw"; rc=$?
ok "without ext-confirm: the next ext-prepare records what snapshot 4 runs (B), not /var/lib/extensions (A)" \
  '[ "$rc" = 0 ] && [ "$(cat "$R/var/lib/harvester-host-ext/snapshot/4")" = "$shaB" ]'

# refusals
R="$T/bad"; node "$R" fresh A
step "$R" 3 step_ext_prepare "$shaB" "$T/ext-C.raw"; rc=$?
ok "a file with another checksum is refused and nothing is written to /etc" '[ "$rc" != 0 ] && [ ! -e "$R/etc/systemd/system/harvester-host-extension.service" ]'
step "$R" 3 step_ext_prepare "$shaB"; rc=$?
ok "a different extension without its file is refused" '[ "$rc" != 0 ]'
step "$R" 3 step_ext_prepare "$shaB" "$T/ext-B.raw" && step "$R" 3 step_ext_bind 3; rc=$?
ok "ext-bind refuses the fallback snapshot as the trial" '[ "$rc" != 0 ]'
printf 'BOOT_IMAGE=(loop0)/boot/vmlinuz cos-img/filename=/cOS/active.img\n' > "$R/cmdline"
# shellcheck source=/dev/null
( export PATH="$T/bin:$PATH" E3M_TEST_ROOT="$R" E3M_CMDLINE_FILE="$R/cmdline" E3M_SOURCE_ONLY=1; . "$conv"; step_ext_prepare "$shaB" "$T/ext-B.raw" ) > "$T/out" 2>&1; rc=$?
ok "ext-prepare refuses Elemental 1" '[ "$rc" != 0 ] && grep -q "runs on Elemental 3" "$T/out"'
# shellcheck source=/dev/null
( export E3M_SOURCE_ONLY=1; . "$conv"; check_args ext-bind ) > "$T/out" 2>&1; rc=$?
ok "ext-bind without a snapshot is a usage error" '[ "$rc" = 2 ]'

# the unit and the script themselves
U="$T/fresh/etc/systemd/system/harvester-host-extension.service"
ok "the unit runs before systemd-sysext and ensure-sysext, early, once per boot" \
  'grep -qx "DefaultDependencies=no" "$U" && grep -qx "Before=systemd-sysext.service ensure-sysext.service sysinit.target" "$U" && grep -qx "WantedBy=sysinit.target" "$U" && grep -qx "ExecStart=/bin/sh /etc/harvester/host-extension-select.sh" "$U" && grep -qx "Type=oneshot" "$U"'
ok "the boot script is valid sh" 'sh -n "$T/fresh/etc/harvester/host-extension-select.sh"'
if command -v shellcheck > /dev/null 2>&1; then
  ok "the boot script is shellcheck clean" 'shellcheck -s sh -S warning "$T/fresh/etc/harvester/host-extension-select.sh" > "$T/out" 2>&1'
fi
R="$T/badrec"; node "$R" fresh A; mkdir -p "$R/var/lib/harvester-host-ext/snapshot"
cp "$T/fresh/etc/harvester/host-extension-select.sh" "$R/etc/harvester/"
echo "../../etc/x" > "$R/var/lib/harvester-host-ext/snapshot/3"; boot "$R" 3
ok "a malformed record selects nothing (/var/lib/extensions)" '[ ! -e "$R/run/extensions/harvester-host.raw" ] && [ "$(runs "$R")" = A ]'
echo "$shaB" > "$R/var/lib/harvester-host-ext/snapshot/3"; boot "$R" 3
ok "a record whose file is missing selects nothing (/var/lib/extensions)" '[ ! -e "$R/run/extensions/harvester-host.raw" ] && [ "$(runs "$R")" = A ]'

echo "extension-on-upgrade test: $pass passed, $fail failed"
[ "$fail" = 0 ]
