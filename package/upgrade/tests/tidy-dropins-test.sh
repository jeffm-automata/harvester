#!/bin/bash
# shellcheck disable=SC2016,SC2034  # the checks are strings that ok() evaluates (they read rc)
# A migrated node carries Elemental 1's drop-ins of RKE2 and rancher-system-agent (override.conf, env.conf) and gets
# the C19 label drop-in from the migration; the harvester-host extension brings the same lines in its own drop-ins, so
# each line ran twice (rke2-server: 6 ExecStartPre; L81, L82). After every confirm, "e3m-convert tidy-dropins" removes
# the /etc copies whose settings the merged extension brings, and label-rke2 no longer writes the C19 drop-in where
# the extension brings it. Offline: e3m-convert is sourced with E3M_SOURCE_ONLY=1, host paths go below a temporary
# root (E3M_TEST_ROOT), systemctl and restorecon are stubs; the extension's drop-ins are the checkout's own files.
# Usage: tidy-dropins-test.sh [harvester checkout]     exit 0 when every check passes
set -u
top="${1:-$(cd "$(dirname "$0")/../../.." && pwd)}"
conv="$top/package/upgrade/elemental3-interim/e3m-convert"
ext="$top/package/harvester-os-e3/extension/files/usr/lib/systemd/system"
e1="$top/package/harvester-os/files/etc/systemd/system"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass + 1)); echo "PASS $1"; else fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/    | /' "$T/out" 2>/dev/null; fi; }

mkdir -p "$T/bin"
cat > "$T/bin/systemctl" <<'STUB'
#!/bin/sh
echo "systemctl $*" >> "$E3M_TEST_ROOT/calls"
exit 0
STUB
printf '#!/bin/sh\nexit 0\n' > "$T/bin/restorecon"
chmod 755 "$T/bin/systemctl" "$T/bin/restorecon"

