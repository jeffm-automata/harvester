#!/bin/bash
# shellcheck disable=SC2016 # checks() takes one shell expression in single quotes and evaluates it
# Offline tests of scripts/package-harvester-release-e3 (the release ISO of the Elemental 3 line) on small ISOs made
# here with xorriso. Needs xorriso, yq and zstd. Run: bash package/harvester-os-e3/tests/release-e3-test.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
TOP="$(cd "$HERE/../../.." && pwd)"
PKG="$TOP/scripts/package-harvester-release-e3"
PASS=0 FAIL=0
ok() { PASS=$((PASS+1)); echo "PASS $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
checks() { local d="$1"; shift; if eval "$*"; then ok "$d"; else bad "$d"; fi; }  # one shell expression (&&)
for t in xorriso yq zstd; do
    command -v "$t" > /dev/null || { echo "SKIP: $t not found"; echo "passed 0, failed 0"; exit 0; }
done
newdir() { T=$(mktemp -d "${TMPDIR:-$HERE}/release-e3.XXXXXX"); }
cleanup_t() { [ -z "${KEEP:-}" ] || { echo "kept $T"; return 0; }; case "$T" in */release-e3.??????) rm -rf -- "$T" ;; esac; }

# a zstd-compressed docker archive as "podman save --format docker-archive | zstd" writes it
fake_archive() { # <file> <name>...
    local d="$T/arch.$$" tags="" n
    mkdir -p "$d"; for n in "${@:2}"; do tags="$tags${tags:+,}\"$n\""; done
    printf '[{"Config":"c.json","RepoTags":[%s],"Layers":["l.tar"]}]\n' "$tags" > "$d/manifest.json"
    echo '{}' > "$d/c.json"; echo "layer $*" > "$d/l.tar"
    tar -C "$d" -cf - manifest.json c.json l.tar | zstd -q -o "$1"; rm -rf "$d"
}
# the release ISO of Harvester's own build, reduced to what the script reads and keeps
base_iso() { # [release file text]
    local r="$T/base"
    mkdir -p "$r/bundle/harvester/images" "$r/bundle/harvester/images-lists" "$r/boot"
    printf '%s\n' "${1:-harvester: v1.9.0
harvesterChart: 1.9.0
os: Harvester v1.9.0
kubernetes: v1.36.3+rke2r1
minUpgradableVersion: 'v1.8.0'
rancherDependencies:
  fleet:
    chart: 110.0.0+up0.16.0}" > "$r/harvester-release.yaml"
    cat > "$r/bundle/metadata.yaml" <<'YAML'
images:
  common:
    - list: /harvester/images-lists/harvester-images-v1.9.0.txt
      archive: /harvester/images/harvester-images-v1.9.0.tar.zst
  rke2:
    - list: /harvester/images-lists/rke2-images.txt
      archive: /harvester/images/rke2-images.tar.zst
YAML
    echo img > "$r/bundle/harvester/images/harvester-images-v1.9.0.tar.zst"
    echo "docker.io/rancher/harvester:v1.9.0" > "$r/bundle/harvester/images-lists/harvester-images-v1.9.0.txt"
    echo kernel > "$r/boot/kernel"
    xorriso -as mkisofs -quiet -R -J -V HARVESTER -o "$T/base.iso" "$r" 2> "$T/mkiso.log"
    rm -rf "$r"
}
inputs() {
    mkdir -p "$T/in" "$T/out"
    base_iso "$@"
    fake_archive "$T/in/e3p-upgrade.tar.zst" docker.io/rancher/harvester-upgrade:v1.9.0 registry.example/e3p/harvester-upgrade:v1.9.0-t.1
    printf '%s\n' docker.io/rancher/harvester-upgrade:v1.9.0 registry.example/e3p/harvester-upgrade:v1.9.0-t.1 > "$T/in/e3p-upgrade-images.txt"
    echo ext > "$T/in/harvester-host.raw"
    SHA=$(sha256sum "$T/in/harvester-host.raw" | cut -d' ' -f1)
    fake_archive "$T/in/controller.tar.zst" ghcr.io/example/harvester:v1.9.0-t.1
    sha256sum "$T/base.iso" > "$T/base.sha256"
}
pkg() {
    env BASE_ISO="$T/base.iso" OUTPUT_DIR="$T/out" ISO_NAME=rel UPGRADE_ARCHIVE="$T/in/e3p-upgrade.tar.zst" \
        UPGRADE_IMAGES="$T/in/e3p-upgrade-images.txt" HOST_EXTENSION="$T/in/harvester-host.raw" HOST_EXTENSION_SHA256="$SHA" \
        OS_NAME="SUSE Linux Enterprise Server 16.1 (e3p-t)" OS_IMAGE=registry.example/e3p/base-os:16.1-t \
        CONTROLLER_ARCHIVE="$T/in/controller.tar.zst" "$@" bash "$PKG" > "$T/pkgout" 2>&1
}
# files of the written ISO
get() { # <path in the ISO> <file>
    xorriso -osirrox on -indev "$T/out/rel.iso" -extract "$1" "$2" 2> /dev/null
}
has() { xorriso -indev "$T/out/rel.iso" -find "$1" 2> /dev/null | grep -q .; }

