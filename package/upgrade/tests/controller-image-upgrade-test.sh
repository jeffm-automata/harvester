#!/bin/bash
# shellcheck disable=SC2016,SC2034  # the checks are strings that ok() evaluates; the variables are read by the sourced functions
# detect_repo_controller_image and set_managedchart_controller_image (package/upgrade/upgrade_manifests.sh): an
# Upgrade sets the harvester chart's controller image to the one the release carries in
# bundle/harvester/controller-image, and keeps the cluster's image when the release carries none. The functions are
# extracted and run with a stand-in for curl (answers from files of the case). Needs yq. Offline.
# Usage: controller-image-upgrade-test.sh [harvester checkout]     exit 0 when every check passes
set -u
top="${1:-$(cd "$(dirname "$0")/../../.." && pwd)}"
S="$top/package/upgrade/upgrade_manifests.sh"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass + 1)); echo "PASS $1"; else fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/    | /' "$T/out" 2>/dev/null; fi; }

{ grep '^CONTROLLER_IMAGE_REF_RE=' "$S"
  sed -n '/^detect_repo_controller_image() {$/,/^}$/p' "$S"
  sed -n '/^set_managedchart_controller_image() {$/,/^}$/p' "$S"; } > "$T/fn.sh"
ok "the reference pattern and both functions extracted" \
  '[ "$(grep -c "^CONTROLLER_IMAGE_REF_RE=\|^detect_repo_controller_image() {\|^set_managedchart_controller_image() {" "$T/fn.sh")" = 3 ]'
ok "the pattern is the one harvester-installer accepts" \
  'grep -qF "$(sed -n "s/^CONTROLLER_IMAGE_REF_RE=.\(.*\).$/\1/p" "$S")" "$top/pkg/installer/config/controller_image.go"'

