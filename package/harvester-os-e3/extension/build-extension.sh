#!/bin/bash
# Build the harvester-host system extension (harvester-host.raw) for Harvester on Elemental 3: what the Elemental 3
# base OS image lacks for a Harvester node, fresh or migrated. Port of the lab build that ran in T6.5
# (lab/harvester-image-t65/sysext/build-sysext.sh in the project repository), with stage-tree.sh for the files that
# are not packages (installer, rancherd, units). NOT RUN in this form yet (written in C76 while builds were not
# allowed); the package and image steps are T6.5's, which ran.
#
# Runs as root or inside "podman unshare" (it mounts the base image and an overlay, and chroots into it).
#   1. mount the base OS image read-only, put an overlayfs on top, install packages.txt (and, for lab builds,
#      packages-lab-only.txt) INTO that root with zypper from the public SLE BCI repository: dependencies resolve
#      against the base RPM database and only what the base lacks is added; refuse if a base package changes
#   2. the overlay's upper /usr is the extension; /etc defaults of the packages ship under
#      /usr/share/harvester-host/etc with tmpfiles.d "C" lines (never overwrite a node's file)
#   3. stage-tree.sh adds the files of this repository, the installer, rancherd and the units
#   4. squashfs labelled with the base image's SELinux file contexts; extension-release names the base's ID/VERSION_ID
#
# Usage: build-extension.sh <harvester checkout> <harvester-installer binary> <output directory>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
SRC="$(realpath "${1:?harvester checkout}")"
INSTALLER="$(realpath "${2:?harvester-installer binary}")"
OUT="$(realpath -m "${3:?output directory}")"
# shellcheck source=/dev/null
. "${VERSIONS_ENV:-$here/versions.env}"
NAME=harvester-host
W="$(realpath -m "${WORKDIR:-$OUT/work}")"
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1794528000}"