# R1: a release with its own controller: what lab/l90/iso-edit.sh put into release G
newdir; inputs
pkg; rc=$?
check "R1 exits 0" [ "$rc" = 0 ]
check "R1 ISO written" [ -s "$T/out/rel.iso" ]
check "R1 sha256 file" sh -c 'cd "$1" && sha256sum -c --quiet rel.iso.sha256' _ "$T/out"
check "R1 sha512 file (the Version's isoChecksum)" sh -c 'cd "$1" && sha512sum -c --quiet rel.iso.sha512' _ "$T/out"
get /bundle/harvester/images/harvester-controller-v1.9.0-t.1.tar.zst "$T/c.tar.zst"
check "R1 controller archive in the bundle" cmp -s "$T/in/controller.tar.zst" "$T/c.tar.zst"
get /bundle/harvester/images-lists/harvester-controller-v1.9.0-t.1.txt "$T/c.txt"
check "R1 image list names the controller" [ "$(cat "$T/c.txt")" = ghcr.io/example/harvester:v1.9.0-t.1 ]
get /bundle/harvester/controller-image "$T/ci"
check "R1 controller-image names it (read by upgrade_manifests.sh)" [ "$(cat "$T/ci")" = ghcr.io/example/harvester:v1.9.0-t.1 ]
get /bundle/metadata.yaml "$T/m.yaml"
cat > "$T/want-meta" <<'YAML'
images:
  common:
    - list: /harvester/images-lists/harvester-images-v1.9.0.txt
      archive: /harvester/images/harvester-images-v1.9.0.tar.zst
    - list: /harvester/images-lists/harvester-controller-v1.9.0-t.1.txt
      archive: /harvester/images/harvester-controller-v1.9.0-t.1.tar.zst
    - list: /e3p/e3p-upgrade-images.txt
      archive: /e3p/e3p-upgrade.tar.zst
  rke2:
    - list: /harvester/images-lists/rke2-images.txt
      archive: /harvester/images/rke2-images.tar.zst
YAML
check "R1 metadata.yaml: controller entry, then the upgrade image entry last in images.common; rest unchanged" cmp -s "$T/want-meta" "$T/m.yaml"
get /harvester-release.yaml "$T/r.yaml"
cat > "$T/want-rel" <<'YAML'
harvester: v1.9.0
harvesterChart: 1.9.0
os: SUSE Linux Enterprise Server 16.1 (e3p-t)
kubernetes: v1.36.3+rke2r1
minUpgradableVersion: 'v1.8.0'
rancherDependencies:
  fleet:
    chart: 110.0.0+up0.16.0
elemental3:
  osImage: registry.example/e3p/base-os:16.1-t
  extension: e3m/harvester-host.raw
  extensionSHA256: SHA
  trialTimeout: 1500
  jobFlow: two-pass
