#!/bin/bash
# shellcheck disable=SC2016  # the checks are strings that ok() evaluates
# The upgrade image's Elemental 3 OS image (package/upgrade/Dockerfile, ARG E3M_OS_IMAGE) and the base OS of the
# harvester-host extension (package/harvester-os-e3/extension/versions.env, BASE_OS_IMAGE) must be the same image: a
# migrated node runs the first with the extension built on the second, a fresh install runs the extension on the
# ISO's OS image (built from the same base). Offline, no container.
# Usage: base-os-test.sh [harvester checkout]     exit 0 when every check passes
set -u
top="${1:-$(cd "$(dirname "$0")/../../.." && pwd)}"
pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass + 1)); echo "PASS $1"; else fail=$((fail + 1)); echo "FAIL $1"; fi; }

docker_default=$(sed -n 's/^ARG E3M_OS_IMAGE=//p' "$top/package/upgrade/Dockerfile")
ext_base=$(sed -n 's/^BASE_OS_IMAGE=//p' "$top/package/harvester-os-e3/extension/versions.env")
echo "upgrade image E3M_OS_IMAGE: ${docker_default:-none}"
echo "extension BASE_OS_IMAGE:    ${ext_base:-none}"
ok "the Dockerfile names a default OS image" '[ -n "$docker_default" ]'
ok "versions.env names the extension base" '[ -n "$ext_base" ]'
ok "both name the same image" '[ "$docker_default" = "$ext_base" ]'
ok "the image is pinned by a tag, not latest" '[[ "$docker_default" == *:* && "$docker_default" != *:latest ]]'
# the extension carries openssl-3 only on a base whose libopenssl3 the package repository matches (16.1-79.91 or later)
ok "openssl-3 in the extension goes with the base it was checked on" \
  '! grep -qx "openssl-3" "$top/package/harvester-os-e3/extension/packages.txt" || [ "${ext_base##*:}" = 16.1-79.91 ]'
echo "base-os test: $pass passed, $fail failed"
[ "$fail" = 0 ]
