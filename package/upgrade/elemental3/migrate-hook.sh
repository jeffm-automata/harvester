#!/bin/bash
# Harvester's prepare hook of "elemental3ctl migrate prepare" (migrate.yaml: prepareHook). The tool runs it on the
# host, as root, after it has written the generic overlay of the new system (identity, mount units of COS_OEM,
# COS_PERSISTENT and HARV_LH_DEFAULT, persistent binds, RKE2 and rancher-system-agent units with their drop-ins and
# .env files, the boot assessment) and before it installs the new system. Arguments: <overlay> <old root>. The tool's
# environment (ELEMENTAL_MIGRATE_*) and the caller's (SYSEXT_URL, SYSEXT_SHA256, E3M_ENFORCING) are set. A non-zero
# exit stops prepare; the tool records the last line of stderr as the cause.
#
# What only Harvester knows, written into the overlay:
#   - root's SSH login with keys (the rancher user's keys are root's on the new system: migrate.yaml)
#   - the SELinux label drop-in of the RKE2 unit(s) the tool carried
#   - the host extension (harvester-host.raw) and the unit that reloads the units it brings
#   - Harvester's configuration files of /oem (harvester.config, yip files)
#   - the one-time SELinux relabel of the adopted RKE2, CNI and Longhorn state
#   - the health check of the trial boot, on the new system's /var
#   - the NTP servers the old OS applied (a script the tool runs inside the installed system)
#   - enforcing=0 on the kernel command line when E3M_ENFORCING=0
# The functions come from e3m-convert, which upgrade_node.sh stages next to this file and which keeps Harvester's
# host fix-ups of a converted node (carry-units, label-rke2, carry-time) that use the same functions.
set -euo pipefail
umask 022

O="${1:?usage: migrate-hook <overlay> <old root>}"
R="${2:-/}"; R="${R%/}"
here="$(cd "$(dirname "$(realpath "$0")")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=../elemental3-interim/e3m-convert
E3M_SOURCE_ONLY=1 . "${E3M_CONVERT_LIB:-$here/e3m-convert}"

: "${SYSEXT_URL:?SYSEXT_URL (URL of harvester-host.raw) is not set}" "${SYSEXT_SHA256:?SYSEXT_SHA256 is not set}"
S="$O/etc/systemd/system"
mkdir -p "$S/sysinit.target.wants" "$O/etc/e3m"

# root logs in with keys only
mkdir -p "$O/etc/ssh/sshd_config.d"
echo "PermitRootLogin prohibit-password" > "$O/etc/ssh/sshd_config.d/10-e3m.conf"

# C19: RKE2's binary keeps its SELinux label (step_label_rke2 in e3m-convert says why)
info "RKE2 label drop-in: $(install_rke2_label_dropins "$S")"

# the host extension, checked against the release's checksum
[ ! -e "$O/var/lib/extensions/harv-compat" ] || die "the borrowed sysext of T6.4 is present in the overlay; refusing"
mkdir -p "$O/var/lib/extensions"
curl -fsS --retry 3 -o "$O/var/lib/extensions/harvester-host.raw" "$SYSEXT_URL"
echo "$SYSEXT_SHA256  $O/var/lib/extensions/harvester-host.raw" | sha256sum -c -
chmod 644 "$O/var/lib/extensions/harvester-host.raw"
emit_ensure_sysext_service > "$S/ensure-sysext.service"; chmod 644 "$S/ensure-sysext.service"
ln -sf ../ensure-sysext.service "$S/sysinit.target.wants/ensure-sysext.service"

# Harvester's configuration files; /oem is a read-write volume of the new system (migrate.yaml: rwVolumes)
mkdir -p "$O/oem"
for f in "$R/oem/harvester.config" "$R"/oem/*.yaml; do [ -f "$f" ] && cp -p "$f" "$O/oem/"; done
# The files hold the cluster token and the node password: root only, as Harvester's Elemental 3 installer writes
# them. Elemental 1 leaves 90_custom.yaml readable (even writable) by every user, and /oem is 755 on the new system.
for f in "$O"/oem/*; do [ -f "$f" ] && chmod 600 "$f"; done
chmod 700 "$O/oem"
echo /var/lib/e3m/oem > "$O/etc/e3m/oem-mountpoint"   # where COS_OEM is on the new system (e3m-convert status)
# COS_OEM stays mounted there with Elemental 1's file modes (the fallback boots from it unchanged): only root may
# enter its parent directory
mkdir -p "$O/var/lib/e3m"; chmod 700 "$O/var/lib/e3m"

# the adopted state gets the new system's SELinux labels once, before RKE2 starts
render_relabel_unit > "$S/e3m-relabel-adopted.service"
ln -sf ../e3m-relabel-adopted.service "$S/sysinit.target.wants/e3m-relabel-adopted.service"

# the trial boot's health check: the new system has its own /var
[ -f "$R/var/lib/harvester-upgrade/elemental3-node-ready.sh" ] ||
  die "the health check $R/var/lib/harvester-upgrade/elemental3-node-ready.sh is missing (upgrade_node.sh installs it)"
install -D -m 755 "$R/var/lib/harvester-upgrade/elemental3-node-ready.sh" "$O/var/lib/harvester-upgrade/elemental3-node-ready.sh"

# C16: the NTP servers the old OS applied (Harvester's yip stage wrote them for systemd-timesyncd; yip stages are inert
# on the new system), with the time service the new image ships
servers=$(ntp_servers_from "$R/etc/systemd")
printf '%s\n' "$servers" | sed '/^$/d' > "$O/etc/e3m/ntp-servers"
if [ -n "$servers" ] && [ -n "${ELEMENTAL_MIGRATE_POST_INSTALL_DIR:-}" ]; then
  mkdir -p "$ELEMENTAL_MIGRATE_POST_INSTALL_DIR"
  cat > "$ELEMENTAL_MIGRATE_POST_INSTALL_DIR/50-harvester-ntp" <<'EOF'
#!/bin/sh
# Harvester (migrate-hook): time sync with the NTP servers the old OS applied (/etc/e3m/ntp-servers)
set -e
if [ -f /usr/lib/systemd/system/chronyd.service ]; then
    mkdir -p /etc/chrony.d
    sed -e 's/^/server /' -e 's/$/ iburst/' /etc/e3m/ntp-servers > /etc/chrony.d/e3m-ntp.conf
    systemctl enable chronyd.service
    if [ -f /usr/lib/systemd/system/chrony-wait.service ]; then systemctl enable chrony-wait.service; fi
else
    mkdir -p /etc/systemd/timesyncd.conf.d
    printf '[Time]\nNTP=%s\n' "$(paste -sd' ' /etc/e3m/ntp-servers)" > /etc/systemd/timesyncd.conf.d/e3m-ntp.conf
    systemctl enable systemd-timesyncd.service systemd-time-wait-sync.service
fi
EOF
  chmod 755 "$ELEMENTAL_MIGRATE_POST_INSTALL_DIR/50-harvester-ntp"
fi
info "NTP servers carried: $(paste -sd' ' "$O/etc/e3m/ntp-servers")"

# 27: enforcing=1 unless E3M_ENFORCING=0
if [ "${E3M_ENFORCING:-1}" = 0 ] && [ -n "${ELEMENTAL_MIGRATE_CMDLINE_FILE:-}" ]; then
  sed -i 's/\benforcing=1\b/enforcing=0/' "$ELEMENTAL_MIGRATE_CMDLINE_FILE"
fi
info "Harvester's parts of the new system are in $O (host extension, /oem, relabel unit, health check, NTP)"
