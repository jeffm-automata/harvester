#!/bin/bash
# Offline test of harvester-rke2-label.path/.service in the harvester-host extension: RKE2's files are labelled when
# Rancher's RKE2 installer rewrites /opt/rke2/bin, not only at the next RKE2 start (60-selinux-label.conf).
# Uses systemd-analyze verify when the host has it (with a stub restorecon in a scratch root).
# Run: bash package/harvester-os-e3/extension/tests/rke2-label-path-test.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
EXT="$(cd "$HERE/.." && pwd)"
TOP="$(cd "$EXT/../../.." && pwd)"
SYS="$EXT/files/usr/lib/systemd/system"
P="$SYS/harvester-rke2-label.path"
S="$SYS/harvester-rke2-label.service"
PASS=0 FAIL=0
ok() { PASS=$((PASS+1)); echo "PASS $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
T=$(mktemp -d "${TMPDIR:-$HERE}/rke2-label.XXXXXX")
trap 'case "$T" in */rke2-label.??????) rm -rf -- "$T" ;; esac' EXIT

# value <file> <key>: the values of key= lines (comments aside), one per line
value() { sed -n "s/^$2=//p" "$1"; }
# section <file> <name>: the lines of one [section]
section() { awk -v s="[$2]" '/^\[/{on=($0==s); next} on && !/^#/ && NF' "$1"; }

# 1. the units are in the extension's files and enabled statically
check "1 path unit shipped" [ -f "$P" ]
check "1 service shipped" [ -f "$S" ]
check "1 path unit enabled for multi-user.target (ensure-sysext.service restarts it after the merge)" \
    [ "$(readlink "$SYS/multi-user.target.wants/harvester-rke2-label.path" 2>/dev/null)" = ../harvester-rke2-label.path ]
check "1 not linked to paths.target (reached before the extension is merged)" \
    [ ! -e "$SYS/paths.target.wants/harvester-rke2-label.path" ]
check "1 service not enabled by itself (started only by the path unit)" \
    [ -z "$(find "$SYS" -path '*.wants/harvester-rke2-label.service' 2>/dev/null)" ]
# systemd counts only links in /etc and /run as "enabled"; a unit with an [Install] section that is linked only under
# /usr/lib reads "disabled" although it runs (L84 F-3). Without an [Install] section it reads "static".
for u in harvester-rke2-label.path harvester-host-setup.service; do
    check "1 $u has no [Install] section (enabled statically by its link)" \
        bash -c '! grep -q "^\[Install\]" "$1"' _ "$SYS/$u"
done

# 2. what the path unit watches
check "2 watches /opt/rke2/bin for changes (create, close after write, rename, attribute)" \
    [ "$(value "$P" PathChanged)" = /opt/rke2/bin ]
check "2 one watched path only" [ "$(grep -c '^Path[A-Za-z]*=' "$P")" = 1 ]
check "2 starts harvester-rke2-label.service" [ "$(value "$P" Unit)" = harvester-rke2-label.service ]
check "2 waits for the /opt bind mount" [ "$(value "$P" RequiresMountsFor)" = /opt/rke2/bin ]
check "2 only with the extension merged" \
    [ "$(value "$P" ConditionPathExists)" = /usr/lib/extension-release.d/extension-release.harvester-host ]

# 3. what the service runs: the relabel the RKE2 units run before every start, nothing else
check "3 oneshot" [ "$(value "$S" Type)" = oneshot ]
check "3 one command" [ "$(grep -c '^Exec' "$S")" = 1 ]
cmd=$(value "$S" ExecStart)
check "3 restorecon -R -i /opt/rke2, failure ignored" [ "$cmd" = "-/usr/sbin/restorecon -R -i /opt/rke2" ]
check "3 no -F (only labels that differ are written, so its own relabel ends the chain)" \
    bash -c '! printf "%s" "$1" | grep -qE "(^| )-[A-Za-z]*F"' _ "$cmd"
for u in rke2-server rke2-agent; do
    check "3 same command as $u's 60-selinux-label.conf" \
        [ "$(value "$SYS/$u.service.d/60-selinux-label.conf" ExecStartPre)" = "$cmd" ]
done
check "3 never restarts RKE2" bash -c '! printf "%s\n" "$1" | grep -qE "systemctl|rke2-(server|agent)"' _ "$(section "$S" Service)"
check "3 no [Install] section" bash -c '! grep -q "^\[Install\]" "$1"' _ "$S"

# 4. systemd accepts both units (when the host has systemd-analyze)
if command -v systemd-analyze >/dev/null 2>&1; then
    mkdir -p "$T/root/usr/lib/systemd/system" "$T/root/usr/sbin" "$T/root/etc"
    cp -a "$P" "$S" "$T/root/usr/lib/systemd/system/"
    printf '#!/bin/sh\nexit 0\n' > "$T/root/usr/sbin/restorecon"; chmod 755 "$T/root/usr/sbin/restorecon"
    systemd-analyze verify --root="$T/root" harvester-rke2-label.path harvester-rke2-label.service > "$T/verify" 2>&1; rc=$?
    check "4 systemd-analyze verify passes" [ "$rc" = 0 ]
    check "4 no warning" [ ! -s "$T/verify" ]
    [ -s "$T/verify" ] && cat "$T/verify"
    # the check catches a broken unit
    sed -i 's/^PathChanged=/PathChange=/' "$T/root/usr/lib/systemd/system/harvester-rke2-label.path"
    systemd-analyze verify --root="$T/root" harvester-rke2-label.path > /dev/null 2>&1; rc=$?
    check "4 a path unit without a watched path is refused" [ "$rc" != 0 ]
else
    echo "INFO 4 skipped: no systemd-analyze on this host"
fi

# 4b. what "systemctl is-enabled" prints for the extension's statically enabled units (when the host has systemctl)
if command -v systemctl >/dev/null 2>&1; then
    R="$T/enabled"
    mkdir -p "$R/usr/lib/systemd/system" "$R/etc/systemd/system"
    cp -a "$SYS/." "$R/usr/lib/systemd/system/"
    printf '[Unit]\nDescription=Multi-User System\n' > "$R/usr/lib/systemd/system/multi-user.target"
    for u in harvester-rke2-label.path harvester-host-setup.service; do
        check "4b systemctl is-enabled $u reads static" [ "$(systemctl --root="$R" is-enabled "$u" 2>&1)" = static ]
    done
    # the check tells the old unit (with [Install], linked only under /usr/lib) apart: it read "disabled"
    printf '\n[Install]\nWantedBy=multi-user.target\n' >> "$R/usr/lib/systemd/system/harvester-rke2-label.path"
    check "4b with an [Install] section the same link reads disabled" \
        [ "$(systemctl --root="$R" is-enabled harvester-rke2-label.path 2>&1)" = disabled ]
else
    echo "INFO 4b skipped: no systemctl on this host"
fi

# 5. stage-tree.sh puts both units and the link into the extension tree
mkdir -p "$T/in"
printf '#!/bin/sh\necho installer\n' > "$T/in/harvester-installer"; chmod 755 "$T/in/harvester-installer"
printf 'rancherd-bin' > "$T/in/rancherd-amd64"
echo "file://$T/in/rancherd-@ARCH@ $(sha256sum "$T/in/rancherd-amd64" | cut -d' ' -f1) usr/bin/rancherd 0755" > "$T/in/downloads.txt"
sed 's/^RANCHERD_VERSION=.*/RANCHERD_VERSION=v0.0.0-test/' "$EXT/versions.env" > "$T/in/versions.env"
env VERSIONS_ENV="$T/in/versions.env" DOWNLOADS="$T/in/downloads.txt" \
    bash "$EXT/stage-tree.sh" "$TOP" "$T/in/harvester-installer" "$T/tree" > "$T/stage.out" 2>&1; rc=$?
check "5 stage-tree.sh exits 0" [ "$rc" = 0 ]
[ "$rc" = 0 ] || tail -5 "$T/stage.out"
for f in harvester-rke2-label.path harvester-rke2-label.service; do
    check "5 tree has $f" cmp -s "$SYS/$f" "$T/tree/usr/lib/systemd/system/$f"
done
check "5 tree keeps the link" \
    [ "$(readlink "$T/tree/usr/lib/systemd/system/multi-user.target.wants/harvester-rke2-label.path" 2>/dev/null)" = ../harvester-rke2-label.path ]

echo "passed $PASS, failed $FAIL"
[ "$FAIL" = 0 ]
