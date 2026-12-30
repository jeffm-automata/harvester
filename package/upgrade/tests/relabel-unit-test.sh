#!/bin/bash
# shellcheck disable=SC2016,SC2034  # the checks are strings that ok() evaluates (they read flat and deep)
# The one-time SELinux relabel unit of a migrated node (e3m-convert render_relabel_unit, written by the prepare hook as
# e3m-relabel-adopted.service). Through their binds, /opt and /var/lib/third-party are Elemental 1's directories
# /usr/local/.state/opt.bind and var-lib-third-party.bind, which kept no label of the new policy (unlabeled_t on
# migrated nodes in L81 and L82, checklist E9): the unit labels them by the path they are mounted at, without walking
# into /opt (its trees are labelled one by one) and without touching Elemental 1's bind directories that the new system
# does not mount (they belong to the fallback). Offline: the unit text is rendered from the checkout's e3m-convert.
# Usage: relabel-unit-test.sh [harvester checkout]     exit 0 when every check passes
set -u
top="${1:-$(cd "$(dirname "$0")/../../.." && pwd)}"
conv="$top/package/upgrade/elemental3-interim/e3m-convert"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass + 1)); echo "PASS $1"; else fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/    | /' "$T/unit"; fi; }
# shellcheck source=/dev/null
( E3M_SOURCE_ONLY=1; . "$conv"; render_relabel_unit ) > "$T/unit"
flat=$(grep '^ExecStart=-/usr/sbin/restorecon -F -i ' "$T/unit" | sed 's/^ExecStart=-\/usr\/sbin\/restorecon -F -i //')
deep=$(grep '^ExecStart=/usr/sbin/restorecon -R ' "$T/unit")
has() { case " $1 " in *" $2 "*) return 0 ;; esac; return 1; }

ok "the unit has one non-recursive and one recursive restorecon" '[ -n "$flat" ] && [ -n "$deep" ]'
ok "/opt (mounted from opt.bind) is labelled itself" 'has "$flat" /opt'
ok "/var/lib/third-party (mounted from var-lib-third-party.bind) is labelled itself" 'has "$flat" /var/lib/third-party'
ok "/opt is not walked as a whole (only its RKE2, CNI and agent trees)" '! has "$deep" /opt && has "$deep" /opt/rke2'
ok "the adopted mount points of before are still labelled" 'for m in /usr/local /usr/local/.state /var/lib/e3m/oem /var/lib/harvester/defaultdisk /var/lib/longhorn; do has "$flat" $m || exit 1; done'
ok "no Elemental 1 bind directory the new system does not mount is named" '! grep -qE "etc-ssh|etc-systemd|etc-NetworkManager|home\.bind|usr-libexec|var-lib-NetworkManager|etc-pki" "$T/unit"'
ok "it still runs once, before RKE2 and the agent" 'grep -q "^ConditionPathExists=!/var/lib/e3m/relabel-done" "$T/unit" && grep -q "^Before=.*rke2-server.service.*rancher-system-agent.service" "$T/unit"'

echo "relabel-unit test: $pass passed, $fail failed"
[ "$fail" = 0 ]
