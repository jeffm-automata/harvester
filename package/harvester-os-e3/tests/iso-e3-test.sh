#!/bin/bash
# Offline tests of package/harvester-os-e3/live-setup.sh and scripts/package-harvester-iso-e3 (elemental3ctl and
# systemctl are stubs). Run: bash package/harvester-os-e3/tests/iso-e3-test.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
TOP="$(cd "$HERE/../../.." && pwd)"
LIVE_SETUP="$TOP/package/harvester-os-e3/live-setup.sh"
PKG="$TOP/scripts/package-harvester-iso-e3"
PASS=0 FAIL=0
ok() { PASS=$((PASS+1)); echo "PASS $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
newdir() { T=$(mktemp -d "${TMPDIR:-$HERE}/iso-e3.XXXXXX"); mkdir -p "$T/bin"; }
cleanup_t() { [ -z "${KEEP:-}" ] || { echo "kept $T"; return 0; }; case "$T" in */iso-e3.??????) rm -rf -- "$T" ;; esac; }
stub() { printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n%s\n' "$1" "$T" "${2:-}" > "$T/bin/$1"; chmod +x "$T/bin/$1"; }

live_root() { # <console list> [cmdline]
    mkdir -p "$T/root/proc" "$T/root/sys/class/tty/console" "$T/root/sys/class/tty/ttyS0"
    echo "$1" > "$T/root/sys/class/tty/console/active"
    echo "${2:-BOOT_IMAGE=/boot/vmlinuz console=tty1}" > "$T/root/proc/cmdline"
    echo 4 > "$T/root/sys/class/tty/ttyS0/type"
    stub systemctl
}
live() { env PATH="$T/bin:/usr/bin:/bin" ROOT="$T/root" LIVE=/run/initramfs/live bash "$LIVE_SETUP" > "$T/out" 2>&1; }

# L1: virtual console first (console=tty1 console=ttyS0: tty1 is the first active console)
newdir; live_root "tty1 ttyS0"
live; rc=$?
check "L1 exits 0" [ "$rc" = 0 ]
check "L1 installer on tty1" grep -q "start-installer.sh" "$T/root/etc/systemd/system/getty@tty1.service.d/override.conf"
check "L1 installer is the service's process, not agetty's login program" grep -qx "ExecStart=-/usr/bin/start-installer.sh" "$T/root/etc/systemd/system/getty@tty1.service.d/override.conf"
check "L1 no agetty" sh -c "! grep -q ^ExecStart=.*agetty \"\$1\"" _ "$T/root/etc/systemd/system/getty@tty1.service.d/override.conf"
check "L1 not on the serial console" [ ! -e "$T/root/etc/systemd/system/serial-getty@ttyS0.service.d" ]
check "L1 Elemental 3 backend selected" grep -qx "HARVESTER_INSTALL_BACKEND=elemental3" "$T/root/etc/rancher/installer/env"
check "L1 extensions of the ISO linked" [ "$(readlink "$T/root/run/extensions")" = /run/initramfs/live/extensions ]
check "L1 units reloaded" grep -qx "systemctl daemon-reload" "$T/calls"
check "L1 media without a tool: the OS's elemental3ctl" sh -c "! grep -q ^E3CTL= \"\$1\"" _ "$T/root/etc/rancher/installer/env"
cleanup_t

# L6: the ISO carries the tool that built it: the installer installs with it
newdir; live_root "tty1"
mkdir -p "$T/root/run/initramfs/live"; printf '#!/bin/sh\n' > "$T/root/run/initramfs/live/elemental3ctl"
chmod 755 "$T/root/run/initramfs/live/elemental3ctl"
live; rc=$?
check "L6 exits 0" [ "$rc" = 0 ]
check "L6 installer uses the ISO's elemental3ctl" grep -qx "E3CTL=/run/initramfs/live/elemental3ctl" "$T/root/etc/rancher/installer/env"
cleanup_t

# L2: serial console only
newdir; live_root "ttyS0"
live; rc=$?
check "L2 exits 0" [ "$rc" = 0 ]
check "L2 installer on ttyS0" grep -q "start-installer.sh" "$T/root/etc/systemd/system/serial-getty@ttyS0.service.d/override.conf"
cleanup_t

# L4: serial console first (console=ttyS0 console=tty1): the installer goes on ttyS0, the console on which
# harvester-installer starts an automatic install (isFirstConsoleTTY), as setup-installer.sh does on Elemental 1
newdir; live_root "ttyS0 tty1"
live; rc=$?
check "L4 exits 0" [ "$rc" = 0 ]
check "L4 installer on ttyS0" grep -q "start-installer.sh" "$T/root/etc/systemd/system/serial-getty@ttyS0.service.d/override.conf"
check "L4 not on tty1" [ ! -e "$T/root/etc/systemd/system/getty@tty1.service.d" ]
cleanup_t

# L5: a serial console of type 0 (no such port) is skipped for the next active console
newdir; live_root "ttyS0 tty1"
echo 0 > "$T/root/sys/class/tty/ttyS0/type"
live; rc=$?
check "L5 exits 0" [ "$rc" = 0 ]
check "L5 installer on tty1" grep -q "start-installer.sh" "$T/root/etc/systemd/system/getty@tty1.service.d/override.conf"
check "L5 not on ttyS0" [ ! -e "$T/root/etc/systemd/system/serial-getty@ttyS0.service.d" ]
cleanup_t

# L3: disabled on the command line
newdir; live_root "tty1" "console=tty1 harvester.installer.disable=true"
live; rc=$?
check "L3 exits 0" [ "$rc" = 0 ]
check "L3 no installer drop-in" [ ! -e "$T/root/etc/systemd/system/getty@tty1.service.d" ]
check "L3 extensions still linked" [ -L "$T/root/run/extensions" ]
cleanup_t

# a zstd-compressed docker archive as "podman save --format docker-archive | zstd" writes it: manifest.json names the
# image (RepoTags)
fake_archive() { # <file> <name>...
    local d="$T/arch.$$" tags="" n
    mkdir -p "$d"; for n in "${@:2}"; do tags="$tags${tags:+,}\"$n\""; done
    printf '[{"Config":"c.json","RepoTags":[%s],"Layers":["l.tar"]}]\n' "$tags" > "$d/manifest.json"
    echo '{}' > "$d/c.json"; echo layer > "$d/l.tar"
    tar -C "$d" -cf - manifest.json c.json l.tar | zstd -q -o "$1"; rm -rf "$d"
}
pkg_inputs() {
    mkdir -p "$T/in/bundle/harvester/images" "$T/in/bundle/harvester/images-lists" "$T/out"
    echo ext > "$T/in/harvester-host.raw"
    echo img > "$T/in/bundle/harvester/images/harvester-images.tar.zst"
    echo "docker.io/rancher/harvester:v1.9.0" > "$T/in/bundle/harvester/images-lists/harvester-images.txt"
    # the layout of the official v1.9.0 bundle's metadata.yaml (common, then rke2 and agent)
    cat > "$T/in/bundle/metadata.yaml" <<'YAML'
images:
  common:
    - list: /harvester/images-lists/harvester-images.txt
      archive: /harvester/images/harvester-images.tar.zst
  rke2:
    - list: /harvester/images-lists/rke2.txt
      archive: /harvester/images/rke2.tar.zst
YAML
    fake_archive "$T/in/controller.tar.zst" ghcr.io/example/harvester:v1.9.0-t.1
    echo "harvester: v1.9.0" > "$T/in/harvester-release.yaml"
    # shellcheck disable=SC2016 # the stub expands these when it runs
    stub elemental3ctl 'for a; do case "$prev" in --output) o="$a";; --name) n="$a";; esac; prev="$a"; done; echo iso > "$o/$n.iso"'
    SHA=$(sha256sum "$T/in/harvester-host.raw" | cut -d' ' -f1)
}
pkg() {
    env PATH="$T/bin:/usr/bin:/bin" OS_IMAGE=registry.example/e3/base-os:16.1 HOST_EXTENSION="$T/in/harvester-host.raw" \
        HOST_EXTENSION_SHA256="$SHA" BUNDLE_DIR="$T/in/bundle" RELEASE_FILE="$T/in/harvester-release.yaml" \
        OUTPUT_DIR="$T/out" ISO_NAME=harvester-e3-test CONTROLLER_ARCHIVE="$T/in/controller.tar.zst" "$@" bash "$PKG" \
        > "$T/pkgout" 2>&1
}

# P1: a build
newdir; pkg_inputs
pkg; rc=$?
check "P1 exits 0" [ "$rc" = 0 ]
check "P1 build-installer call" grep -qxF "elemental3ctl --debug build-installer --type iso --os-image registry.example/e3/base-os:16.1 --overlay dir://$T/out/iso-stage --config $LIVE_SETUP --cmdline console=tty1 rd.emergency=reboot rd.shell=0 panic=10 --name harvester-e3-test --output $T/out" "$T/calls"
check "P1 extension staged under /extensions" [ -f "$T/out/iso-stage/extensions/harvester-host.raw" ]
check "P1 bundle staged" [ -f "$T/out/iso-stage/bundle/harvester/images/harvester-images.tar.zst" ]
check "P1 release file staged" [ -f "$T/out/iso-stage/harvester-release.yaml" ]
check "P1 building tool staged as /elemental3ctl" cmp -s "$T/bin/elemental3ctl" "$T/out/iso-stage/elemental3ctl"
check "P1 staged tool executable" [ -x "$T/out/iso-stage/elemental3ctl" ]
check "P1 checksum written" [ -f "$T/out/harvester-e3-test.iso.sha256" ]
pkg; rc=$?
check "P1 a second build reuses its stage directory" [ "$rc" = 0 ]
cleanup_t

# P2: refusals
newdir; pkg_inputs
SHA=0000000000000000000000000000000000000000000000000000000000000000
pkg; rc=$?
check "P2 wrong sha256 refused" [ "$rc" != 0 ]
check "P2 nothing built" [ ! -f "$T/calls" ]
cleanup_t
newdir; pkg_inputs
rm "$T/in/bundle/harvester/images/harvester-images.tar.zst"
pkg; rc=$?
check "P2 bundle without archives refused" [ "$rc" != 0 ]
cleanup_t
newdir; pkg_inputs
mkdir -p "$T/out/foreign"; echo keep > "$T/out/foreign/file"
pkg STAGE_DIR="$T/out/foreign"; rc=$?
check "P2 foreign stage directory refused" [ "$rc" != 0 ]
check "P2 foreign directory untouched" [ -f "$T/out/foreign/file" ]
cleanup_t
newdir; pkg_inputs
mv "$T/in/harvester-host.raw" "$T/in/harvester-host-1.raw"
pkg HOST_EXTENSION="$T/in/harvester-host-1.raw"; rc=$?
check "P2 versioned extension file name refused" [ "$rc" != 0 ]
cleanup_t

# P3: the ISO carries this build's controller: archive, image list, metadata entry, the name the installer reads
newdir; pkg_inputs
pkg; rc=$?
B="$T/out/iso-stage/bundle"
check "P3 exits 0" [ "$rc" = 0 ]
check "P3 controller archive in the bundle" cmp -s "$T/in/controller.tar.zst" "$B/harvester/images/harvester-controller-v1.9.0-t.1.tar.zst"
check "P3 image list names it" [ "$(cat "$B/harvester/images-lists/harvester-controller-v1.9.0-t.1.txt")" = ghcr.io/example/harvester:v1.9.0-t.1 ]
check "P3 controller-image names it" [ "$(cat "$B/harvester/controller-image")" = ghcr.io/example/harvester:v1.9.0-t.1 ]
cat > "$T/want-meta" <<'YAML'
images:
  common:
    - list: /harvester/images-lists/harvester-images.txt
      archive: /harvester/images/harvester-images.tar.zst
    - list: /harvester/images-lists/harvester-controller-v1.9.0-t.1.txt
      archive: /harvester/images/harvester-controller-v1.9.0-t.1.tar.zst
  rke2:
    - list: /harvester/images-lists/rke2.txt
      archive: /harvester/images/rke2.tar.zst
YAML
check "P3 metadata.yaml: the archive is the last images.common entry, the rest unchanged" cmp -s "$T/want-meta" "$B/metadata.yaml"
check "P3 the input bundle's metadata.yaml unchanged" sh -c "! grep -q controller \"\$1\"" _ "$T/in/bundle/metadata.yaml"
check "P3 nothing added to the input bundle" [ ! -e "$T/in/bundle/harvester/controller-image" ] && [ ! -e "$T/in/bundle/harvester/images/harvester-controller-v1.9.0-t.1.tar.zst" ]
check "P3 says which controller" grep -qx "Controller image of this ISO: ghcr.io/example/harvester:v1.9.0-t.1" "$T/pkgout"
pkg; rc=$?
check "P3 a second build (same stage) exits 0" [ "$rc" = 0 ]
check "P3 a second build adds one entry, not two" [ "$(grep -c harvester-controller "$B/metadata.yaml")" = 2 ]
cleanup_t

# P4: F-2: the stage holds the bundle as hard links on one filesystem (no second copy of several GB); a copy where
# links fail (other filesystem)
newdir; pkg_inputs
pkg; rc=$?
check "P4 exits 0" [ "$rc" = 0 ]
check "P4 bundle archive staged as a hard link" [ "$(stat -c %i "$T/in/bundle/harvester/images/harvester-images.tar.zst")" = "$(stat -c %i "$T/out/iso-stage/bundle/harvester/images/harvester-images.tar.zst")" ]
check "P4 says linked" grep -qx "Bundle staged (linked)" "$T/pkgout"
check "P4 files readable for the ISO" [ "$(stat -c %a "$T/out/iso-stage/bundle/harvester/images/harvester-images.tar.zst")" != 600 ] && [ -r "$T/out/iso-stage/bundle/metadata.yaml" ]
cleanup_t
newdir; pkg_inputs
chmod 600 "$T/in/bundle/harvester/images/harvester-images.tar.zst"
# a cp that cannot link (as across filesystems: EXDEV) and copies otherwise
printf '#!/bin/sh\ncase "$1" in -al) echo "cp: cannot create hard link: Invalid cross-device link" >&2; exit 1;; esac\nexec /usr/bin/cp "$@"\n' > "$T/bin/cp"
chmod +x "$T/bin/cp"
pkg; rc=$?
check "P4 no links: exits 0" [ "$rc" = 0 ]
check "P4 no links: bundle copied" [ "$(stat -c %i "$T/in/bundle/harvester/images/harvester-images.tar.zst")" != "$(stat -c %i "$T/out/iso-stage/bundle/harvester/images/harvester-images.tar.zst")" ] && cmp -s "$T/in/bundle/harvester/images/harvester-images.tar.zst" "$T/out/iso-stage/bundle/harvester/images/harvester-images.tar.zst"
check "P4 no links: says copied" grep -qx "Bundle staged (copied)" "$T/pkgout"
check "P4 no links: copy gets the ISO's modes" [ "$(stat -c %a "$T/out/iso-stage/bundle/harvester/images/harvester-images.tar.zst")" = 644 ]
check "P4 no links: controller archive copied" cmp -s "$T/in/controller.tar.zst" "$T/out/iso-stage/bundle/harvester/images/harvester-controller-v1.9.0-t.1.tar.zst"
check "P4 no links: input modes untouched" [ "$(stat -c %a "$T/in/bundle/harvester/images/harvester-images.tar.zst")" = 600 ]
cleanup_t

# P5: CONTROLLER_IMAGE given: checked against the archive's names; Docker Hub short names normalised
newdir; pkg_inputs
fake_archive "$T/in/c2.tar.zst" docker.io/example/harvester:v1.9.0-t.2 ghcr.io/example/harvester:v1.9.0-t.2
pkg CONTROLLER_ARCHIVE="$T/in/c2.tar.zst"; rc=$?
check "P5 two names and no CONTROLLER_IMAGE refused" [ "$rc" != 0 ]
check "P5 two names: nothing built" [ ! -f "$T/calls" ]
pkg CONTROLLER_ARCHIVE="$T/in/c2.tar.zst" CONTROLLER_IMAGE=example/harvester:v1.9.0-t.2; rc=$?
check "P5 short Docker Hub name accepted" [ "$rc" = 0 ]
check "P5 full name written" [ "$(cat "$T/out/iso-stage/bundle/harvester/controller-image")" = docker.io/example/harvester:v1.9.0-t.2 ]
cleanup_t

# P6: refusals and the explicit opt-out
newdir; pkg_inputs
pkg CONTROLLER_ARCHIVE=; rc=$?
check "P6 CONTROLLER_ARCHIVE unset refused" [ "$rc" != 0 ]
pkg CONTROLLER_IMAGE=ghcr.io/example/harvester:v1.9.0-other; rc=$?
check "P6 a name the archive does not carry refused" [ "$rc" != 0 ]
pkg CONTROLLER_IMAGE=ghcr.io/example/harvester@sha256:0123; rc=$?
check "P6 a digest reference refused" [ "$rc" != 0 ]
cp "$T/in/controller.tar.zst" "$T/in/controller.tar"
pkg CONTROLLER_ARCHIVE="$T/in/controller.tar"; rc=$?
check "P6 an archive not named *.tar.zst refused" [ "$rc" != 0 ]
echo "not an archive" | zstd -q -o "$T/in/bad.tar.zst"
pkg CONTROLLER_ARCHIVE="$T/in/bad.tar.zst"; rc=$?
check "P6 a file that is no docker archive refused" [ "$rc" != 0 ]
check "P6 nothing built" [ ! -f "$T/calls" ]
fake_archive "$T/in/local.tar.zst" localhost/e3p/harvester:v1.9.0-t.3
pkg CONTROLLER_ARCHIVE="$T/in/local.tar.zst"; rc=$?
check "P6 a localhost name builds, with a warning" [ "$rc" = 0 ] && grep -q "WARNING: localhost/e3p/harvester:v1.9.0-t.3 is a localhost name" "$T/pkgout"
cleanup_t
newdir; pkg_inputs
pkg CONTROLLER_ARCHIVE=none; rc=$?
check "P6 none: exits 0" [ "$rc" = 0 ]
check "P6 none: warns that the official controller runs" grep -q "WARNING: CONTROLLER_ARCHIVE=none" "$T/pkgout"
check "P6 none: no controller-image file" [ ! -e "$T/out/iso-stage/bundle/harvester/controller-image" ]
check "P6 none: metadata.yaml as the input's" cmp -s "$T/in/bundle/metadata.yaml" "$T/out/iso-stage/bundle/metadata.yaml"
cleanup_t

echo "passed $PASS, failed $FAIL"
[ "$FAIL" = 0 ]