YAML
sed -i "s/SHA$/$SHA/" "$T/want-rel"
check "R1 release file: os and the elemental3 block, nothing else changed" cmp -s "$T/want-rel" "$T/r.yaml"
get /e3m/harvester-host.raw "$T/h.raw"
check "R1 extension at /e3m/harvester-host.raw" cmp -s "$T/in/harvester-host.raw" "$T/h.raw"
get /bundle/e3p/e3p-upgrade.tar.zst "$T/u.tar.zst"; get /bundle/e3p/e3p-upgrade-images.txt "$T/u.txt"
checks "R1 upgrade image archive and list in /bundle/e3p" 'cmp -s "$T/in/e3p-upgrade.tar.zst" "$T/u.tar.zst" && cmp -s "$T/in/e3p-upgrade-images.txt" "$T/u.txt"'
get /boot/kernel "$T/k"; get /bundle/harvester/images/harvester-images-v1.9.0.tar.zst "$T/o"
checks "R1 the base ISO's other files kept" '[ "$(cat "$T/k")" = kernel ] && [ "$(cat "$T/o")" = img ]'
check "R1 base ISO unchanged" sha256sum -c --quiet "$T/base.sha256"
check "R1 says which controller" grep -qx "Controller image of this release: ghcr.io/example/harvester:v1.9.0-t.1" "$T/pkgout"
checks "R1 diffs kept in the work directory" '[ -s "$T/out/rel.work/release.diff" ] && [ -s "$T/out/rel.work/metadata.diff" ]'
pkg; rc=$?
check "R1 a second build (same work directory) exits 0" [ "$rc" = 0 ]
get /bundle/metadata.yaml "$T/m2.yaml"
check "R1 a second build gives the same metadata.yaml" cmp -s "$T/want-meta" "$T/m2.yaml"
cleanup_t

# R2: CONTROLLER_ARCHIVE=none: a release without its own controller, with a warning
newdir; inputs
pkg CONTROLLER_ARCHIVE=none; rc=$?
check "R2 none: exits 0" [ "$rc" = 0 ]
check "R2 none: warns that the Upgrade keeps the cluster's controller" grep -q "WARNING: CONTROLLER_ARCHIVE=none: an Upgrade to this release keeps the controller image" "$T/pkgout"
check "R2 none: no controller-image file" sh -c '! xorriso -indev "$1" -find /bundle/harvester -name controller-image 2>/dev/null | grep -q .' _ "$T/out/rel.iso"
check "R2 none: no controller archive" sh -c '! xorriso -indev "$1" -find /bundle/harvester -name "harvester-controller-*" 2>/dev/null | grep -q .' _ "$T/out/rel.iso"
get /bundle/metadata.yaml "$T/m.yaml"
checks "R2 none: only the upgrade image entry appended" '[ "$(yq ".images.common | length" "$T/m.yaml")" = 2 ] && [ "$(yq ".images.common[-1].archive" "$T/m.yaml")" = /e3p/e3p-upgrade.tar.zst ]'
checks "R2 none: upgrade image and extension still added" 'has /bundle/e3p/e3p-upgrade.tar.zst && has /e3m/harvester-host.raw'
pkg CONTROLLER_ARCHIVE=none CONTROLLER_IMAGE=ghcr.io/example/harvester:v1.9.0-t.1; rc=$?
checks "R2 none with CONTROLLER_IMAGE refused" '[ "$rc" != 0 ] && grep -q "^ERROR: CONTROLLER_IMAGE is set but CONTROLLER_ARCHIVE is none" "$T/pkgout"'
cleanup_t

# R3: controller refusals (the rules of the installer ISO): the script says why (ERROR:) and writes nothing
newdir; inputs
refused() { # <label> <env>...
    local l="$1"; shift; rm -f "$T/out/rel.iso"
    pkg "$@"; local rc=$?
    checks "R3 $l refused" '[ "$rc" != 0 ] && grep -q "^ERROR: " "$T/pkgout"'
    check "R3 $l: no ISO written" [ ! -e "$T/out/rel.iso" ]
}
refused "CONTROLLER_ARCHIVE unset" CONTROLLER_ARCHIVE=
refused "a digest reference" CONTROLLER_IMAGE=ghcr.io/example/harvester@sha256:0123
refused "a malformed name" "CONTROLLER_IMAGE=ghcr.io/Example/harvester v1"
refused "a name the archive does not carry" CONTROLLER_IMAGE=ghcr.io/example/harvester:v1.9.0-other
cp "$T/in/controller.tar.zst" "$T/in/controller.tar"
refused "an archive not named *.tar.zst" CONTROLLER_ARCHIVE="$T/in/controller.tar"
echo "not an archive" | zstd -q -o "$T/in/bad.tar.zst"
refused "a file that is no docker archive" CONTROLLER_ARCHIVE="$T/in/bad.tar.zst"
refused "a missing archive" CONTROLLER_ARCHIVE="$T/in/missing.tar.zst"
fake_archive "$T/in/two.tar.zst" docker.io/example/harvester:v1.9.0-t.2 ghcr.io/example/harvester:v1.9.0-t.2
refused "two names and no CONTROLLER_IMAGE" CONTROLLER_ARCHIVE="$T/in/two.tar.zst"
pkg CONTROLLER_ARCHIVE="$T/in/two.tar.zst" CONTROLLER_IMAGE=example/harvester:v1.9.0-t.2; rc=$?
get /bundle/harvester/controller-image "$T/ci"
checks "R3 short Docker Hub name accepted and written in full" '[ "$rc" = 0 ] && [ "$(cat "$T/ci")" = docker.io/example/harvester:v1.9.0-t.2 ]'
fake_archive "$T/in/local.tar.zst" localhost/e3p/harvester:v1.9.0-t.3
pkg CONTROLLER_ARCHIVE="$T/in/local.tar.zst"; rc=$?
checks "R3 a localhost name builds, with a warning" '[ "$rc" = 0 ] && grep -q "WARNING: localhost/e3p/harvester:v1.9.0-t.3 is a localhost name" "$T/pkgout"'
cleanup_t

