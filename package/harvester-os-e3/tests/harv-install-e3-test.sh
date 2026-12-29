#!/bin/bash
# Offline test of package/harvester-os-e3/files/usr/sbin/harv-install-e3: every system command is a stub that records its
# arguments; "mount" only creates the mount point, so files the script copies "into" a mount land in the test
# directory and can be checked. Run: bash package/harvester-os-e3/tests/harv-install-e3-test.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../files/usr/sbin/harv-install-e3"
PASS=0 FAIL=0
ok() { PASS=$((PASS+1)); echo "PASS $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $*"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

setup() {
    T=$(mktemp -d "${TMPDIR:-$HERE}/harv-install-e3.XXXXXX")
    mkdir -p "$T/bin" "$T/plan/overlay" "$T/iso/bundle/harvester/images" "$T/iso/bundle/rancherd/images" "$T/nm" "$T/work"
    echo desc > "$T/plan/install.yaml"; echo '#!/bin/sh' > "$T/plan/hook.sh"
    echo img > "$T/iso/bundle/harvester/images/rke2-images.linux-amd64.tar.zst"
    echo img > "$T/iso/bundle/harvester/images/harvester-images.tar.zst"
    echo img > "$T/iso/bundle/rancherd/images/rancherd-bootstrap-images.tar.zst"
    echo '[connection]' > "$T/nm/bridge-mgmt.nmconnection"
    mkdir -p "$T/iso/extensions"; echo ext > "$T/iso/extensions/harvester-host.raw"
    echo "harvester: v1.9.0" > "$T/iso/harvester-release.yaml"
    echo 'log line' > "$T/install.log"
    for c in blkdeactivate lvmconfig tune2fs udevadm mkfs.ext4 umount losetup curl blkid; do
        printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$c" "$T" > "$T/bin/$c"; chmod +x "$T/bin/$c"
    done
    cat > "$T/bin/mount" <<EOF
#!/bin/sh
echo "mount \$*" >> "$T/calls"
for a; do last="\$a"; done
mkdir -p "\$last"
EOF
    cat > "$T/bin/lsblk" <<EOF
#!/bin/sh
echo "lsblk \$*" >> "$T/calls"
case "\$*" in
  *NAME,LABEL*) printf '/dev/vda1 EFI\n/dev/vda2 SYSTEM\n/dev/vda3 COS_PERSISTENT\n/dev/vda4 HARV_LH_DEFAULT\n' ;;
  *) printf '/dev/vdb1 part\n' ;;
esac
EOF
    cat > "$T/bin/elemental3ctl" <<EOF
#!/bin/sh
echo "elemental3ctl \$*" >> "$T/calls"
ls "$T/plan/overlay/etc/NetworkManager/system-connections" > "$T/profiles-at-install"
exit \${E3CTL_RC:-0}
EOF
    chmod +x "$T/bin/"*
}

cleanup_t() {
    # only the test's own directory (made by mktemp in setup); KEEP=1 keeps it for debugging
    [ -z "${KEEP:-}" ] || { echo "kept $T"; return 0; }
    case "$T" in */harv-install-e3.??????) rm -rf -- "$T" ;; esac
}

run() {
    env -i PATH="$T/bin:/usr/bin:/bin" HARVESTER_E3_DIR="$T/plan" HARVESTER_DEVICE=/dev/vda E3CTL="$T/bin/elemental3ctl" \
        ISOMNT="$T/iso" NM_CONNECTIONS="$T/nm" HARVESTER_E3_WORK="$T/work" HARVESTER_INSTALLATION_LOG="$T/install.log" \
        "$@" bash "$SCRIPT" > "$T/out" 2>&1
}

# 1. ISO install on the OS disk
setup
run; rc=$?
check "1 exits 0" [ "$rc" = 0 ]
check "1 elemental3ctl install with description, target, overlay, hook" grep -qxF \
    "elemental3ctl --debug install --description $T/plan/install.yaml --target /dev/vda --overlay dir://$T/plan/overlay --config $T/plan/hook.sh" "$T/calls"