# run_step <root> <kind> <command...>: in a subshell with the fake root and an Elemental 3 (or 1) command line
run_step() {
  local root="$1" kind="$2"; shift 2
  if [ "$kind" = e3 ]; then printf 'BOOT_IMAGE=/vmlinuz root=LABEL=SYSTEM rootflags=subvol=@/.snapshots/3/snapshot\n' > "$root/cmdline"
  else printf 'BOOT_IMAGE=(loop0)/boot/vmlinuz cos-img/filename=/cOS/active.img\n' > "$root/cmdline"; fi
  ( export PATH="$T/bin:$PATH" E3M_TEST_ROOT="$root" E3M_CMDLINE_FILE="$root/cmdline" E3M_SOURCE_ONLY=1
    # shellcheck source=/dev/null
    . "$conv"
    "$@" ) > "$T/out" 2>&1
}
# merged_extension <root>: the extension's unit drop-ins where systemd-sysext shows them
merged_extension() {
  mkdir -p "$1/usr/lib/systemd/system"
  cp -R "$ext"/*.service.d "$1/usr/lib/systemd/system/"
}
# migrated_etc <root>: /etc/systemd/system of a node migrated before C78 (L82 n2): carried units and drop-ins + C19's
migrated_etc() {
  local s="$1/etc/systemd/system" u
  mkdir -p "$s"
  for u in rke2-server rke2-agent rancher-system-agent; do printf '[Service]\nExecStart=/opt/x/%s\n' "$u" > "$s/$u.service"; done
  mkdir -p "$s/rke2-server.service.d" "$s/rke2-agent.service.d" "$s/rancher-system-agent.service.d"
  cp "$e1/rke2-server.service.d/override.conf" "$s/rke2-server.service.d/override.conf"
  cp "$e1/rke2-agent.service.d/override.conf" "$s/rke2-agent.service.d/override.conf"
  cp "$e1/rancher-system-agent.service.d/env.conf" "$s/rancher-system-agent.service.d/env.conf"
  # shellcheck source=/dev/null
  ( E3M_SOURCE_ONLY=1; . "$conv"; emit_rke2_label_dropin > "$s/rke2-server.service.d/$RKE2_LABEL_DROPIN"
    emit_rke2_label_dropin > "$s/rke2-agent.service.d/$RKE2_LABEL_DROPIN" )
}

# 1. a migrated node with the extension merged
M="$T/migrated"; migrated_etc "$M"; merged_extension "$M"
S="$M/etc/systemd/system"
run_step "$M" e3 step_tidy_dropins; rc=$?
ok "migrated: tidy-dropins succeeds" '[ "$rc" = 0 ]'
ok "migrated: the carried override.conf of rke2-server and rke2-agent are gone (the extension's 50-harvester.conf has their lines)" \
  '[ ! -e "$S/rke2-server.service.d/override.conf" ] && [ ! -e "$S/rke2-agent.service.d/override.conf" ]'
ok "migrated: the C19 label drop-ins are gone (the extension's 60-selinux-label.conf has their line)" \
  '[ ! -e "$S/rke2-server.service.d/e3m-c19-selinux-label.conf" ] && [ ! -e "$S/rke2-agent.service.d/e3m-c19-selinux-label.conf" ]'
ok "migrated: the carried env.conf of rancher-system-agent is gone (the extension's 50-harvester.conf has its line)" \
  '[ ! -e "$S/rancher-system-agent.service.d/env.conf" ]'
ok "migrated: the units themselves and the drop-in directories stay (carry-units does not copy again)" \
  '[ -f "$S/rke2-server.service" ] && [ -f "$S/rancher-system-agent.service" ] && [ -d "$S/rke2-server.service.d" ] && [ -d "$S/rancher-system-agent.service.d" ]'
ok "migrated: the extension's files are not touched" 'diff -r "$ext/rke2-server.service.d" "$M/usr/lib/systemd/system/rke2-server.service.d" > /dev/null'
ok "migrated: systemd reloads once" '[ "$(grep -c "systemctl daemon-reload" "$M/calls")" = 1 ]'
ok "migrated: the log names each removed file and the extension's file that has its lines" \
  'grep -q "rke2-server.service.d/override.conf (=rke2-server.service.d/50-harvester.conf)" "$T/out" && grep -q "e3m-c19-selinux-label.conf (=rke2-server.service.d/60-selinux-label.conf)" "$T/out"'
rm -f "$M/calls"; run_step "$M" e3 step_tidy_dropins; rc=$?
ok "migrated: a second run removes nothing and does not reload" '[ "$rc" = 0 ] && [ ! -e "$M/calls" ] && grep -q "no drop-in" "$T/out"'

# 2. an operator's change stays; a file of another name stays even with the same lines
O="$T/operator"; migrated_etc "$O"; merged_extension "$O"
printf 'Environment=EXTRA=1\n' >> "$O/etc/systemd/system/rke2-server.service.d/override.conf"
cp "$e1/rke2-agent.service.d/override.conf" "$O/etc/systemd/system/rke2-agent.service.d/10-mine.conf"
run_step "$O" e3 step_tidy_dropins; rc=$?
ok "an override.conf with an operator's extra line stays" '[ "$rc" = 0 ] && grep -q EXTRA=1 "$O/etc/systemd/system/rke2-server.service.d/override.conf"'
ok "a drop-in of another name stays, even with the extension's lines" '[ -f "$O/etc/systemd/system/rke2-agent.service.d/10-mine.conf" ]'
ok "the other duplicates are still removed" '[ ! -e "$O/etc/systemd/system/rke2-agent.service.d/override.conf" ]'

# 3. no extension merged: nothing is removed
N="$T/noext"; migrated_etc "$N"
run_step "$N" e3 step_tidy_dropins; rc=$?
ok "without the merged extension nothing is removed" \
  '[ "$rc" = 0 ] && [ -f "$N/etc/systemd/system/rke2-server.service.d/override.conf" ] && [ -f "$N/etc/systemd/system/rke2-server.service.d/e3m-c19-selinux-label.conf" ] && [ ! -e "$N/calls" ]'

# 4. on Elemental 1 tidy-dropins refuses, and the prepare hook's label drop-in is written as before
E="$T/e1"; mkdir -p "$E/etc/systemd/system" "$E/overlay"; merged_extension "$E"
run_step "$E" e1 step_tidy_dropins; rc=$?
ok "on Elemental 1 tidy-dropins refuses" '[ "$rc" != 0 ] && grep -q "runs on the new system" "$T/out"'
printf '[Service]\n' > "$E/overlay/rke2-server.service"
run_step "$E" e1 install_rke2_label_dropins "$E/overlay"; rc=$?
ok "on Elemental 1 (the prepare hook) the C19 drop-in is still written into the overlay" \
  '[ "$rc" = 0 ] && [ -f "$E/overlay/rke2-server.service.d/e3m-c19-selinux-label.conf" ]'

# 5. label-rke2 on a node installed with Elemental 3 (or migrated after C78): the extension's drop-in suffices
F="$T/fresh"; mkdir -p "$F/etc/systemd/system" "$F/opt/rke2/bin"; merged_extension "$F"
printf '[Service]\n' > "$F/etc/systemd/system/rke2-agent.service"
run_step "$F" e3 step_label_rke2; rc=$?
ok "label-rke2 with the merged extension writes no C19 drop-in and says so" \
  '[ "$rc" = 0 ] && [ ! -e "$F/etc/systemd/system/rke2-agent.service.d/e3m-c19-selinux-label.conf" ] && grep -q "rke2-agent.service:extension" "$T/out"'
G="$T/fresh-noext"; mkdir -p "$G/etc/systemd/system" "$G/opt/rke2/bin"
printf '[Service]\n' > "$G/etc/systemd/system/rke2-agent.service"
run_step "$G" e3 step_label_rke2; rc=$?
ok "label-rke2 without the extension still writes the C19 drop-in" '[ "$rc" = 0 ] && [ -f "$G/etc/systemd/system/rke2-agent.service.d/e3m-c19-selinux-label.conf" ]'

# 6. the job runs it after every confirm, and the comparison holds for the files Harvester ships
ok "e3_after_confirm runs tidy-dropins" 'sed -n "/^e3_after_confirm()/,/^}/p" "$top/package/upgrade/upgrade_node.sh" | grep -q "E3M_CONVERT\" tidy-dropins"'
ok "the stock Elemental 1 override.conf of rke2-server has the settings of the extension's 50-harvester.conf" \
  'diff <(grep -v "^#" "$e1/rke2-server.service.d/override.conf" | sed "/^$/d") <(grep -v "^#" "$ext/rke2-server.service.d/50-harvester.conf" | sed "/^$/d") > /dev/null'

echo "tidy-dropins test: $pass passed, $fail failed"
[ "$fail" = 0 ]
