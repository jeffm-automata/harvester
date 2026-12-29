#!/bin/bash
# shellcheck disable=SC2016,SC2034  # the checks are strings that ok() evaluates (they read rc)
# The host fix-ups that upgrade_node.sh runs after every confirmed trial on Elemental 3 (e3_after_confirm: e3m-convert
# carry-units, label-rke2, carry-time) on a node installed with Elemental 3 (Harvester's Elemental 3 ISO), which never
# had Elemental 1's /etc/systemd bind, and on a migrated node, which has it. Offline: e3m-convert is sourced with
# E3M_SOURCE_ONLY=1, host paths go below a temporary root (E3M_TEST_ROOT), systemctl and restorecon are stubs.
# Usage: e3m-convert-fresh-node-test.sh [harvester checkout]     exit 0 when every check passes
set -u
top="${1:-$(cd "$(dirname "$0")/../../.." && pwd)}"
conv="$top/package/upgrade/elemental3-interim/e3m-convert"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass + 1)); echo "PASS $1"; else fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/    | /' "$T/out" 2>/dev/null; fi; }

mkdir -p "$T/bin"
cat > "$T/bin/systemctl" <<'STUB'
#!/bin/sh
echo "systemctl $*" >> "$E3M_TEST_ROOT/calls"
case "$1" in is-active) exit 0 ;; is-enabled) echo enabled ;; esac
exit 0
STUB
printf '#!/bin/sh\nexit 0\n' > "$T/bin/restorecon"
chmod 755 "$T/bin/systemctl" "$T/bin/restorecon"

# run_step <root> <step function>: the step in a subshell with the fake root and an Elemental 3 command line
run_step() {
  local root="$1"; shift
  printf 'BOOT_IMAGE=/vmlinuz root=LABEL=SYSTEM rootflags=subvol=@/.snapshots/3/snapshot\n' > "$root/cmdline"
  ( export PATH="$T/bin:$PATH" E3M_TEST_ROOT="$root" E3M_CMDLINE_FILE="$root/cmdline" E3M_SOURCE_ONLY=1
    # shellcheck source=/dev/null
    . "$conv"
    "$@" ) > "$T/out" 2>&1
}

# a fresh node: COS_PERSISTENT with its persistent state directory, no old /etc/systemd
F="$T/fresh"; mkdir -p "$F/usr/local/.state/etc-rancher.bind" "$F/etc/systemd/system"
run_step "$F" step_carry_units; rc=$?
ok "fresh node: carry-units succeeds" '[ "$rc" = 0 ]'
ok "fresh node: carry-units says there is no old OS" 'grep -q "installed with Elemental 3); nothing to carry" "$T/out"'
ok "fresh node: carry-units enables and starts nothing" '[ ! -s "$F/calls" ]'
run_step "$F" step_carry_time; rc=$?
ok "fresh node: carry-time succeeds and writes nothing" '[ "$rc" = 0 ] && [ ! -e "$F/etc/chrony.d" ] && [ ! -e "$F/etc/e3m" ]'

# COS_PERSISTENT not mounted (no persistent state directory): still a stop, as before
N="$T/nomount"; mkdir -p "$N/etc/systemd/system"
run_step "$N" step_carry_units; rc=$?
ok "COS_PERSISTENT not mounted: carry-units stops with its cause" '[ "$rc" != 0 ] && grep -q "COS_PERSISTENT not mounted" "$T/out"'

# a migrated node: the old /etc/systemd with rancher-system-agent enabled; the new system lacks the unit
M="$T/migrated"; O="$M/usr/local/.state/etc-systemd.bind/system"
mkdir -p "$O/multi-user.target.wants" "$M/etc/systemd/system"
printf '[Service]\nExecStart=/usr/local/bin/rancher-system-agent\n' > "$O/rancher-system-agent.service"
ln -s ../rancher-system-agent.service "$O/multi-user.target.wants/rancher-system-agent.service"
run_step "$M" step_carry_units; rc=$?
ok "migrated node: carry-units succeeds" '[ "$rc" = 0 ]'
ok "migrated node: the unit is copied from the old OS" '[ -f "$M/etc/systemd/system/rancher-system-agent.service" ]'
ok "migrated node: the unit is enabled" 'grep -qx "systemctl enable rancher-system-agent.service" "$M/calls"'

# a migrated node whose old OS enabled nothing to carry: nothing to do, as before
E="$T/migrated-empty"; mkdir -p "$E/usr/local/.state/etc-systemd.bind/system" "$E/etc/systemd/system"
run_step "$E" step_carry_units; rc=$?
ok "migrated node without the agent enabled: nothing to do" '[ "$rc" = 0 ] && grep -q "was enabled on the old OS; nothing to do" "$T/out"'

echo "e3m-convert fresh-node test: $pass passed, $fail failed"
[ "$fail" = 0 ]
