#!/bin/bash
# shellcheck disable=SC2016  # the checks are strings that ok() evaluates
# The prepare hook of the migration (package/upgrade/elemental3/migrate-hook.sh) carries Harvester's /oem files into
# the new system. They hold the cluster token and the node password, so they must be root-only there, as Harvester's
# Elemental 3 installer writes them, whatever modes Elemental 1 left (a stock v1.9.0 node had 90_custom.yaml at 0666).
# The old COS_OEM stays mounted below /var/lib/e3m with those modes, so that directory must be root-only too.
# Offline: the hook runs on a temporary overlay and a fake old root; the host extension comes from a file:// URL.
# Usage: migrate-hook-oem-test.sh [harvester checkout]     exit 0 when every check passes
set -u
top="${1:-$(cd "$(dirname "$0")/../../.." && pwd)}"
hook="$top/package/upgrade/elemental3/migrate-hook.sh"
conv="$top/package/upgrade/elemental3-interim/e3m-convert"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass + 1)); echo "PASS $1"; else fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/    | /' "$T/out" 2>/dev/null; fi; }
mode() { stat -c %a "$1"; }

R="$T/old"; O="$T/overlay"
mkdir -p "$R/oem" "$R/var/lib/harvester-upgrade" "$R/etc/systemd" "$O"
echo "token: secret" > "$R/oem/90_custom.yaml"; chmod 666 "$R/oem/90_custom.yaml"
echo "token: secret" > "$R/oem/harvester.config"; chmod 600 "$R/oem/harvester.config"
echo "settings" > "$R/oem/99_settings.yaml"; chmod 644 "$R/oem/99_settings.yaml"
printf '#!/bin/sh\nexit 0\n' > "$R/var/lib/harvester-upgrade/elemental3-node-ready.sh"
echo raw > "$T/harvester-host.raw"

SYSEXT_URL="file://$T/harvester-host.raw" SYSEXT_SHA256="$(sha256sum "$T/harvester-host.raw" | cut -d' ' -f1)" \
  E3M_CONVERT_LIB="$conv" bash "$hook" "$O" "$R" > "$T/out" 2>&1; rc=$?
ok "the hook succeeds" '[ "$rc" = 0 ]'
ok "every /oem file is carried with its content" 'cmp -s "$R/oem/90_custom.yaml" "$O/oem/90_custom.yaml" && cmp -s "$R/oem/harvester.config" "$O/oem/harvester.config" && cmp -s "$R/oem/99_settings.yaml" "$O/oem/99_settings.yaml"'
ok "90_custom.yaml (0666 on Elemental 1) is 0600 on the new system" '[ "$(mode "$O/oem/90_custom.yaml")" = 600 ]'
ok "harvester.config stays 0600" '[ "$(mode "$O/oem/harvester.config")" = 600 ]'
ok "99_settings.yaml (0644 on Elemental 1) is 0600 on the new system" '[ "$(mode "$O/oem/99_settings.yaml")" = 600 ]'
ok "the old root's files are not changed" '[ "$(mode "$R/oem/90_custom.yaml")" = 666 ] && [ "$(mode "$R/oem/99_settings.yaml")" = 644 ]'
ok "/var/lib/e3m (parent of the old COS_OEM mount) is root-only" '[ "$(mode "$O/var/lib/e3m")" = 700 ]'
ok "the COS_OEM mount point is still recorded" '[ "$(cat "$O/etc/e3m/oem-mountpoint")" = /var/lib/e3m/oem ]'

echo "migrate-hook-oem-test: $pass passed, $fail failed"
[ "$fail" = 0 ]