# R4: release refusals: the script says why (ERROR:) and writes nothing
newdir; inputs
refused4() { local l="$1"; shift; rm -f "$T/out/rel.iso"; pkg "$@"; local rc=$?
    checks "R4 $l refused" '[ "$rc" != 0 ] && grep -q "^ERROR: " "$T/pkgout"'; check "R4 $l: no ISO written" [ ! -e "$T/out/rel.iso" ]; }
refused4 "wrong extension sha256" HOST_EXTENSION_SHA256=0000000000000000000000000000000000000000000000000000000000000000
printf '%s\n' registry.example/e3p/harvester-upgrade:v1.9.0-t.1 > "$T/in/only-own.txt"
refused4 "an upgrade image list without rancher/harvester-upgrade:<harvester>" UPGRADE_IMAGES="$T/in/only-own.txt"
refused4 "TRIAL_TIMEOUT not a number" TRIAL_TIMEOUT=25m
refused4 "an unknown JOB_FLOW" JOB_FLOW=three-pass
mkdir -p "$T/foreign"; echo keep > "$T/foreign/file"
refused4 "a foreign work directory" WORK_DIR="$T/foreign"
check "R4 foreign work directory untouched" [ -f "$T/foreign/file" ]
refused4 "output over BASE_ISO" OUTPUT_DIR="$T" ISO_NAME=base
check "R4 base ISO unchanged after the refusals" sha256sum -c --quiet "$T/base.sha256"
cleanup_t
newdir; inputs "harvester: v1.9.0
os: SUSE Linux Enterprise Server 16.1 (e3p-old)
elemental3:
  osImage: x"
refused4 "a release file that is not the unchanged one"
cleanup_t
# a base ISO that already carries a controller: the release ISO of an earlier run, or an edited one
newdir; inputs
pkg; mv "$T/out/rel.iso" "$T/edited.iso"
refused4 "a base ISO with Elemental 3 parts" BASE_ISO="$T/edited.iso"
# the stock release file, but one Elemental 3 part already in the ISO
for p in /bundle/e3p/e3p-upgrade-images.txt /e3m/harvester-host.raw /bundle/harvester/controller-image /bundle/harvester/images/harvester-controller-v1.9.0-t.1.tar.zst; do
    xorriso -indev "$T/base.iso" -outdev "$T/part.iso" -map "$T/in/e3p-upgrade-images.txt" "$p" -boot_image any replay 2> /dev/null
    refused4 "a base ISO that already has $p" BASE_ISO="$T/part.iso"
    rm -f "$T/part.iso"
done
cleanup_t

# R5: the settings of the elemental3 block
newdir; inputs
pkg TRIAL_TIMEOUT=900 JOB_FLOW=single; rc=$?
get /harvester-release.yaml "$T/r.yaml"
checks "R5 trialTimeout and jobFlow written" '[ "$rc" = 0 ] && [ "$(yq ".elemental3.trialTimeout" "$T/r.yaml")" = 900 ] && [ "$(yq ".elemental3.jobFlow" "$T/r.yaml")" = single ]'
cleanup_t

# R6: one code for the controller in both ISO scripts
for f in "$PKG" "$TOP/scripts/package-harvester-iso-e3"; do
    # shellcheck disable=SC2016 # the literal line of the script
    check "R6 $(basename "$f") sources scripts/lib/controller-image" grep -q 'source "$here/lib/controller-image"' "$f"
done
check "R6 neither script keeps its own copy of the checks" sh -c '! grep -q "^full_ref()\|^archive_names()\|REF_RE=" "$1" "$2"' _ "$PKG" "$TOP/scripts/package-harvester-iso-e3"

echo "passed $PASS, failed $FAIL"
[ "$FAIL" = 0 ]
