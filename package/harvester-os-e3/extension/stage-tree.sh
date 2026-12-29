#!/bin/bash
# Assemble the non-package part of the harvester-host system extension into a directory tree:
#   - the files of this repository listed in host-files.txt,
#   - the units, drop-ins and tmpfiles of files/,
#   - the harvester-installer binary (built from this repository with scripts/build-installer),
#   - the binaries of downloads.txt, each checked against its sha256,
#   - rancherd's chart repository resources (91-harvester-bootstrap-repo.yaml) rendered as
#     scripts/package-harvester-repo renders them.
# build-extension.sh adds the packages and writes the image. This step needs no root and no network for files given
# as file:// URLs, so it is tested offline (tests/extension-test.sh).
#
# Usage: stage-tree.sh <harvester checkout> <harvester-installer binary> <tree directory>
# Environment: versions.env next to this script (RANCHERD_VERSION, CLUSTER_REPO_IMAGE), ARCH (default amd64),
# DOWNLOADS (default downloads.txt next to this script).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
SRC="$(realpath "${1:?harvester checkout}")"
INSTALLER="${2:?harvester-installer binary}"
T="${3:?tree directory}"
# shellcheck source=/dev/null
. "${VERSIONS_ENV:-$here/versions.env}"
ARCH="${ARCH:-amd64}"
DOWNLOADS="${DOWNLOADS:-$here/downloads.txt}"
DOWNLOADS_NAME="$(basename "$DOWNLOADS")"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -x "$INSTALLER" ] || die "$INSTALLER is not an executable (build it with scripts/build-installer)"
[ -n "${CLUSTER_REPO_IMAGE:-}" ] || die "CLUSTER_REPO_IMAGE is not set (versions.env)"
mkdir -p "$T"
[ -z "$(ls -A "$T")" ] || die "$T is not empty"

# 1. files of this repository
while read -r src dst mode; do
    case "$src" in ''|'#'*) continue ;; esac
    [ -f "$SRC/$src" ] || die "$src (host-files.txt) is not in $SRC"
    install -D -m "$mode" "$SRC/$src" "$T/$dst"
done < "$here/host-files.txt"

# 2. units, drop-ins, tmpfiles (symbolic links are the units' static enablement)
cp -a "$here/files/." "$T/"

# 3. the installer
install -D -m 0755 "$INSTALLER" "$T/usr/bin/harvester-installer"

# 4. downloads, checked
while read -r url sum dst mode; do
    case "$url" in ''|'#'*) continue ;; esac
    url="${url//@ARCH@/$ARCH}"
    if [[ $url == *@RANCHERD_VERSION@* ]]; then
        [ -n "${RANCHERD_VERSION:-}" ] || die "RANCHERD_VERSION is not set (versions.env) for $dst"
        url="${url//@RANCHERD_VERSION@/$RANCHERD_VERSION}"
    fi
    [ "$sum" != - ] || die "no sha256 for $dst in $DOWNLOADS_NAME: fill it in before building"
    mkdir -p "$(dirname "$T/$dst")"
    curl -fsSL --retry 3 -o "$T/$dst.part" "$url"
    echo "$sum  $T/$dst.part" | sha256sum -c --quiet - || { rm -f "$T/$dst.part"; die "$url does not match its sha256"; }
    mv "$T/$dst.part" "$T/$dst"
    chmod "$mode" "$T/$dst"
done < "$DOWNLOADS"

# 5. rancherd's chart repository resources, as scripts/package-harvester-repo writes them into the Elemental 1 image
mkdir -p "$T/usr/share/rancher/rancherd/config.yaml.d"
sed "s,\$CLUSTER_REPO_IMAGE,${CLUSTER_REPO_IMAGE}," "$SRC/package/harvester-os/templates/91-harvester-bootstrap-repo.yaml" \
    > "$T/usr/share/rancher/rancherd/config.yaml.d/91-harvester-bootstrap-repo.yaml"
chmod 0644 "$T/usr/share/rancher/rancherd/config.yaml.d/91-harvester-bootstrap-repo.yaml"
! grep -qF "\$CLUSTER_REPO_IMAGE" "$T/usr/share/rancher/rancherd/config.yaml.d/91-harvester-bootstrap-repo.yaml" ||
    die "91-harvester-bootstrap-repo.yaml still names \$CLUSTER_REPO_IMAGE"

# nothing outside /usr: an extension can only add to /usr (and /opt)
outside=$(cd "$T" && find . -mindepth 1 -maxdepth 1 ! -name usr)
[ -z "$outside" ] || die "the tree has content outside /usr: $outside"
echo "staged $(cd "$T" && find . -type f -o -type l | wc -l) files in $T"
