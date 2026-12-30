#!/bin/bash
# shellcheck disable=SC2016,SC2034  # the checks are strings that ok() evaluates; release_file is read by the function
# e3_after_confirm (package/upgrade/upgrade_node.sh), run on the confirmed new system after a migration or an OS
# upgrade on Elemental 3: Harvester's fix-ups (carry-units, label-rke2, carry-time) and then the release record
# /etc/harvester-release.yaml, which a node installed from Harvester's Elemental 3 ISO has from the ISO. The function
# is extracted and run with a stand-in for e3m-convert (records its calls; install-durable copies). Offline.
# Usage: after-confirm-release-test.sh [harvester checkout]     exit 0 when every check passes
set -u
top="${1:-$(cd "$(dirname "$0")/../../.." && pwd)}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass + 1)); echo "PASS $1"; else fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/    | /' "$T/out" 2>/dev/null; fi; }

sed -n '/^e3_after_confirm()$/,/^}$/p' "$top/package/upgrade/upgrade_node.sh" > "$T/fn.sh"
ok "e3_after_confirm extracted" '[ -s "$T/fn.sh" ]'
cat > "$T/e3m-convert" <<'STUB'
#!/bin/sh
echo "$*" >> "$CALLS"
case "$1" in
  install-durable) [ -n "${FAIL_INSTALL:-}" ] && exit 1; mkdir -p "$(dirname "$4")"; install -m "$2" "$3" "$4" ;;
esac
exit 0
STUB
chmod 755 "$T/e3m-convert"

# run <case dir> [release file]: e3_after_confirm with HOST_DIR=<case>/host
run() {
  local d="$1" rf="${2:-}"
  mkdir -p "$d/host/etc"
  ( export CALLS="$d/calls"; HOST_DIR="$d/host" E3M_CONVERT="$T/e3m-convert" release_file="$rf"
    # shellcheck source=/dev/null
    . "$T/fn.sh"; e3_after_confirm ) > "$T/out" 2>&1
}

printf 'harvester: v1.9.0\nos: SUSE Linux Enterprise Server 16.1 (test)\nelemental3:\n  osImage: example/os:1\n' > "$T/release.yaml"
A="$T/a"; run "$A" "$T/release.yaml"; rc=$?
ok "with the release file: succeeds" '[ "$rc" = 0 ]'
ok "the fix-ups run first, in their order" '[ "$(cut -d" " -f1 "$A/calls" | paste -sd,)" = "carry-units,label-rke2,tidy-dropins,carry-time,install-durable" ]'
ok "the release file becomes /etc/harvester-release.yaml of the host, mode 644" \
  'cmp -s "$T/release.yaml" "$A/host/etc/harvester-release.yaml" && [ "$(stat -c %a "$A/host/etc/harvester-release.yaml")" = 644 ]'

B="$T/b"; run "$B" ""; rc=$?
ok "without a release file: succeeds and writes no release record" '[ "$rc" = 0 ] && [ ! -e "$B/host/etc/harvester-release.yaml" ] && ! grep -q install-durable "$B/calls"'

C="$T/c"; : > "$T/empty.yaml"; run "$C" "$T/empty.yaml"; rc=$?
ok "an empty release file is not written" '[ "$rc" = 0 ] && [ ! -e "$C/host/etc/harvester-release.yaml" ]'

D="$T/d"; FAIL_INSTALL=1 run "$D" "$T/release.yaml"; rc=$?
ok "a failed write warns and does not fail the job" '[ "$rc" = 0 ] && grep -q "WARN: /etc/harvester-release.yaml not written" "$T/out"'

echo "after-confirm release test: $pass passed, $fail failed"
[ "$fail" = 0 ]