# curl stand-in: answers call n with $CASE/code.n (or $CASE/code) and the body $CASE/body; records the URL
mkdir -p "$T/bin"
cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
out="" url=""
while [ $# -gt 0 ]; do case "$1" in -o) out=$2; shift 2 ;; -w) shift 2 ;; -*) shift ;; *) url=$1; shift ;; esac; done
n=$(( $(cat "$CASE/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$CASE/n"; echo "$url" >> "$CASE/urls"
code=$(cat "$CASE/code.$n" 2>/dev/null || cat "$CASE/code")
if [ "$code" = 000 ]; then exit 7; fi
if [ "$code" = 200 ]; then cp "$CASE/body" "$out"; else echo "not found" > "$out"; fi
printf '%s' "$code"
STUB
chmod 755 "$T/bin/curl"

# detect <case> <code> [body]: runs detect_repo_controller_image; prints rc and the variable into <case>/result
detect() {
  local c="$T/$1"; mkdir -p "$c"; echo "$2" > "$c/code"; [ $# -lt 3 ] || printf '%s' "$3" > "$c/body"
  ( export CASE="$c" PATH="$T/bin:$PATH"; UPGRADE_REPO_BUNDLE_ROOT=http://repo.example/harvester-iso/bundle
    CONTROLLER_IMAGE_TRIES="${TRIES:-3}" CONTROLLER_IMAGE_RETRY_SECONDS=0
    # shellcheck source=/dev/null
    . "$T/fn.sh"; REPO_CONTROLLER_IMAGE=stale
    detect_repo_controller_image; rc=$?; echo "$rc ${REPO_CONTROLLER_IMAGE}" > "$c/result" ) > "$T/out" 2>&1
}

detect a 200 $'ghcr.io/jeffm-automata/harvester:v1.9.0-c84b.1\n'
ok "200 with a repository:tag: the image is taken (trailing newline dropped)" '[ "$(cat "$T/a/result")" = "0 ghcr.io/jeffm-automata/harvester:v1.9.0-c84b.1" ]'
ok "the file read is bundle/harvester/controller-image of the upgrade repository" '[ "$(cat "$T/a/urls")" = http://repo.example/harvester-iso/bundle/harvester/controller-image ]'
ok "the job log names the image" 'grep -q "The release carries the controller image ghcr.io/jeffm-automata/harvester:v1.9.0-c84b.1" "$T/out"'

detect b 404
ok "404: no image, no failure, the variable is emptied" '[ "$(cat "$T/b/result")" = "0 " ]'
ok "404: the job log says the chart keeps its controller image" 'grep -q "carries no controller image .*404.*keeps its controller image" "$T/out"'
ok "404: asked once" '[ "$(cat "$T/b/n")" = 1 ]'

detect c 200 'harvester'
ok "a name without a tag fails the job" '[ "$(cut -d" " -f1 "$T/c/result")" = 1 ] && grep -q "not a repository:tag reference" "$T/out"'
detect d 200 'ghcr.io/jeffm-automata/harvester@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'
ok "a digest reference fails the job" '[ "$(cut -d" " -f1 "$T/d/result")" = 1 ]'
detect e 200 ''
ok "an empty file fails the job" '[ "$(cut -d" " -f1 "$T/e/result")" = 1 ]'

TRIES=3 detect f 500
ok "a repository answering 500 fails the job after the tries" '[ "$(cut -d" " -f1 "$T/f/result")" = 1 ] && [ "$(cat "$T/f/n")" = 3 ] && grep -q "failed 3 times (last HTTP code 500)" "$T/out"'
TRIES=3 detect g 000
ok "a repository that does not answer fails the job after the tries" '[ "$(cut -d" " -f1 "$T/g/result")" = 1 ] && [ "$(cat "$T/g/n")" = 3 ]'
mkdir -p "$T/h"; echo 503 > "$T/h/code.1"; echo 000 > "$T/h/code.2"
detect h 200 'registry.example:5000/ns/harvester:v1'
ok "a retry after 503 and no answer then 200 takes the image" '[ "$(cat "$T/h/result")" = "0 registry.example:5000/ns/harvester:v1" ] && [ "$(cat "$T/h/n")" = 3 ]'

# set <case> <image> <patch file content>
setci() {
  local c="$T/$1"; mkdir -p "$c"; printf '%s\n' "$3" > "$c/patch.yaml"; cp "$c/patch.yaml" "$c/before.yaml"
  ( # shellcheck source=/dev/null
    . "$T/fn.sh"; REPO_CONTROLLER_IMAGE="$2"; set_managedchart_controller_image "$c/patch.yaml"; echo "rc=$?" ) > "$T/out" 2>&1
}
INSTALLED='apiVersion: management.cattle.io/v3
kind: ManagedChart
metadata:
  name: harvester
  namespace: fleet-local
spec:
  chart: harvester
  version: 1.9.0
  values:
    containers:
      apiserver:
        hciMode: true
        image:
          imagePullPolicy: IfNotPresent
          repository: ghcr.io/jeffm-automata/harvester
          tag: v1.9.0-c81a.1
    longhorn:
      enabled: true'
setci i ghcr.io/jeffm-automata/harvester:v1.9.0-c84b.1 "$INSTALLED"
P="$T/i/patch.yaml"
ok "installer's image replaced: repository" '[ "$(yq e ".spec.values.containers.apiserver.image.repository" "$P")" = ghcr.io/jeffm-automata/harvester ]'
ok "installer's image replaced: tag" '[ "$(yq e ".spec.values.containers.apiserver.image.tag" "$P")" = v1.9.0-c84b.1 ]'
ok "imagePullPolicy, hciMode and every other value kept" \
  '[ "$(yq e "del(.spec.values.containers.apiserver.image.tag)" "$P")" = "$(yq e "del(.spec.values.containers.apiserver.image.tag)" "$T/i/before.yaml")" ]'
ok "the job log names the new and the earlier image" 'grep -q "controller image ghcr.io/jeffm-automata/harvester:v1.9.0-c84b.1 (was ghcr.io/jeffm-automata/harvester:v1.9.0-c81a.1)" "$T/out" && grep -q "rc=0" "$T/out"'

setci j registry.example:5000/ns/harvester:v1 'spec:
  version: 1.9.0
  values:
    storageClass:
      defaultStorageClass: false'
P="$T/j/patch.yaml"
ok "a chart without the value gets repository and tag (registry with a port split at the last colon)" \
  '[ "$(yq e ".spec.values.containers.apiserver.image.repository" "$P")" = registry.example:5000/ns/harvester ] && [ "$(yq e ".spec.values.containers.apiserver.image.tag" "$P")" = v1 ]'
ok "... its other values kept, no pull policy added" \
  '[ "$(yq e ".spec.values.storageClass.defaultStorageClass" "$P")" = false ] && [ "$(yq e ".spec.values.containers.apiserver.image.imagePullPolicy" "$P")" = null ]'
ok "... and the job log says it was the chart's own image" 'grep -q "(was the chart'"'"'s own image)" "$T/out"'

setci k "" "$INSTALLED"
ok "no image in the release: the patch file is not changed" 'cmp -s "$T/k/patch.yaml" "$T/k/before.yaml" && grep -q "rc=0" "$T/out"'

# wiring in the job script
ok "detect_repo_controller_image runs right after detect_repo, before any change" \
  '[ "$(grep -A1 "^detect_repo$" "$S" | tail -1)" = detect_repo_controller_image ]'
ok "upgrade_managedchart_harvester sets the image before it applies the patch" \
  'sed -n "/^upgrade_managedchart_harvester() {$/,/^}$/p" "$S" | grep -n "set_managedchart_controller_image \${hpatch}\|kubectl apply -f ./\${hpatch}" | cut -d: -f2 | paste -sd, | grep -qx "  set_managedchart_controller_image \${hpatch},  kubectl apply -f ./\${hpatch}"'
ok "the job script parses" 'bash -n "$S"'

echo "controller image upgrade test: $pass passed, $fail failed"
[ "$fail" = 0 ]