check "1 network profiles in the overlay before the install" grep -qx bridge-mgmt.nmconnection "$T/profiles-at-install"
check "1 profile mode 600" [ "$(stat -c %a "$T/plan/overlay/etc/NetworkManager/system-connections/bridge-mgmt.nmconnection")" = 600 ]
check "1 host extension in the overlay" [ -f "$T/plan/overlay/var/lib/extensions/harvester-host.raw" ]
check "1 ensure-sysext enabled in the overlay" [ -L "$T/plan/overlay/etc/systemd/system/sysinit.target.wants/ensure-sysext.service" ]
check "1 ensure-sysext unit" grep -q "BindsTo=systemd-sysext.service" "$T/plan/overlay/etc/systemd/system/ensure-sysext.service"
check "1 release file in the overlay's /etc" grep -qx "harvester: v1.9.0" "$T/plan/overlay/etc/harvester-release.yaml"
check "1 COS_PERSISTENT mounted" grep -qx "mount /dev/vda3 $T/work/persistent" "$T/calls"
check "1 RKE2 image archives for the first boot" [ -f "$T/work/persistent/.state/var-lib-rancher.bind/rke2/agent/images/harvester-images.tar.zst" ]
check "1 RKE2 image import cache turned on (empty .cache.json)" bash -c "f='$T/work/persistent/.state/var-lib-rancher.bind/rke2/agent/images/.cache.json'; [ -f \"\$f\" ] && [ ! -s \"\$f\" ]"
check "1 RKE2 image archives have whole-second mtimes (the import cache compares them in seconds)" bash -c "for f in '$T'/work/persistent/.state/var-lib-rancher.bind/rke2/agent/images/*.tar.zst; do case \$(stat -c %y \"\$f\") in *.000000000*) ;; *) exit 1 ;; esac; done"
check "1 rancherd image archives" [ -f "$T/work/persistent/.state/var-lib-rancher.bind/agent/images/rancherd-bootstrap-images.tar.zst" ]
check "1 log saved to /oem/install" [ -f "$T/work/oem/install/install.log" ]
check "1 /oem mounted as subvolume" grep -qx "mount -o subvol=@/oem /dev/vda2 $T/work/oem" "$T/calls"
check "1 no data disk formatted" bash -c "! grep -q mkfs.ext4 '$T/calls'"
check "1 every mount released" [ "$(grep -c '^mount ' "$T/calls")" = "$(grep -c '^umount ' "$T/calls")" ]
check "1 install before the image copy" bash -c "[ \$(grep -n '^elemental3ctl' '$T/calls' | cut -d: -f1) -lt \$(grep -n 'mount /dev/vda3' '$T/calls' | cut -d: -f1) ]"
cleanup_t

# 2. separate data disk
setup
run HARVESTER_DATA_DISK=/dev/vdb; rc=$?
check "2 exits 0" [ "$rc" = 0 ]
check "2 data disk formatted with its label" grep -qx "mkfs.ext4 -F -L HARV_LH_DEFAULT /dev/vdb" "$T/calls"
check "2 stale labels looked up on the data disk" grep -q "blkid -s LABEL -o value /dev/vdb1" "$T/calls"
cleanup_t

# 3. a failed elemental3ctl stops the script before anything else is written
setup
run E3CTL_RC=3; rc=$?
check "3 exits non-zero" [ "$rc" != 0 ]
check "3 no image copy after a failed install" [ ! -d "$T/work/persistent" ]
check "3 no log copy" [ ! -d "$T/work/oem" ]
cleanup_t

# 4. PXE: the ISO comes from HARVESTER_ISO_URL
setup
cat > "$T/bin/losetup" <<EOF
#!/bin/sh
echo "losetup \$*" >> "$T/calls"
case "\$1" in --show) echo /dev/loop7 ;; esac
EOF
cat > "$T/bin/curl" <<EOF
#!/bin/sh
echo "curl \$*" >> "$T/calls"
EOF
chmod +x "$T/bin/losetup" "$T/bin/curl"
# the loop-mounted ISO shows the bundle: let "mount" of the loop device link the test bundle
cat > "$T/bin/mount" <<EOF
#!/bin/sh
echo "mount \$*" >> "$T/calls"
for a; do last="\$a"; done
case "\$*" in *loop7*) rmdir "\$last" 2>/dev/null; ln -s "$T/iso" "\$last" ;; *) mkdir -p "\$last" ;; esac
EOF
run HARVESTER_ISO_URL=http://iso.example/harvester.iso; rc=$?
check "4 exits 0" [ "$rc" = 0 ]
check "4 ISO downloaded to COS_PERSISTENT" grep -q "curl -fL --retry 5 -o $T/work/persistent/.harvester-install.iso http://iso.example/harvester.iso" "$T/calls"
check "4 loop device released" grep -qx "losetup -d /dev/loop7" "$T/calls"
check "4 image archives from the downloaded ISO" [ -f "$T/work/persistent/.state/var-lib-rancher.bind/rke2/agent/images/rke2-images.linux-amd64.tar.zst" ]
cleanup_t

# 5. missing plan
setup
rm "$T/plan/hook.sh"
run; rc=$?
check "5 refuses without the hook" [ "$rc" != 0 ]
check "5 says what is missing" grep -q "hook.sh is missing" "$T/out"
check "5 elemental3ctl not run" [ ! -f "$T/profiles-at-install" ]
cleanup_t

# 6. no bundle: warn, still succeed (the first boot pulls the images)
setup
rm -rf "$T/iso/bundle"
run; rc=$?
check "6 exits 0 without a bundle" [ "$rc" = 0 ]
check "6 warns" grep -q "no image archives" "$T/out"
check "6 no image import cache without archives" [ ! -e "$T/work/persistent/.state/var-lib-rancher.bind/rke2/agent/images/.cache.json" ]
cleanup_t

# 7. no system extension on the ISO: refuse before installing
setup
rm -rf "$T/iso/extensions"
run; rc=$?
check "7 refuses without the host extension" [ "$rc" != 0 ]
check "7 elemental3ctl not run" [ ! -f "$T/profiles-at-install" ]
cleanup_t

echo "passed $PASS, failed $FAIL"
[ "$FAIL" = 0 ]
