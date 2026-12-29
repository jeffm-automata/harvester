#!/bin/bash
# Offline test of package/harvester-os-e3/extension/stage-tree.sh (downloads are file:// URLs).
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

echo "passed $PASS, failed $FAIL"
[ "$FAIL" = 0 ]
