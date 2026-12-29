#!/bin/bash
# Offline test of package/harvester-os-e3/extension/stage-tree.sh (downloads are file:// URLs), etc-defaults.sh and the
# package list.
# Run: bash package/harvester-os-e3/extension/tests/extension-test.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
EXT="$(cd "$HERE/.." && pwd)"
TOP="$(cd "$EXT/../../.." && pwd)"
PASS=0 FAIL=0
ok() { PASS=$((PASS+1)); echo "PASS $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
newdir() { T=$(mktemp -d "${TMPDIR:-$HERE}/ext-e3.XXXXXX"); }
cleanup_t() { [ -z "${KEEP:-}" ] || { echo "kept $T"; return 0; }; case "$T" in */ext-e3.??????) rm -rf -- "$T" ;; esac; }

inputs() { # [sha256 of rancherd]
    printf '#!/bin/sh\necho installer\n' > "$T/harvester-installer"; chmod 755 "$T/harvester-installer"
    printf 'rancherd-bin' > "$T/rancherd-amd64"
    local sum="${1:-$(sha256sum "$T/rancherd-amd64" | cut -d' ' -f1)}"
    echo "file://$T/rancherd-@ARCH@ $sum usr/bin/rancherd 0755" > "$T/downloads.txt"
    sed 's/^RANCHERD_VERSION=.*/RANCHERD_VERSION=v0.0.0-test/' "$EXT/versions.env" > "$T/versions.env"
}
stage() { env VERSIONS_ENV="$T/versions.env" DOWNLOADS="$T/downloads.txt" bash "$EXT/stage-tree.sh" "$TOP" "$T/harvester-installer" "$T/tree" > "$T/out" 2>&1; }

# 1. a complete tree
newdir; inputs
stage; rc=$?
check "1 exits 0" [ "$rc" = 0 ]
for f in usr/bin/harvester-installer usr/bin/rancherd usr/sbin/harv-install-e3 usr/bin/start-installer.sh \
         usr/sbin/harv-update-rke2-server-url usr/sbin/cos-installer-shutdown \
         usr/lib/systemd/system/rancherd.service usr/lib/systemd/system/rke2-server.service.d/50-harvester.conf \
         usr/lib/systemd/system/rke2-server.service.d/60-selinux-label.conf usr/lib/systemd/system/rke2-agent.service.d/60-selinux-label.conf \
         usr/lib/tmpfiles.d/harvester-host-var.conf usr/share/rancher/rancherd/config.yaml.d/50-defaults.yaml \
         usr/share/rancher/rancherd/config.yaml.d/91-harvester-bootstrap-repo.yaml; do
    check "1 has $f" [ -e "$T/tree/$f" ]
done
check "1 installer executable" [ -x "$T/tree/usr/bin/harvester-installer" ]
check "1 rancherd executable" [ -x "$T/tree/usr/bin/rancherd" ]
check "1 iscsid.socket enabled statically" [ "$(readlink "$T/tree/usr/lib/systemd/system/sockets.target.wants/iscsid.socket")" = ../iscsid.socket ]
check "1 rke2-shutdown required by reboot" [ -L "$T/tree/usr/lib/systemd/system/reboot.target.requires/rke2-shutdown.service" ]
check "1 rancherd NOT enabled by the extension" [ ! -e "$T/tree/usr/lib/systemd/system/multi-user.target.wants/rancherd.service" ]
check "1 cluster repo image rendered" grep -q "image: rancher/harvester-cluster-repo:v1.9.0" "$T/tree/usr/share/rancher/rancherd/config.yaml.d/91-harvester-bootstrap-repo.yaml"
check "1 nothing outside /usr" [ "$(ls "$T/tree")" = usr ]
cleanup_t

# 2. wrong sha256 of a download
newdir; inputs 0000000000000000000000000000000000000000000000000000000000000000
stage; rc=$?
check "2 refused" [ "$rc" != 0 ]
check "2 says why" grep -q "does not match its sha256" "$T/out"
check "2 no partial file left" [ ! -e "$T/tree/usr/bin/rancherd.part" ]
cleanup_t

# 3. sha256 not filled in
newdir; inputs -
stage; rc=$?
check "3 refused without a sha256" [ "$rc" != 0 ]
cleanup_t

# 4. rancherd version not set
newdir; inputs
sed -i 's/^RANCHERD_VERSION=.*/RANCHERD_VERSION=/' "$T/versions.env"
sed -i 's|rancherd-@ARCH@|rancherd-@RANCHERD_VERSION@-@ARCH@|' "$T/downloads.txt"
stage; rc=$?
check "4 refused without RANCHERD_VERSION" [ "$rc" != 0 ]
check "4 says which" grep -q "RANCHERD_VERSION is not set" "$T/out"
cleanup_t

# 5. a non-empty tree directory is not reused
newdir; inputs
mkdir -p "$T/tree"; echo x > "$T/tree/old"
stage; rc=$?
check "5 refused on a non-empty tree" [ "$rc" != 0 ]
check "5 old content untouched" [ -f "$T/tree/old" ]
cleanup_t