die() { echo "ERROR: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root or inside 'podman unshare'"
[ ! -e "$W" ] || die "$W exists: remove it first (this script never removes a directory it did not make in this run)"
mkdir -p "$W"/{upper,work,merged,tree,pkgtree} "$OUT"
LOWER=""
cleanup() {
    for m in merged/proc merged/sys merged/dev merged; do umount "$W/$m" 2>/dev/null || true; done
    [ -z "$LOWER" ] || podman image unmount "$BASE_OS_IMAGE" > /dev/null 2>&1 || true
}
trap cleanup EXIT

echo "== 1. packages into an overlay on $BASE_OS_IMAGE"
podman pull -q "$BASE_OS_IMAGE" > /dev/null
podman pull -q "$BCI_IMAGE" > /dev/null
LOWER=$(podman image mount "$BASE_OS_IMAGE")
mount -t overlay overlay -o "lowerdir=$LOWER,upperdir=$W/upper,workdir=$W/work" "$W/merged"
chroot "$W/merged" rpm -qa --qf '%{NAME} %{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > "$W/rpm-base.txt"
PKGS="$(grep -v '^#' "$here/packages.txt" | tr '\n' ' ')"
LAB_PKGS="$(grep -v '^#' "$here/packages-lab-only.txt" 2>/dev/null | tr '\n' ' ' || true)"
podman run --rm --privileged --network host -v "$W/merged:/target" "$BCI_IMAGE" sh -ec "
    for k in /usr/lib/rpm/gnupg/keys/*.asc; do rpm --root /target --import \$k; done
    zypper --root /target -n ar -f -p 90 '$PKG_REPO_URL' harvester-host-build
    zypper --root /target -n ref
    zypper --root /target -n in --no-recommends $PKGS
    zypper --root /target -n rr harvester-host-build
    if [ -n '$LAB_PKGS' ]; then
        curl -fsSL '${LAB_ONLY_REPO_URL}repodata/repomd.xml.key' -o /tmp/lab-only.key
        rpm --root /target --import /tmp/lab-only.key
        zypper --root /target -n ar -f '$LAB_ONLY_REPO_URL' harvester-host-lab-only
        zypper --root /target -n ref harvester-host-lab-only
        zypper --root /target -n in --no-recommends --from harvester-host-lab-only $LAB_PKGS
        zypper --root /target -n rr harvester-host-lab-only
    fi
    zypper --root /target -n clean -a
"
chroot "$W/merged" rpm -qa --qf '%{NAME} %{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > "$W/rpm-after.txt"
comm -23 "$W/rpm-base.txt" "$W/rpm-after.txt" > "$W/rpm-removed-or-changed.txt"
[ ! -s "$W/rpm-removed-or-changed.txt" ] || { cat "$W/rpm-removed-or-changed.txt"; die "the install changed or removed base packages"; }
comm -13 "$W/rpm-base.txt" "$W/rpm-after.txt" | grep -v '^gpg-pubkey ' > "$W/rpm-added.txt" || true
cut -d' ' -f1 "$W/rpm-added.txt" | while read -r p; do
    l=$(chroot "$W/merged" rpm -q --qf '%{NAME} %{VERSION}-%{RELEASE}.%{ARCH} | %{RSAHEADER:pgpsig} | %{DISTURL}' "$p")
    case " $LAB_PKGS " in *" $p "*) l="$l | LAB-ONLY SOURCE: $LAB_ONLY_REPO_URL" ;; esac
    echo "$l"
done > "$W/packages-with-signatures.txt"
eval "$(grep -E '^(ID|VERSION_ID)=' "$LOWER/usr/lib/os-release")"; OS_ID="$ID"; OS_VERSION_ID="$VERSION_ID"
umount "$W/merged"

echo "== 2. extension tree from the overlay difference"
T="$W/tree"
if find "$W/upper/usr" -type c | grep .; then die "the install removed base content under /usr (whiteouts above)"; fi
rsync -aHAX --exclude=/lib/sysimage --exclude=/share/man --exclude=/share/doc --exclude=/share/info \
      --exclude=/share/locale --exclude='*.pyc' "$W/upper/usr/" "$W/pkgtree/usr/"
( cd "$W/pkgtree" && find usr -type f -o -type l ) | while read -r f; do
    if [ -e "$LOWER/$f" ] || [ -L "$LOWER/$f" ]; then rm -f "$W/pkgtree/$f"; fi
done
F="$W/pkgtree/usr/share/$NAME/etc"; mkdir -p "$F" "$W/pkgtree/usr/lib/tmpfiles.d"
( cd "$W/upper/etc" 2>/dev/null && find . \( -type f -o -type l \) | sed 's|^\./||' ) \
  | grep -v -E '^(ld\.so\.cache|passwd|group|shadow|gshadow|subuid|subgid|zypp/|products\.d/|systemd/system/|\.updated|\.pwd\.lock|machine-id|selinux/|pki/|rpm/|sysconfig/|shells$|.*-$|iscsi/initiatorname\.iscsi$)' > "$W/etc-files.txt" || true
{   echo "# generated by build-extension.sh: /etc defaults of the packages in the $NAME extension"
    while read -r f; do
        mkdir -p "$F/$(dirname "$f")"; cp -a "$W/upper/etc/$f" "$F/$f"
        d=$(dirname "$f"); while [ "$d" != . ]; do echo "d /etc/$d 0755 root root -"; d=$(dirname "$d"); done
        echo "C /etc/$f - - - - /usr/share/$NAME/etc/$f"
    done < "$W/etc-files.txt"
} | awk '!seen[$0]++' > "$W/pkgtree/usr/lib/tmpfiles.d/$NAME-etc.conf"

echo "== 3. files of this repository, the installer, rancherd, units"
"$here/stage-tree.sh" "$SRC" "$INSTALLER" "$T"
cp -a "$W/pkgtree/." "$T/"
mkdir -p "$T/usr/lib/extension-release.d"
printf 'ID=%s\nVERSION_ID=%s\nARCHITECTURE=x86-64\nSYSEXT_SCOPE=system\nSYSEXT_VERSION_ID=%s\n' \
    "$OS_ID" "$OS_VERSION_ID" "$HARVESTER_HOST_VERSION" > "$T/usr/lib/extension-release.d/extension-release.$NAME"
{   echo "# $NAME $HARVESTER_HOST_VERSION; base $BASE_OS_IMAGE; repository $PKG_REPO_URL"
    echo "# harvester/harvester $(git -C "$SRC" rev-parse HEAD); rancherd ${RANCHERD_VERSION:-?}"
    cat "$W/packages-with-signatures.txt"
} > "$T/usr/share/$NAME/packages.txt"
chown -R 0:0 "$T"
find "$T" -xdev -print0 | xargs -0 touch -h -d "@$SOURCE_DATE_EPOCH"

echo "== 4. squashfs labelled with the base image's SELinux policy"
RAW="$OUT/$NAME.raw"; rm -f "$RAW"
podman run --rm --privileged --network none -v "$W:/w" -v "$OUT:/out" "$BASE_OS_IMAGE" sh -ec "
    setfiles -F -r /w/tree /etc/selinux/targeted/contexts/files/file_contexts /w/tree
    mksquashfs /w/tree /out/$NAME.raw -noappend -no-progress -comp gzip -xattrs \
        -all-time $SOURCE_DATE_EPOCH -mkfs-time $SOURCE_DATE_EPOCH
"
( cd "$OUT" && sha256sum "$NAME.raw" > "$NAME.raw.sha256" && cat "$NAME.raw.sha256" )
cp "$W/packages-with-signatures.txt" "$OUT/$NAME-$HARVESTER_HOST_VERSION.packages.txt"
( cd "$T" && find . \( -type f -o -type l \) | sort ) > "$OUT/$NAME-$HARVESTER_HOST_VERSION.files.txt"
echo "built $RAW"
