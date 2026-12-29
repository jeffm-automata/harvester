#!/bin/bash
# Installer media configuration script of the Harvester ISO on Elemental 3 (elemental3ctl build-installer --config).
# The live system runs it when it boots from the ISO. It replaces the "Elemental Autoinstall" service that
# elemental3ctl customize puts on its media with Harvester's installer on the first console, as Harvester's
# Elemental 1 media do (package/harvester-os/files/usr/bin/setup-installer.sh, system/oem/91_installer.yaml):
#   - the ISO's system extensions are loaded (harvester-host.raw brings harvester-installer, harv-install-e3 and the
#     host programs);
#   - harvester-installer runs on the first virtual console, or on the first serial console if there is none;
#   - harvester.installer.disable=true on the kernel command line leaves the plain login (as on Elemental 1).
set -e
ROOT="${ROOT:-}"                    # prefix for tests
LIVE="${LIVE:-/run/initramfs/live}"

# the ISO's extensions, as elemental3ctl's own installer media load them
rm -rf "$ROOT/run/extensions"
mkdir -p "$ROOT/run"
ln -s "$LIVE/extensions" "$ROOT/run/extensions"

if grep -q "harvester.installer.disable=true" "$ROOT/proc/cmdline"; then
    echo "harvester.installer.disable=true: the installer is not started"
    exit 0
fi

mkdir -p "$ROOT/etc/rancher/installer"
cat > "$ROOT/etc/rancher/installer/env" <<'EOF'
HARVESTER_DASHBOARD=false
HARVESTER_INSTALL_BACKEND=elemental3
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EOF
# harv-install-e3 installs with the elemental3ctl the ISO carries (the tool that built it, package-harvester-iso-e3),
# not the OS image's own /usr/bin/elemental3ctl; media without one keep the OS's tool
if [ -x "$ROOT$LIVE/elemental3ctl" ]; then
    echo "E3CTL=$LIVE/elemental3ctl" >> "$ROOT/etc/rancher/installer/env"
fi

drop_in() { # <unit directory>
    mkdir -p "$1"
    cat > "$1/override.conf" <<'EOF'
[Service]
EnvironmentFile=-/etc/rancher/installer/env
# Do not show kernel messages on this TTY, it messes up the installer UI (a serial console does not support it)
ExecStartPre=-/usr/bin/setterm --msg off
# Disable systemd messages before starting the installer (SIGRTMIN+21), enable them after (SIGRTMIN+20)
ExecStartPre=/usr/bin/kill -s 55 1
ExecStopPost=/usr/bin/kill -s 54 1
# The installer is the service's own process on the unit's TTY (StandardInput=tty, TTYPath=/dev/%I of getty@ and
# serial-getty@), not agetty's login program: under the enforcing SELinux policy of Elemental 3 a program agetty starts
# stays in getty_t, which may not connect to the config URL nor install; a service started from bin_t runs as
# unconfined_service_t
ExecStart=
ExecStart=-/usr/bin/start-installer.sh
EOF
}

# The installer goes on the FIRST console of /sys/class/tty/console/active (the first console= of the command line;
# the kernel lists the preferred console, the last console=, at the end),
# virtual or serial, as setup-installer.sh does on Elemental 1 media: harvester-installer starts an automatic install
# only on that console (pkg/installer/console/tty.go isFirstConsoleTTY), so any other choice would leave an unattended
# install waiting on a screen. A serial console whose type is 0 (no such port) is skipped.
started=""
read -r -a ttys < "$ROOT/sys/class/tty/console/active"
for tty in "${ttys[@]}"; do
    n="${tty#tty}"
    if [[ $n =~ ^[0-9]+$ ]]; then
        drop_in "$ROOT/etc/systemd/system/getty@${tty}.service.d"
        started="getty@${tty}.service"
        break
    fi
    [ "$(cat "$ROOT/sys/class/tty/$tty/type" 2>/dev/null || echo 0)" != 0 ] || continue
    drop_in "$ROOT/etc/systemd/system/serial-getty@${tty}.service.d"
    started="serial-getty@${tty}.service"
    break
done
[ -n "$started" ] || { echo "no console for the installer" >&2; exit 1; }
# the first console's autologin of elemental3ctl's media is not wanted; the unit picks up the drop-in when it starts
systemctl daemon-reload || true
echo "Harvester installer on $started"