# 6. the shipped downloads.txt refuses until its sha256 is filled in
newdir; inputs
env VERSIONS_ENV="$T/versions.env" bash "$EXT/stage-tree.sh" "$TOP" "$T/harvester-installer" "$T/tree" > "$T/out" 2>&1; rc=$?
check "6 shipped downloads.txt refuses (sha256 '-')" [ "$rc" != 0 ]
check "6 says to fill it in" grep -q "fill it in" "$T/out"
cleanup_t

# 7. Harvester's LVM settings are staged and lvm2 is requested (L79 F3: the base OS has no lvmconfig/blkdeactivate)
newdir; inputs
stage; rc=$?
L="$T/tree/usr/share/harvester-host/etc/lvm/lvmlocal.conf"
check "7 exits 0" [ "$rc" = 0 ]
check "7 lvmlocal.conf staged" [ -f "$L" ]
check "7 global_filter as harvester/os2 91_lvm.yaml" grep -qxF '	global_filter = [ "r|/dev/loop.*|", "r|/dev/disk/by-path/.*longhorn.*|", "r|/dev/mapper/pvc-.*|" ]' "$L"
check "7 one global_filter setting (harv-install-e3 strips it with sed /global_filter/d)" [ "$(grep -v '^#' "$L" | grep -c global_filter)" = 1 ]
check "7 global_filter on one line" grep -q '^	global_filter = \[.*\]$' "$L"
for kv in "use_devicesfile = 0" "udev_sync = 0" "udev_rules = 0" "auto_set_activation_skip = 0"; do
    check "7 lvmlocal.conf sets $kv" grep -qxF "	$kv" "$L"
done
check "7 packages.txt requests lvm2" grep -qx lvm2 "$EXT/packages.txt"
check "7 harv-install-e3 still calls lvmconfig and blkdeactivate" grep -q '^lvmconfig .*sed /global_filter/d' "$TOP/package/harvester-os-e3/files/usr/sbin/harv-install-e3"
cleanup_t

# 8. etc-defaults.sh: package files become C lines; a file the repository ships replaces the package's
newdir
mkdir -p "$T/up/lvm" "$T/up/iscsi" "$T/repo/lvm" "$T/out"
echo sample > "$T/up/lvm/lvmlocal.conf"; echo pkg > "$T/up/lvm/lvm.conf"; echo i > "$T/up/iscsi/iscsid.conf"
echo harvester > "$T/repo/lvm/lvmlocal.conf"
printf 'lvm/lvm.conf\nlvm/lvmlocal.conf\niscsi/iscsid.conf\n' > "$T/list"
bash "$EXT/etc-defaults.sh" "$T/up" "$T/list" "$T/repo" "$T/out" harvester-host > "$T/out.log" 2>&1; rc=$?
C="$T/out/usr/lib/tmpfiles.d/harvester-host-etc.conf"
check "8 exits 0" [ "$rc" = 0 ]
check "8 package file copied" grep -qx pkg "$T/out/usr/share/harvester-host/etc/lvm/lvm.conf"
check "8 package's lvmlocal.conf left out" [ ! -e "$T/out/usr/share/harvester-host/etc/lvm/lvmlocal.conf" ]
check "8 says which file the repository replaces" grep -q "/etc/lvm/lvmlocal.conf of the repository" "$T/out.log"
check "8 C line for the package file" grep -qx "C /etc/lvm/lvm.conf - - - - /usr/share/harvester-host/etc/lvm/lvm.conf" "$C"
check "8 C line for the repository file" grep -qx "C /etc/lvm/lvmlocal.conf - - - - /usr/share/harvester-host/etc/lvm/lvmlocal.conf" "$C"
check "8 one line per path (tmpfiles ignores a second line for a path)" [ -z "$(grep -v '^#' "$C" | awk '{print $2}' | sort | uniq -d)" ]
check "8 parent directory line once" [ "$(grep -cx 'd /etc/lvm 0755 root root -' "$C")" = 1 ]
check "8 iscsi file kept" grep -qx "C /etc/iscsi/iscsid.conf - - - - /usr/share/harvester-host/etc/iscsi/iscsid.conf" "$C"
cleanup_t

# 9. etc-defaults.sh without a repository etc directory: the packages' files only
newdir
mkdir -p "$T/up/iscsi" "$T/out"; echo i > "$T/up/iscsi/iscsid.conf"; echo iscsi/iscsid.conf > "$T/list"
bash "$EXT/etc-defaults.sh" "$T/up" "$T/list" "$T/no-such-dir" "$T/out" harvester-host > "$T/out.log" 2>&1; rc=$?
check "9 exits 0" [ "$rc" = 0 ]
check "9 C line" grep -qx "C /etc/iscsi/iscsid.conf - - - - /usr/share/harvester-host/etc/iscsi/iscsid.conf" "$T/out/usr/lib/tmpfiles.d/harvester-host-etc.conf"
cleanup_t

echo "passed $PASS, failed $FAIL"
[ "$FAIL" = 0 ]
