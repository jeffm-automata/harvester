#!/bin/bash -ex

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"

source $SCRIPT_DIR/lib.sh
UPGRADE_TMP_DIR=$HOST_DIR/usr/local/upgrade_tmp
STATE_DIR=$HOST_DIR/run/initramfs/cos-state
MAX_PODS=200

# stop_node_upgrade CAUSE
# Ends this node job as failed and asks that it is not retried. Use it only when retrying cannot help and the node
# runs the OS it ran before this job, for example when the new OS failed to boot and the node came back on the
# previous one. CAUSE (one line) becomes the container's termination message (/dev/termination-log, Kubernetes default
# terminationMessagePolicy File); the controller shows it in the node's upgrade status. With a controller that passes
# HARVESTER_UPGRADE_NODE_NO_RETRY_EXIT_CODE, the container exits with that code (through do_upgrade_node.sh) and the
# Job fails at once. Without it, the job exits 1 as before and do_upgrade_node.sh does not retry it in the container;
# the Job itself still starts new pods until its backoff limit (e3_job_after_stop says so to the operator).
stop_node_upgrade()
{
  local cause="$1"
  if [ -n "$HARVESTER_UPGRADE_NODE_NO_RETRY_EXIT_CODE" ]; then
    echo "[ERROR] the upgrade of this node stops; its Job fails now and is not retried: $cause"
  else
    echo "[ERROR] this pod of the node's upgrade Job stops without retrying in the pod; the Job decides about new pods: $cause"
  fi
  printf '%s\n' "$cause" > /dev/termination-log || echo "could not write /dev/termination-log"
  if [ -n "$HARVESTER_UPGRADE_NODE_NO_RETRY_EXIT_CODE" ] && [ -n "$UPGRADE_NODE_NO_RETRY_FILE" ]; then
    touch "$UPGRADE_NODE_NO_RETRY_FILE"
    exit "$HARVESTER_UPGRADE_NODE_NO_RETRY_EXIT_CODE"
  fi
  touch /tmp/skip-retry-with-fail
  exit 1
}

# node_job_cause HEAD REASONS TAIL
# Prints the one-line CAUSE for stop_node_upgrade: HEAD, REASONS, TAIL. The controller copies at most
# NODE_JOB_CAUSE_MAX (1024) bytes of the termination message into the node's upgrade status and the Upgrade's
# message, and cuts the end. So the line keeps the reasons right after HEAD, and when it would be longer it shortens
# the REASONS (ending them with " ...", never inside a UTF-8 character) so that TAIL, what happens next and what the
# operator does, is kept too. The reasons keep at least NODE_JOB_CAUSE_MIN_REASONS bytes; with a longer HEAD and TAIL
# the controller cuts the TAIL. Line breaks in REASONS become "; ".
NODE_JOB_CAUSE_MAX=1024
NODE_JOB_CAUSE_MIN_REASONS=300
node_job_cause()
{
  local LC_ALL=C
  local head="$1" reasons="$2" tail="$3" room i b want
  reasons="${reasons//$'\r'/}"
  reasons="${reasons//$'\n'/; }"
  room=$((NODE_JOB_CAUSE_MAX - ${#head} - ${#tail}))
  [ "$room" -ge "$NODE_JOB_CAUSE_MIN_REASONS" ] || room=$NODE_JOB_CAUSE_MIN_REASONS
  if [ "${#reasons}" -gt "$room" ]; then
    reasons="${reasons:0:room-4}"
    # no half UTF-8 character at the end: find the last byte that starts a character (not 10xxxxxx) among the last
    # four, and drop the character from there when the cut left fewer bytes than its lead byte announces
    for ((i = ${#reasons} - 1; i >= 0 && i >= ${#reasons} - 4; i--)); do
      printf -v b '%d' "'${reasons:i:1}"
      [ "$b" -ge 128 ] && [ "$b" -lt 192 ] && continue
      want=1
      if [ "$b" -ge 240 ]; then want=4; elif [ "$b" -ge 224 ]; then want=3; elif [ "$b" -ge 192 ]; then want=2; fi
      [ $((${#reasons} - i)) -lt "$want" ] && reasons="${reasons:0:i}"
      break
    done
    reasons="$reasons ..."
  fi
  printf '%s%s%s' "$head" "$reasons" "$tail"
}

cleanup_incomplete_state_file() {
  STATE_FILE=${STATE_DIR}/state.yaml

  INCOMPLETE_STATE_FILE=0
  if [[ ! -f $STATE_FILE ]]; then
      INCOMPLETE_STATE_FILE=0
  else
    found=$(yq '.state| has("label")' ${STATE_FILE})
    if [[ $found == "false" ]]; then
        INCOMPLETE_STATE_FILE=1
    fi
  fi

  if [[ $INCOMPLETE_STATE_FILE == 1 ]]; then
    echo "Start to remove the incomplete state.yaml"
    mount -o rw,remount ${STATE_DIR}
    cp ${STATE_FILE} ${STATE_FILE}.bak
    rm -f ${STATE_FILE}
    mount -o ro,remount ${STATE_DIR}
  fi
}

sparsify_passive_img()
{
  # See https://github.com/harvester/harvester/issues/7518
  PASSIVE_IMG=${STATE_DIR}/cOS/passive.img
  if [ -f $PASSIVE_IMG ]; then
    echo "Ensuring $PASSIVE_IMG is sparse..."
    mount -o rw,remount ${STATE_DIR}
    echo "  was: $(du -h $PASSIVE_IMG)"
    fallocate --dig-holes $PASSIVE_IMG
    echo "  now: $(du -h $PASSIVE_IMG)"
    mount -o ro,remount ${STATE_DIR}
  else
    echo "$PASSIVE_IMG does not exist"
  fi
}

# elemental scans /dev for blockdevices and checks for their mount points
# if the disk is already mounted then the current logic remounts them as read/write partition
# and if a partition is not mounted elemental tries to just mount it as a read/write partition
# in case of multipath devices, the /dev/mapper device is not detected, and elemental
# finds the path making the disk as not mounted.
# due to change introduced by https://github.com/rancher/elemental-toolkit/pull/2302 elemental reconciles
# the actual disk partition in use and finds the correct mapper device related to the cos partition
# however the logic still scans the underlying disk for mount path
# elemental assumes disk is not mounted and tries to mount the mapper device to a new partition
# in the case, below COS_STATE is normally mounted as a readonly partition under /run/initramfs/cos-state
# when multipath is enabled for boot disks, elemental tries to mount COS_STATE under /run/cos/state
# the partition is mounted as readonly partition as elemental is not aware that the partition is already mounted
# this results in upgrade being broken since the partition is mounted in readonly state, and we need to ensure
# remount option is select. Mounting the partition under /run/cos/state works around this,
# as elemental now finds a disk mounted under /run/cos/state and uses the `remount` option to mount the partition
check_and_mount_state(){
  local MAPPER_IN_USE=$(chroot ${HOST_DIR} blkid -L COS_STATE | grep mapper)
  if [ -n "$MAPPER_IN_USE" ]; then
    echo "mapper devices in use, performing mount of COS_STATE partition"
    mkdir -p ${HOST_DIR}/run/cos/state
    chroot ${HOST_DIR} mount -L COS_STATE /run/cos/state
  fi
}

is_mounted()
{
  mount | awk -v DIR="$1" '{ if ($3 == DIR) { exit 0 } } ENDFILE { exit 1 }'
}

clean_up_tmp_files()
{
  if [ -n "$tmp_rootfs_mount" ] && is_mounted "$tmp_rootfs_mount"; then
    echo "Try to unmount $tmp_rootfs_mount..."
    umount $tmp_rootfs_mount || echo "Umount $tmp_rootfs_mount failed with return code: $?"
  fi
  echo "Clean up tmp files..."
  if [ -n "$NEW_OS_SQUASHFS_IMAGE_FILE" ]; then
    echo "Try to remove $NEW_OS_SQUASHFS_IMAGE_FILE..."
    rm -vf "$NEW_OS_SQUASHFS_IMAGE_FILE"
  fi
  if [ -n "$tmp_rootfs_squashfs" ]; then
    echo "Try to remove $tmp_rootfs_squashfs..."
    rm -vf "$tmp_rootfs_squashfs"
  fi

  if is_mounted "/run/cos/state"; then
    echo "Trying to unmount /run/cos/state"
    umount /run/cos/state || echo "Umount /run/cos/state failed with return code: $?"
  fi
}

# Create a systemd service on host to reboot the host if this running pod succeeds.
# This prevents job become from entering `Error`.
reboot_if_job_succeed()
{
  cat > $HOST_DIR/tmp/upgrade-reboot.sh << EOF
#!/bin/bash -ex
HARVESTER_UPGRADE_POD_NAME=$HARVESTER_UPGRADE_POD_NAME

EOF

  cat >> $HOST_DIR/tmp/upgrade-reboot.sh << 'EOF'
source /etc/bash.bashrc.local
pod_id=$(crictl pods --name $HARVESTER_UPGRADE_POD_NAME --namespace harvester-system -o json | jq -er '.items[0].id')

# get `upgrade` container ID
container_id=$(crictl ps --pod $pod_id --name apply -o json -a | jq -er '.containers[0].id')
container_state=$(crictl inspect $container_id | jq -er '.status.state')

if [ "$container_state" = "CONTAINER_EXITED" ]; then
  container_exit_code=$(crictl inspect $container_id | jq -r '.status.exitCode')

  if [ "$container_exit_code" = "0" ]; then
    sleep 10

    # workaround for https://github.com/harvester/harvester/issues/2865
    # kubelet could start from old manifest first and generate a new manifest later.
    rm -f /var/lib/rancher/rke2/agent/pod-manifests/*

    reboot
    exit 0
  fi
fi

exit 1
EOF

  chmod +x $HOST_DIR/tmp/upgrade-reboot.sh

  cat > $HOST_DIR/run/systemd/system/upgrade-reboot.service << 'EOF'
[Unit]
Description=Upgrade reboot
[Service]
Type=simple
ExecStart=/tmp/upgrade-reboot.sh
Restart=always
RestartSec=10
EOF

  chroot $HOST_DIR systemctl daemon-reload
  chroot $HOST_DIR systemctl start upgrade-reboot
}

preload_images()
{
  export CONTAINER_RUNTIME_ENDPOINT=unix:///$HOST_DIR/run/k3s/containerd/containerd.sock
  export CONTAINERD_ADDRESS=$HOST_DIR/run/k3s/containerd/containerd.sock

  CTR="$HOST_DIR/$(readlink $HOST_DIR/var/lib/rancher/rke2/bin)/ctr"
  if [ -z "$CTR" ];then
    echo "Fail to get host ctr binary."
    exit 1
  fi

  import_image_archives_from_repo "common" "$UPGRADE_TMP_DIR"

  # RKE2 images might be needed during nodes upgrade.
  # A waiting-for-upgrade node doesn't load RKE2 images yet because its RKE2
  # server/agent doesn't restart. We need to preload RKE2 images beforehand.
  import_image_archives_from_repo "rke2" "$UPGRADE_TMP_DIR"

  download_image_archives_from_repo "rke2" $HOST_DIR/var/lib/rancher/rke2/agent/images
  download_image_archives_from_repo "agent" $HOST_DIR/var/lib/rancher/agent/images
}

# return the running VM count
# if `kubectl get vmi` failed, then return "failed to get" for troubleshooting
get_running_vm_count()
{
  local vmioutput=/tmp/vmioutput.yaml
  rm -f "$vmioutput"
  local EXIT_CODE=0

  kubectl get vmi -A -l kubevirt.io/nodeName=$HARVESTER_UPGRADE_NODE_NAME -o yaml > "$vmioutput" || EXIT_CODE=$?

  if [[ "$EXIT_CODE" -eq 0 ]]; then
    local count=$(yq e '.items |  map(select(.status.phase!="Succeeded")) | length' "$vmioutput")
    echo "$count"
  else
    echo "failed to get"
  fi
  rm -f "$vmioutput"
}

wait_vms_out()
{
  local vm_count="$(get_running_vm_count)"

  until [ "$vm_count" = "0" ]
  do
    echo "Waiting for VM shutdown...(count: $vm_count)"
    sleep 5
    vm_count="$(get_running_vm_count)"
  done
  echo "all VMs are down"
}

wait_vms_out_or_shutdown()
{
  local vm_count

  while [ true ]; do
    vm_count="$(get_running_vm_count)"

    if [ "$vm_count" = "0" ]; then
      break
    fi

    check_migrations_phase "Scheduling"
    check_migrations_phase "Pending"
    check_migrations_phase "Failed"

    echo "Waiting for VM live-migration or shutdown...(count: $vm_count)"
    sleep 5
  done
  echo "all VMs on node $HARVESTER_UPGRADE_NODE_NAME have been live-migrated or shutdown"
}

check_migrations_phase() {
  local migration_phase="${1}"
  local running_vmis=($(kubectl get vmi -A -lkubevirt.io/nodeName="${HARVESTER_UPGRADE_NODE_NAME}" -ojsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}'))
  for vmi in "${running_vmis[@]}"; do
    vmi_namespace=$(echo "${vmi}" | cut -d '/' -f1)
    vmi_name=$(echo "${vmi}" | cut -d '/' -f2)
    vmims=($(kubectl get vmim -n "${vmi_namespace}" -lkubevirt.io/vmi-name=${vmi_name} -ojsonpath="{.items[?(@.status.phase=='${migration_phase}')].metadata.name}"))
    for vmim in "${vmims[@]}"; do
      # filter out non-upgrade related vmims to avoid shutting down the vm due
      # to any previous unrelated pre-upgrade migration failures.
      # the vmim's name prefix is used as the filter because the vmim doesn't
      # have any labels or annotations that reference the upgrade resource.
      # all upgrade-related vmims have the 'kubevirt-evacuation-' prefix.
      if [[ "${vmim}" != "kubevirt-evacuation"* ]]; then
        echo "skipping non-upgrade related vmim ${vmim}"
        continue
      fi

      echo "found virtual machine migration. phase:${migration_phase}, node:${HARVESTER_UPGRADE_NODE_NAME}, ns: ${vmi_namespace}, vm:${vmi_name}, vmim:${vmim}"

      # if the warning events confirmed a migration failure, shutdown this vm
      if [ "${migration_phase}" = "Failed" ]; then
        warnings=$(kubectl -n "${vmi_namespace}" events --for=virtualmachineinstancemigration/"${vmim}" --types=warning -ojsonpath='{.items[*].reason}' 2>/dev/null)
        if [ ! -z "${warnings}" ]; then
          if echo "${warnings}" | grep -i -q "failedmigration"; then
            echo "shutting down virtual machine ${vmi_namespace}/${vmi_name} due to failed migration. vmim: ${vmi_namespace}/${vmim}, reasons: ${warnings}"
            virtctl -n "${vmi_namespace}" stop "${vmi_name}" || true # don't fail upgrade if virtctl failed
          fi
        fi
      fi
    done
  done
}

shutdown_repo_vm() {
  # We don't need to live-migrate upgrade repo VM. Just make sure it's up when we need it.
  # Shutdown it if it's running on this upgrading node.
  repo_vm_name="upgrade-repo-$HARVESTER_UPGRADE_NAME"
  repo_node=$(kubectl get vmi -n harvester-system $repo_vm_name -o yaml | yq -e e '.status.nodeName' -)
  if [ "$repo_node" = "$HARVESTER_UPGRADE_NODE_NAME" ]; then
    echo "Stop upgrade repo VM: $repo_vm_name"
    virtctl stop $repo_vm_name -n harvester-system
  fi
}

shutdown_vms_on_node()
{
  kubectl get vmi -A -l kubevirt.io/nodeName=$HARVESTER_UPGRADE_NODE_NAME -o json |
    jq -r '.items[] | [.metadata.name, .metadata.namespace] | @tsv' |
    while IFS=$'\t' read -r name namespace; do
      if [ -z "$name" ]; then
        break
      fi
      echo "Stop ${namespace}/${name}"
      virtctl stop $name -n $namespace
    done
}

command_prepare()
{
  wait_repo
  detect_repo
  detect_upgrade
  check_version
  preload_images
}

wait_evacuation_pdb_gone()
{
  # TODO: fine-tune this to per-VM check
  until ! kubectl get pdb -o name -A | grep kubevirt-migration-pdb-kubevirt-evacuation-
  do
    echo "Waiting for evacuation PDB gone..."
    sleep 5
  done
}

recover_rancher_system_agent() {
  chroot "$HOST_DIR" /bin/bash -c "rm -rf /run/systemd/system/rancher-system-agent.service.d && systemctl daemon-reload && systemctl restart rancher-system-agent.service"
}

wait_longhorn_engines() {
  local node_count=$(kubectl get nodes --selector=harvesterhci.io/managed=true,node-role.harvesterhci.io/witness!=true -o json | jq -r '.items | length')

  while true; do
    local unhealthy_found=0

    # For each running engine and its volume
    while read -r lh_engine lh_volume; do
      echo Checking running engine "${lh_engine}..."

      if [ -f "/tmp/skip-$lh_volume" ]; then
        echo "Skip $lh_volume."
        continue
      fi

      # Wait until volume turn healthy (except two-node clusters)
      if [ $node_count -gt 2 ];then
        robustness=$(kubectl get volumes.longhorn.io/$lh_volume -n longhorn-system -o jsonpath='{.status.robustness}')
        if [ "$robustness" != "healthy" ]; then
          echo "Volume $lh_volume is not healthy."
          unhealthy_found=1
          break
        fi
      else
        # two node situation, make sure maximum two replicas are healthy
        expected_replicas=2

        # replica 1 case
        volume_replicas=$(kubectl get volumes.longhorn.io/$lh_volume -n longhorn-system -o jsonpath='{.spec.numberOfReplicas}')
        if [ $volume_replicas -eq 1 ]; then
          expected_replicas=1
        fi

        ready_replicas=$(kubectl get engines.longhorn.io/$lh_engine -n longhorn-system -o json |
                            jq -r '.status.replicaModeMap // {} | to_entries | map(select(.value == "RW")) | length')
        if [ $ready_replicas -lt $expected_replicas ]; then
          echo "Volume $lh_volume does not have enough healthy replicas."
          unhealthy_found=1
          break
        fi
      fi
    done < <(
      kubectl get engines.longhorn.io -n longhorn-system -o json |
        jq -r '.items | map(select(.status.currentState == "running")) | map(.metadata.name + " " + .metadata.labels.longhornvolume) | .[]'
    )

    if [ $unhealthy_found -eq 0 ]; then
      echo "All Longhorn volumes are healthy."
      break
    fi

    echo "Waiting for all Longhorn volumes to be healthy..."
    sleep 10
  done
}

command_pre_drain() {
  recover_rancher_system_agent

  wait_longhorn_engines

  # Shut down non-live migratable VMs
  upgrade-helper vm-live-migrate-detector "$HARVESTER_UPGRADE_NODE_NAME" --shutdown --upgrade "$HARVESTER_UPGRADE_NAME"

  # Live migrate VMs
  kubectl taint node $HARVESTER_UPGRADE_NODE_NAME --overwrite kubevirt.io/drain=draining:NoSchedule

  # Wait for VM migrated
  wait_vms_out_or_shutdown

  # KubeVirt's pdb might cause drain fail
  wait_evacuation_pdb_gone

  remove_rke2_canal_config
  disable_rke2_charts

  # switch ingress
  switch_ingress
}

get_node_rke2_version() {
  kubectl get node $HARVESTER_UPGRADE_NODE_NAME -o yaml | yq -e e '.status.nodeInfo.kubeletVersion' -
}

upgrade_rke2() {
  patch_file=$(mktemp -p $UPGRADE_TMP_DIR)

cat > $patch_file <<EOF
spec:
  kubernetesVersion: $REPO_RKE2_VERSION
  rkeConfig: {}
EOF

  kubectl patch clusters.provisioning.cattle.io local -n fleet-local --patch-file $patch_file --type merge
}

wait_rke2_upgrade() {
  # RKE2 doesn't show '-rcX' in nodeInfo, so we remove '-rcX' in $REPO_RKE2_VERSION.
  # Warning: we can't upgrade from a '-rcX' to another in the same minor version like v1.22.12-rc1+rke2r1 to v1.22.12-rc2+rke2r1.
  REPO_RKE2_VERSION_WITHOUT_RC=$(echo -n $REPO_RKE2_VERSION | sed 's/-rc[[:digit:]]*//g')
  until [ "$(get_node_rke2_version)" = "$REPO_RKE2_VERSION_WITHOUT_RC" ]
  do
    echo "Waiting for RKE2 to be upgraded..."
    sleep 5
  done
}

clean_rke2_archives() {
  yq -e -o=json e ".images.rke2" "$CACHED_BUNDLE_METADATA" | jq -r '.[] | [.list, .archive] | @tsv' |
    while IFS=$'\t' read -r list archive; do
      rm -f "$HOST_DIR/var/lib/rancher/rke2/agent/images/$(basename $archive)"
      rm -f "$HOST_DIR/var/lib/rancher/rke2/agent/images/$(basename $list)"
    done
}

remove_rke2_canal_config() {
  rm -f "$HOST_DIR/var/lib/rancher/rke2/server/manifests/rke2-canal-config.yaml"
}

# Disable snapshot-controller related charts because we manage them in Harvester.
# RKE2 enables these charts by default after v1.25.7 (https://github.com/rancher/rke2/releases/tag/v1.25.7%2Brke2r1)
disable_rke2_charts() {
  cat > "$HOST_DIR/etc/rancher/rke2/config.yaml.d/40-disable-charts.yaml" <<EOF
disable:
- rke2-snapshot-controller
- rke2-snapshot-controller-crd
- rke2-snapshot-validation-webhook
EOF
}

# host / is mounted under /host in the upgrade pod
set_max_pods() {
cat > /host/etc/rancher/rke2/config.yaml.d/99-max-pods.yaml <<EOF
kubelet-arg:
- "max-pods=$MAX_PODS"
EOF
}

# system-reserved/kube-reserved is required if we want to set cpu-manager-policy to static
set_reserved_resource() {
  local cores=$(chroot $HOST_DIR nproc)
  local reservedCPU=$(calculateCPUReservedInMilliCPU $cores $MAX_PODS)
  # make system:kube cpu reservation ration 2:3
  local systemReservedCPU=$((reservedCPU * 2 * 2 / 5))
  local kubeReservedCPU=$((reservedCPU * 2 * 3 / 5))
  local systemReserverConfig="$HOST_DIR/etc/rancher/rke2/config.yaml.d/99-z00-harvester-reserved-resources.yaml"
  if [ ! -e $systemReserverConfig ]; then
    cat > $systemReserverConfig << EOF
kubelet-arg+:
- "system-reserved=cpu=${systemReservedCPU}m"
- "kube-reserved=cpu=${kubeReservedCPU}m"
EOF
  fi
}

set_rke2_device_permissions() {
  local rke2DevicePermissionConfig="$HOST_DIR/etc/rancher/rke2/config.yaml.d/91-harvester-cdi.yaml"
  if [ ! -e $rke2DevicePermissionConfig ]; then
    cat > $rke2DevicePermissionConfig << EOF
# handle the permission issue of Longhorn for CDI
"nonroot-devices": true
EOF
  fi
}

# Delete the cpu_manager_state file during the initramfs stage. During a reboot, this state file is always reverted
# because it was originally created during the system installation, becoming part of the root filesystem. As a result,
# the policy in cpu_manager_state file is "none" (default policy) after reboot. If we've already set the cpu-manager-policy
# to "static" before reboot, this mismatch can prevent kubelet from starting, and make the entire node unavailable.
set_oem_cleanup_kubelet() {
  cat > $HOST_DIR/oem/91_cleanup_kubelet.yaml << EOF
name: Cleanup Kubelet
stages:
    initramfs:
        - commands:
            - rm -f /var/lib/kubelet/cpu_manager_state
EOF
}

calculateCPUReservedInMilliCPU() {
  local cores=$1
  local maxPods=$2

  # This shouldn't happen
  if (( $cores <= 0 || $maxPods <= 0 )); then
    echo 0
    return
  fi

  local reserved=0

  # 6% of the first core (60 milliCPU)
  reserved=$(( $reserved + 6 * 1000 / 100 ))

  # 1% of the next core (up to 2 cores) (10 milliCPU)
  if (( cores > 1 )); then
    reserved=$(( $reserved + 1 * 1000 / 100 ))
  fi

  # 0.5% of the next 2 cores (up to 4 cores) (5 milliCPU)
  if (( cores > 2 )); then
    reserved=$(( $reserved + 2 * 500 / 100 ))
  fi

  # 0.25% of any cores above 4 cores (2.5 milliCPU per core)
  if (( cores > 4 )); then
    reserved=$(( $reserved + (cores - 4) * 250 / 100 ))
  fi

  # If the maximum number of Pods per node is beyond the default of 110,
  # reserve an extra 400 mCPU in addition to the preceding reservations.
  if (( maxPods > 110 )); then
    reserved=$(( $reserved + 400 ))
  fi

  echo $reserved
}

generate_networkmanager_config() {
   if [ -z "$UPGRADE_PREVIOUS_VERSION" ]; then
    detect_upgrade
  fi

  # NetworkManager is new in Harvester v1.7.0, and we can only upgrade to
  # v1.7.x from v1.6.x, which means we only need to generate NetworkManager
  # config if the previous version is v1.6.x.
  if [[ ! "$UPGRADE_PREVIOUS_VERSION" =~ ^v1\.6\.[0-9]$ ]]; then
    echo "version: $UPGRADE_PREVIOUS_VERSION does not require generating NetworkManager config"
    return
  fi

  local CUSTOM90_FILE="${HOST_DIR}/oem/90_custom.yaml"
  if [[ -f "$CUSTOM90_FILE" ]]; then
    # We need to ensure /var/lib/NetworkManager is in the list of persistent paths
    local current_paths_line=$(grep 'PERSISTENT_STATE_PATHS:.*/var/lib/wicked' $CUSTOM90_FILE)
    if [ -n "$current_paths_line" ]; then
      if ! [[ "$current_paths_line" =~ "/var/lib/NetworkManager" ]]; then
        echo "Adding /var/lib/NetworkManager to PERSISTENT_STATE_PATHS in $CUSTOM90_FILE"
        sed -i 's%PERSISTENT_STATE_PATHS:.*/var/lib/wicked%& /var/lib/NetworkManager /etc/NetworkManager%' $CUSTOM90_FILE
        local updated_paths_line=$(grep 'PERSISTENT_STATE_PATHS:.*/var/lib/wicked' $CUSTOM90_FILE)
        if ! [[ "$updated_paths_line" =~ "/var/lib/NetworkManager" ]]; then
          echo "Failed to add /var/lib/NetworkManager to PERSISTENT_STATE_PATHS in $CUSTOM90_FILE"
        fi
      fi
    else
      echo "Unable to find expected PERSISTENT_STATE_PATHS line in $CUSTOM90_FILE"
    fi
  else
    echo "File not found: $CUSTOM90_FILE"
  fi

  echo "Generating NetworkManager config..."
  # Whether this succeeds or fails, it will print a message either way...
  /usr/local/bin/harvester-installer generate-network-config --config ${HOST_DIR}/oem/harvester.config --connection-path ${HOST_DIR}/usr/local/.state/etc-NetworkManager.bind/system-connections 2>&1
  # ...but because we're running with set -e, if the above fails, the script
  # will abort, and the rest of the OS upgrade will not proceed.  If that
  # happens, the upgrade job will probably be re-run indefinitely.  Is it
  # better to get stuck here in that way?  Or would it be better to barrel
  # on regardless and continue the OS upgrade with the knowledge that
  # when the node comes back up after reboot, networking may be broken?

  # In case the system is configured for DHCP, we need to try to keep the
  # previous DHCP client ID to ensure that IP addresses don't change on
  # upgrade.  If we're using DHCP, there will be exactly one NM connection
  # profile which includes the string "method=auto" (it will be either
  # bridge-mgmt or vlan-mgmt), and there will also be a wicked DHCP lease
  # file.  To be careful, we assign to arrays here to be sure that there's
  # only one matching NM connection profile, and one wicked lease file.
  # If either of these things are not true, we do nothing.
  local dhcp_connection_profiles=($(grep -l '^method=auto$' ${HOST_DIR}/usr/local/.state/etc-NetworkManager.bind/system-connections/*nmconnection 2>/dev/null))
  local wicked_leases=($(ls ${HOST_DIR}/var/lib/wicked/lease*xml 2>/dev/null))
  if [ ${#dhcp_connection_profiles[@]} -eq 1 ] && [ ${#wicked_leases[@]} -eq 1 ]; then
    echo "Found wicked lease and DHCP connection profile, attempting to update DHCP client ID"
    local dhcp_client_id=$(yq '.lease."ipv4:dhcp".client-id // ""' ${wicked_leases[0]})
    if [ -n "$dhcp_client_id" ]; then
      if ! grep -q ^dhcp-client-id ${dhcp_connection_profiles[0]}; then
        echo "Adding DHCP client ID to ${dhcp_connection_profiles[0]}"
        sed -i /^method=auto$/adhcp-client-id=$dhcp_client_id ${dhcp_connection_profiles[0]}
      else
        echo "DHCP client ID already set in ${dhcp_connection_profiles[0]} - will not update"
      fi
    else
      echo "Unable to find DHCP client ID in ${wicked_leases[0]}"
    fi
  fi
}

generate_hostname_persistance() {
   if [ -z "$UPGRADE_PREVIOUS_VERSION" ]; then
    detect_upgrade
  fi

  # NetworkManager is new in Harvester v1.7.0
  # nodes installed via v1.5.x or lower which may have used fqdn hostnames
  # only render short hostname in the k8s node name however the
  # harvester.config and /oem/90_custom.yaml set hostname to fqdn 
  # the /oem/90_custom.yaml sets hostname to fqdn as part which was ignored
  # we need to ensure the hostname does not change after bump to NetworkManager
  # as this will cause the node to be re-registered with apiserver using 
  # the fqdn hostname which will cause upgrade to break as the node never 
  # completes the upgrade
  if [[ ! "$UPGRADE_PREVIOUS_VERSION" =~ ^v1\.6\.[0-9]$ ]]; then
    echo "version: $UPGRADE_PREVIOUS_VERSION does not require generating Hostname override"
    return
  fi

  # Just in case Hostname override has already been generated
  # and/or potentially modified by the user, let's not overwrite it.
  if [ -e ${HOST_DIR}/oem/92_hostname_override.yaml ]; then
    echo "skipping hostname override config generation (${HOST_DIR}/oem/92_hostname_override.yaml already exists)"
    return
  fi

  HARVESTER_CONFIG_HOSTNAME=$(cat ${HOST_DIR}/oem/harvester.config | yq -r .os.hostname)
  CURRENT_HOSTNAME=$(${HOST_DIR}/usr/bin/hostname)

  if [ "$CURRENT_HOSTNAME" = "$HARVESTER_CONFIG_HOSTNAME" ]; then
    echo "skipping hostname override config generation as current hostname matches harvester config"
    return
  fi

  echo "Generating Hostname override"
  cat > ${HOST_DIR}/oem/92_hostname_override.yaml << EOF
name: "ensure hostname persists across upgrade to NetworkManager"
stages:
   network:
     - hostname: $CURRENT_HOSTNAME
EOF
}

set_nic_names_by_mac_address() {
  # get current third_party_kernel_args
  local args=$(chroot $HOST_DIR grub2-editenv /oem/grubenv list |grep third_party_kernel_args | awk -F"third_party_kernel_args=" '{print $2}')

  local update_args=0
  # append ifname=name:mac for all existing en* interfaces
  for i in $HOST_DIR/sys/class/net/en* ; do
    [ -e "$i" ] || continue
    [ -e "$i/address" ] || continue
    local name=$(basename $i)
    local mac=$(cat "$i/address")
    if [ -f "$i/bonding_slave/perm_hwaddr" ]; then
      mac=$(cat "$i/bonding_slave/perm_hwaddr")
    fi
    # don't add duplicates if there's already an ifname= for this mac address
    [[ "$args" =~ ifname=[^[:space:]]+:$mac ]] && continue
    args="$args ifname=$name:$mac"
    update_args=1
  done

  if [ $update_args -eq 1 ]; then
    # save updated third_party_kernel_args
    chroot $HOST_DIR grub2-editenv /oem/grubenv set third_party_kernel_args="${args}"
  fi
}

# ---- Moving a node to Elemental 3 -----------------------------------------------------------------------------------
# A release whose harvester-release.yaml carries an "elemental3" block (lib.sh: REPO_E3_*) moves each node to
# Elemental 3 instead of running "elemental upgrade". Both moves are the Elemental 3 tool's (elemental3ctl, from this
# image, copied to the host and run in the host's namespaces):
#   - a node on Elemental 1 is migrated in place by "elemental3ctl migrate" (check, repartition, prepare, install,
#     arm), with Harvester's parts in elemental3/migrate.yaml and the prepare hook elemental3/migrate-hook.sh; the new
#     system boots once on trial with the old one kept as the fallback; the tool's boot assessment confirms it when
#     the health check elemental3/node-ready.sh holds (this node Ready on that boot), and otherwise reboots, and the
#     old boot loader starts the old system again (e3m_migrate_os, e3m_migrate_trial);
#   - a node that already runs Elemental 3 is upgraded by "elemental3ctl upgrade --trial" to the OS tree this image
#     carries when the release's "os" differs from the node's PRETTY_NAME (e3m_tool_upgrade_os), with the same trial
#     boot, health check and fallback to the previous snapshot; the new snapshot runs the release's host extension and
#     the previous snapshot the one it ran (e3m_extension_prepare, e3m-convert ext-*).
# Both use two job flows (elemental3.jobFlow):
#   two-pass (default): the job reboots the host while its container still runs; the Job replaces the failed pod when
#     the node is Ready again, post-drain runs again, and finds the new system confirmed (exit 0) or the node back on
#     the previous system (stop_node_upgrade: no retry, the Job fails, the node is marked Failed, the upgrade stops).
#   single: Harvester's own flow (exit 0, upgrade-reboot.service); the new system confirms itself after its trial
#     boot; a node that comes back on the previous system stays "Waiting Reboot" (the controller cannot tell).
# Harvester's done criterion is unchanged: the node's osImage must equal the release's "os".
# e3m-convert (elemental3-interim/) keeps only Harvester's host steps the tool does not do: stage, stage-os,
# upgrade-precheck, the fix-ups of a converted node (carry-units, label-rke2, carry-time), and the host extension of
# each snapshot on an OS upgrade (ext-current, ext-prepare, ext-bind, ext-confirm).
E3M_CONVERT="${E3M_CONVERT:-/usr/local/bin/e3m-convert}"
E3M_STAGING=/usr/local/e3-migration                    # staging directory on the host (COS_PERSISTENT, kept across reboots)
E3_TOOL="$E3M_STAGING/elemental3ctl"                   # this image's elemental3ctl, staged on the host by e3m-convert
E3_TRIAL_MARK="$E3M_STAGING/tool-trial"                 # "<Upgrade> <snapshot on trial>": the trial this Upgrade armed
E3_NODE_READY_SRC="${E3_NODE_READY_SRC:-/usr/local/share/elemental3/node-ready.sh}"
E3_NODE_READY=/var/lib/harvester-upgrade/elemental3-node-ready.sh  # on /var: every snapshot sees it at boot
E3_TRIAL_STABLE="${E3_TRIAL_STABLE:-30}"               # seconds the node must stay Ready on its trial boot
E3_TRIAL_ROOT_WAIT="${E3_TRIAL_ROOT_WAIT:-300}"        # the trial boot's bound on waiting for the root device
E3_MIGRATE_CONFIG_SRC="${E3_MIGRATE_CONFIG_SRC:-/usr/local/share/elemental3/migrate.yaml}"
E3_MIGRATE_HOOK_SRC="${E3_MIGRATE_HOOK_SRC:-/usr/local/share/elemental3/migrate-hook.sh}"
E3_MIGRATE_CONFIG="$E3M_STAGING/migrate.yaml"          # the tool's migrate configuration on the host
E3_MIGRATE_HOOK="$E3M_STAGING/bin/migrate-hook"        # its prepareHook (next to e3m-convert, whose functions it uses)
E3_MIGRATE_MARK="$E3M_STAGING/migrate-trial"           # "<Upgrade>": this Upgrade armed the migration's trial; "<Upgrade> done"

e3m_reboot_host_and_wait()
{
  # reboot from a transient systemd timer on the host (30 s), so that this container is not the reboot's parent
  chroot $HOST_DIR systemd-run --unit "e3m-reboot-$(date +%s)" --on-active=30 --timer-property=AccuracySec=1s systemctl reboot
  echo "e3m: the host reboots in 30 s; this pod ends with it and the Job starts a new one"
  sleep 900
  echo "e3m: the host did not reboot within 900 s"
  exit 1
}

e3m_reboot()
{
  if [ "${REPO_E3_JOB_FLOW:-two-pass}" = single ]; then reboot_if_job_succeed; else e3m_reboot_host_and_wait; fi
}

e3m_upgrade_os()
{
  # The node's migration state, from the tool (which also reads the state the interim script left on nodes it
  # converted), decides: the conversion's own trial boot, an upgrade of a node that runs Elemental 3, or a migration.
  local st kind phase mark
  e3m_stage
  st=$(e3_migrate status) || { echo "e3m: elemental3ctl migrate status failed; retried"; exit 1; }
  echo "e3m: migrate status: $st"
  kind=$(e3_status_field "$st" hostKind); phase=$(e3_status_field "$st" phase)
  mark=$(cat "$HOST_DIR$E3_MIGRATE_MARK" 2>/dev/null || true)
  if [ "$kind" = elemental3 ] && { [ "$phase" = armed ] || { [ "$phase" = confirmed ] && [ "$mark" = "$HARVESTER_UPGRADE_NAME" ]; }; }; then
    e3m_migrate_trial "$st"
  elif [ "$kind" = elemental3 ]; then
    e3m_tool_upgrade_os
  elif [ "$kind" = elemental1 ]; then
    e3m_migrate_os "$st"
  else
    stop_node_upgrade "$(e3_migrate_stop "cannot tell the OS of this host from its kernel command line")"
  fi
}

# e3m_stage: this image's tool, e3m-convert, the migrate configuration, its hook and the health check, to the host
e3m_stage()
{
  # every file durably (temporary name, sync, rename, sync of the directory; nothing written when unchanged): each
  # pod stages them again, and a reset soon after an in-place copy left them 0 bytes long (L46 finding 4); the
  # executables get the SELinux type systemd may run (L47 F3), which needs the host path: HOST_DIR is passed
  HOST_DIR="$HOST_DIR" "$E3M_CONVERT" stage
  HOST_DIR="$HOST_DIR" "$E3M_CONVERT" install-durable 644 "$E3_MIGRATE_CONFIG_SRC" "$HOST_DIR$E3_MIGRATE_CONFIG"
  HOST_DIR="$HOST_DIR" "$E3M_CONVERT" install-durable 755 "$E3_MIGRATE_HOOK_SRC" "$HOST_DIR$E3_MIGRATE_HOOK"
  HOST_DIR="$HOST_DIR" "$E3M_CONVERT" install-durable 755 "$E3_NODE_READY_SRC" "$HOST_DIR$E3_NODE_READY"
}

# e3_migrate <verb> [args]: elemental3ctl migrate on the host with Harvester's configuration, with the environment
# in E3_MIGRATE_ENV (the prepare hook's inputs)
E3_MIGRATE_ENV=()
e3_migrate() { local v="$1"; shift; e3_host env "${E3_MIGRATE_ENV[@]}" "$E3_TOOL" migrate "$v" --config "$E3_MIGRATE_CONFIG" "$@"; }

# e3_job_after_stop: what happens to this node's Job after stop_node_upgrade, for the operator. With a controller that
# passes HARVESTER_UPGRADE_NODE_NO_RETRY_EXIT_CODE the Job fails at once; the stock controller's Job starts new pods
# after Kubernetes' back-off until its backoff limit, and then fails.
e3_job_after_stop()
{
  if [ -n "$HARVESTER_UPGRADE_NODE_NO_RETRY_EXIT_CODE" ]; then
    printf 'the Job fails now without a retry, the node is marked Failed and the Upgrade ends Failed'
  else
    printf 'the Job starts new pods after its back-off until its backoff limit and each stops the same way while the state stays; then the Job fails, the node is marked Failed and the Upgrade ends Failed'
  fi
}

e3_migrate_stop()
{
  # The cause line for stop_node_upgrade during a migration that stopped (rolled back, or a state the job cannot go
  # on from): what happened, the node, what the Job does, what the operator does next.
  node_job_cause "" "$1" "$(printf ' | node %s | %s; see "elemental3ctl migrate status --config %s" on the node; for a new attempt run "elemental3ctl migrate clear" there once the migration is rolled back, then start a new Upgrade' \
    "$HARVESTER_UPGRADE_NODE_NAME" "$(e3_job_after_stop)" "$E3_MIGRATE_CONFIG")"
}

# e3_migrate_refused <reasons>: the cause line for stop_node_upgrade when the migration check refused the node. A
# refusal changes nothing on the node and records no migration phase, so there is nothing to clear: once the cause is
# removed, the next check passes. The reasons come first; node_job_cause keeps the line within the 1024 bytes the
# controller shows.
e3_migrate_refused()
{
  local next
  if [ -n "$HARVESTER_UPGRADE_NODE_NO_RETRY_EXIT_CODE" ]; then
    next="the Job fails now without a retry, the node is marked Failed and the Upgrade ends Failed: remove the cause on the node, then start a new Upgrade"
  else
    next="the Job checks again in a new pod after its back-off, until its backoff limit: remove the cause on the node and the next check passes and this node's upgrade goes on in this Upgrade; if the limit is reached first, the Job fails, the node is marked Failed and the Upgrade ends Failed: then remove the cause and start a new Upgrade"
  fi
  node_job_cause "the migration check refused this node: " "$1" "$(printf ' | node %s | nothing was changed on the node (it runs Elemental 1 as before) and no "migrate clear" is needed | %s; "elemental3ctl migrate status --config %s" on the node shows the refusal' \
    "$HARVESTER_UPGRADE_NODE_NAME" "$next" "$E3_MIGRATE_CONFIG")"
}

# e3m_fetch_extension: download the host extension HERE (the release's URL names the upgrade repo's Service, which the
# host's resolver cannot resolve; prepare's hook runs on the host) and hand the hook a file:// URL; the checksum is
# verified here and again in the hook.
e3m_fetch_extension()
{
  local d="$HOST_DIR$E3M_STAGING/download"
  SYSEXT_URL="$UPGRADE_REPO_URL/$REPO_E3_EXTENSION"
  mkdir -p "$d"
  curl -fsS --retry 3 -o "$d/harvester-host.raw" "$SYSEXT_URL" || { echo "e3m: downloading $SYSEXT_URL failed; retried"; exit 1; }
  echo "$REPO_E3_EXTENSION_SHA256  $d/harvester-host.raw" | sha256sum -c - || { echo "e3m: $SYSEXT_URL has the wrong checksum; retried"; exit 1; }
  SYSEXT_URL="file://$E3M_STAGING/download/harvester-host.raw"
}

# e3m_extension_prepare: before "elemental3ctl upgrade --trial" of a node that runs Elemental 3, the release's host
# extension for the new snapshot (e3m-convert ext-prepare: the running snapshot, the fallback, keeps the extension it
# runs; a boot unit in the running /etc, which the upgrade carries into the new snapshot, picks each snapshot's
# extension). Nothing is downloaded or written when the running snapshot has the release's extension already.
e3m_extension_prepare()
{
  local cur
  if [ -z "$REPO_E3_EXTENSION" ] || [ -z "$REPO_E3_EXTENSION_SHA256" ]; then
    echo "e3m: the release names no host extension; the node keeps its own"
    return 0
  fi
  cur=$(HOST_DIR="$HOST_DIR" "$E3M_CONVERT" ext-current | tail -n 1) || { echo "e3m: the node's host extension cannot be read; retried"; exit 1; }
  if [ "$cur" = "$REPO_E3_EXTENSION_SHA256" ]; then
    HOST_DIR="$HOST_DIR" "$E3M_CONVERT" ext-prepare "$REPO_E3_EXTENSION_SHA256" || { echo "e3m: ext-prepare failed; retried"; exit 1; }
    return 0
  fi
  echo "e3m: the node runs host extension ${cur:0:16}...; the release brings ${REPO_E3_EXTENSION_SHA256:0:16}..."
  e3m_fetch_extension
  HOST_DIR="$HOST_DIR" "$E3M_CONVERT" ext-prepare "$REPO_E3_EXTENSION_SHA256" "$E3M_STAGING/download/harvester-host.raw" ||
    { echo "e3m: ext-prepare failed; the running snapshot is unchanged and the default; retried"; exit 1; }
}

# e3m_migrate_step <verb> [args]: one migrate verb on the host, its output in a log on the node; a failure is retried
# (until arm, the old system is unchanged and the default boot entry)
e3m_migrate_step()
{
  local v="$1" log="$E3M_STAGING/migrate-$1.log"; shift
  echo "e3m: elemental3ctl migrate $v"
  if ! e3_migrate "$v" "$@" > "$HOST_DIR$log" 2>&1; then
    tail -30 "$HOST_DIR$log"
    echo "e3m: elemental3ctl migrate $v failed (log $log on the node; \"migrate status\" names the cause); the old system is unchanged and the default; retried"
    exit 1
  fi
  tail -5 "$HOST_DIR$log"
}

# e3m_migrate_os: on Elemental 1, the migration's sub-steps from where the node is, then the reboot into the trial
e3m_migrate_os()
{
  local st="$1" phase pending from steps s out
  phase=$(e3_status_field "$st" phase); pending=$(e3_status_field "$st" pending)
  echo "e3m: the release targets Elemental 3 ($REPO_E3_OS_IMAGE, flow ${REPO_E3_JOB_FLOW:-two-pass}); this host runs Elemental 1, \"$CURRENT_OS_VERSION\"; migration phase $phase${pending:+, $pending pending}"
  case "$phase" in
    armed)
      # armed on this boot (the tool says rolled-back once the host booted again): the reboot has not happened yet
      echo "e3m: the trial boot of the new system is armed; rebooting"
      e3m_reboot; return ;;
    rolled-back|refused)
      stop_node_upgrade "$(e3_migrate_stop "$(e3_status_field "$st" cause)")" ;;
    confirmed)
      stop_node_upgrade "$(e3_migrate_stop "the migration of this node is confirmed, but it runs Elemental 1: the old system was made the default by hand")" ;;
  esac
  from="${pending:-$phase}"
  case "$from" in
    ""|none|cleared|undone) steps="check repartition prepare install arm" ;;
    repartition) steps="repartition prepare install arm" ;;
    repartitioned|prepare) steps="prepare install arm" ;;
    prepared|install) steps="install arm" ;;
    installed|arm) steps="arm" ;;
    *) stop_node_upgrade "$(e3_migrate_stop "unknown migration phase '$from'")" ;;
  esac
  for s in $steps; do
    case "$s" in
      check)
        if ! out=$(e3_migrate check); then
          printf '%s\n' "$out"
          stop_node_upgrade "$(e3_migrate_refused "$(printf '%s\n' "$out" | sed -n 's/^FAIL //p' | paste -sd ';' -)")"
        fi
        printf '%s\n' "$out" ;;
      prepare)
        e3m_fetch_extension
        E3_MIGRATE_ENV=("SYSEXT_URL=$SYSEXT_URL" "SYSEXT_SHA256=$REPO_E3_EXTENSION_SHA256" "E3M_ENFORCING=${E3M_ENFORCING:-1}")
        e3m_migrate_step prepare
        E3_MIGRATE_ENV=() ;;
      install)
        HOST_DIR="$HOST_DIR" E3_IMAGE="$REPO_E3_OS_IMAGE" E3M_TOOLROOT="${E3M_TOOLROOT:-/usr/local/share/e3m/toolroot}" \
          "$E3M_CONVERT" stage-os
        e3m_migrate_step install --os-image "dir://$E3M_STAGING/os-tree" ;;
      arm)
        e3m_migrate_step arm --trial-timeout "${REPO_E3_TRIAL_TIMEOUT:-1500}" --trial-root-wait "$E3_TRIAL_ROOT_WAIT" \
          --trial-stable "$E3_TRIAL_STABLE" --trial-health-command "/bin/sh $E3_NODE_READY $HARVESTER_UPGRADE_NODE_NAME" ;;
      *) e3m_migrate_step "$s" ;;
    esac
  done
  echo "$HARVESTER_UPGRADE_NAME" > "$HOST_DIR$E3_MIGRATE_MARK"
  echo "e3m: the new system is installed and armed for its trial boot; the old system stays the default; rebooting"
  e3m_reboot
}

# e3m_migrate_trial: on the new system's trial boot, wait for the tool's boot assessment to confirm the migration or
# to fall back (which reboots the node into the old system and ends this pod); then Harvester's fix-ups. If the unit
# gives no verdict in time, this job checks the node itself and confirms it when it is Ready; otherwise it stops, and
# the old system stays the old boot loader's default.
e3m_migrate_trial()
{
  local st="$1" phase waited=0 max=$(( ${REPO_E3_TRIAL_TIMEOUT:-1500} + 300 ))
  [ "$(e3_status_field "$st" source)" = tool ] ||
    stop_node_upgrade "$(e3_migrate_stop "the interim script converted this node and its trial boot is not finished; finish it with the release that started it")"
  phase=$(e3_status_field "$st" phase)
  while [ "$phase" = armed ] && [ "$waited" -lt "$max" ]; do
    sleep 10; waited=$((waited + 10))
    st=$(e3_migrate status) || st=""
    phase=$(e3_status_field "$st" phase)
  done
  if [ "$phase" = armed ]; then
    echo "e3m: the boot assessment gave no verdict within $max s: $st"
    if e3_host /bin/sh "$E3_NODE_READY" "$HARVESTER_UPGRADE_NODE_NAME"; then
      echo "e3m: the node is Ready on this boot; confirming the migration from the job"
      e3_migrate confirm || { echo "e3m: elemental3ctl migrate confirm failed; retried"; exit 1; }
      st=$(e3_migrate status) || st=""; phase=$(e3_status_field "$st" phase)
    else
      stop_node_upgrade "$(e3_migrate_stop "the trial boot of the new system got no verdict within $max s and the node is not Ready; the old system stays the default of the old boot loader")"
    fi
  fi
  [ "$phase" = confirmed ] || { echo "e3m: the migration is in phase '$phase' on the new system; retried"; exit 1; }
  echo "e3m: the new system passed its trial boot and is the default; the old system stays in the old boot loader's menu"
  e3_after_confirm
  echo "$HARVESTER_UPGRADE_NAME done" > "$HOST_DIR$E3_MIGRATE_MARK"
  e3_migrate status || true
}

# ---- Upgrading a node that runs Elemental 3, with the tool's trial boot ---------------------------------------------
# elemental3ctl runs on the host (its mount, UTS, IPC and network namespaces): it reads the host's deployment, ESP and
# snapshots. The tool is the one this image carries, copied to the host first; "upgrade --trial" installs its boot
# assessment unit in the running system and in the new snapshot, and a copy of itself on /var for that unit, so the
# node's own (older) elemental3ctl plays no part.
e3_host() { nsenter -t 1 -m -u -i -n -- "$@"; }

e3_host_kind()
{
  # elemental1 | elemental3 | unknown, from the kernel command line (the host's, also in this container)
  case " $(cat /proc/cmdline) " in
    *" cos-img/filename="*) echo elemental1 ;;
    *" root=LABEL=SYSTEM "*|*" rootflags=subvol=@/.snapshots/"*) echo elemental3 ;;
    *) echo unknown ;;
  esac
}

e3_status_field() { printf '%s' "$1" | yq -p=json ".$2 // \"\""; }

e3_tool_stop()
{
  # The cause line for stop_node_upgrade: what happened, the node, and what the operator does next.
  node_job_cause "" "$1" "$(printf ' | node %s | %s; see "elemental3ctl boot status" on the node, then start a new Upgrade' \
    "$HARVESTER_UPGRADE_NODE_NAME" "$(e3_job_after_stop)")"
}

e3_after_confirm()
{
  # Harvester's own fix-ups of a converted node, run again on every new snapshot (as after the conversion)
  HOST_DIR="$HOST_DIR" "$E3M_CONVERT" carry-units || { echo "e3m: rancher-system-agent could not be enabled; retried"; exit 1; }
  HOST_DIR="$HOST_DIR" "$E3M_CONVERT" label-rke2 || echo "e3m: WARN: label-rke2 failed; RKE2 may run as unconfined_service_t after its next start"
  # a migrated node's carried drop-ins that repeat the harvester-host extension's (each line ran twice)
  HOST_DIR="$HOST_DIR" "$E3M_CONVERT" tidy-dropins || echo "e3m: WARN: tidy-dropins failed; some unit drop-ins may repeat the extension's"
  HOST_DIR="$HOST_DIR" "$E3M_CONVERT" carry-time || echo "e3m: WARN: carry-time failed; time sync not configured from the old OS's servers"
  # Harvester's record of the release a node runs: Elemental 1's OS image carries /etc/harvester-release.yaml and
  # harv-install-e3 puts the ISO's copy there; a migrated or upgraded Elemental 3 node gets the release this Upgrade
  # moved it to (lib.sh detect_repo downloaded it), in the confirmed system's /etc
  if [ -s "${release_file:-}" ]; then
    HOST_DIR="$HOST_DIR" "$E3M_CONVERT" install-durable 644 "$release_file" "$HOST_DIR/etc/harvester-release.yaml" ||
      echo "e3m: WARN: /etc/harvester-release.yaml not written; the node does not record the release it runs"
  fi
}

# e3_wait_verdict: on the trial boot, wait for the tool's boot assessment to confirm the new snapshot or to fall back
# (which reboots the node and ends this pod). If the unit gives no verdict in time, this job checks the node itself
# and confirms it when it is Ready; otherwise it stops, and the default boot entry stays the previous snapshot.
e3_wait_verdict()
{
  local st state waited=0 max=$(( ${REPO_E3_TRIAL_TIMEOUT:-1500} + 300 ))
  while [ "$waited" -lt "$max" ]; do
    st=$(e3_host "$E3_TOOL" boot status) || st=""
    state=$(e3_status_field "$st" state)
    case "$state" in
      confirmed) return 0 ;;
      rolled-back) return 1 ;;
    esac
    sleep 10; waited=$((waited + 10))
  done
  echo "e3m: the boot assessment gave no verdict within $max s: $st"
  if e3_host /bin/sh "$E3_NODE_READY" "$HARVESTER_UPGRADE_NODE_NAME"; then
    echo "e3m: the node is Ready on this boot; confirming the trial from the job"
    e3_host "$E3_TOOL" boot confirm && return 0
  fi
  stop_node_upgrade "$(e3_tool_stop "the trial boot of snapshot $(e3_status_field "$st" trialSnapshot) got no verdict within $max s and the node is not Ready; the default boot entry still starts snapshot $(e3_status_field "$st" fallbackSnapshot)")"
}

e3m_tool_upgrade_os()
{
  local flow="${REPO_E3_JOB_FLOW:-two-pass}" st state booted trial fallback mark ours=0 log="$E3M_STAGING/upgrade.log" out
  echo "e3m: the release targets \"$REPO_OS_PRETTY_NAME\" (flow $flow); this host runs Elemental 3, \"$CURRENT_OS_VERSION\""
  HOST_DIR="$HOST_DIR" "$E3M_CONVERT" stage
  st=$(e3_host "$E3_TOOL" boot status) || { echo "e3m: elemental3ctl boot status failed; retried"; exit 1; }
  echo "e3m: boot status: $st"
  state=$(e3_status_field "$st" state); booted=$(e3_status_field "$st" bootedSnapshot)
  trial=$(e3_status_field "$st" trialSnapshot); fallback=$(e3_status_field "$st" fallbackSnapshot)
  mark=$(cat "$HOST_DIR$E3_TRIAL_MARK" 2>/dev/null || true)
  [ -n "$trial" ] && [ "$mark" = "$HARVESTER_UPGRADE_NAME $trial" ] && ours=1

  case "$state" in
    armed)
      if [ "$booted" = "$fallback" ]; then
        # armed on this boot, the reboot into the trial has not happened yet
        [ "${mark%% *}" = "$HARVESTER_UPGRADE_NAME" ] ||
          stop_node_upgrade "$(e3_tool_stop "a trial boot of snapshot $trial is armed on this node, but not by this Upgrade")"
        HOST_DIR="$HOST_DIR" "$E3M_CONVERT" ext-bind "$trial" || { echo "e3m: ext-bind failed; retried"; exit 1; }
        echo "$HARVESTER_UPGRADE_NAME $trial" > "$HOST_DIR$E3_TRIAL_MARK"
        echo "e3m: snapshot $trial is armed for its trial boot; rebooting"
        if [ "$flow" = single ]; then reboot_if_job_succeed; else e3m_reboot_host_and_wait; fi
        return
      fi
      # the trial boot, before the assessment unit started
      e3_wait_verdict || true ;;
    trial)
      e3_wait_verdict || true ;;
  esac
  if [ "$state" = armed ] || [ "$state" = trial ]; then
    st=$(e3_host "$E3_TOOL" boot status) || st=""
    state=$(e3_status_field "$st" state); booted=$(e3_status_field "$st" bootedSnapshot)
  fi

  case "$state" in
    confirmed)
      if [ "$ours" = 1 ] && [ "$booted" = "$trial" ]; then
        echo "e3m: snapshot $trial passed its trial boot and is confirmed"
        HOST_DIR="$HOST_DIR" "$E3M_CONVERT" ext-confirm || echo "e3m: WARN: ext-confirm failed; the snapshot keeps its host extension through its record, older ones stay on /var"
        e3_after_confirm
        e3_host "$E3_TOOL" boot status || true
        return
      fi ;;
    rolled-back)
      if [ "$ours" = 1 ]; then
        stop_node_upgrade "$(e3_tool_stop "$(e3_host "$E3_TOOL" boot status --cause)")"
      fi ;;
    trial|armed)
      # still pending after the wait: only reached when the status could not be read
      echo "e3m: the trial of snapshot $trial is still pending; retried"; exit 1 ;;
  esac

  # no trial of this Upgrade on this node: upgrade it, unless it runs the release's OS already
  if [ "$REPO_OS_PRETTY_NAME" = "$CURRENT_OS_VERSION" ]; then
    echo "e3m: this node runs \"$CURRENT_OS_VERSION\" already"
    return
  fi
  HOST_DIR="$HOST_DIR" E3_IMAGE="$REPO_E3_OS_IMAGE" E3M_TOOLROOT="${E3M_TOOLROOT:-/usr/local/share/e3m/toolroot}" \
    "$E3M_CONVERT" stage-os
  if ! out=$(HOST_DIR="$HOST_DIR" E3M_TARGET_OS="$REPO_OS_PRETTY_NAME" "$E3M_CONVERT" upgrade-precheck); then
    printf '%s\n' "$out"
    stop_node_upgrade "$(e3_tool_stop "the upgrade precheck refused this node: $(printf '%s\n' "$out" | sed -n 's/^FAIL //p' | paste -sd ';' -)")"
  fi
  printf '%s\n' "$out"
  # RKE2's SELinux label drop-in into the running /etc, which the tool merges into the new snapshot
  HOST_DIR="$HOST_DIR" "$E3M_CONVERT" label-rke2 || echo "e3m: WARN: label-rke2 failed; the new snapshot may start RKE2 as unconfined_service_t"
  "$E3M_CONVERT" install-durable 755 "$E3_NODE_READY_SRC" "$HOST_DIR$E3_NODE_READY"
  # the release's host extension for the new snapshot, before the tool merges the running /etc into it
  e3m_extension_prepare
  echo "$HARVESTER_UPGRADE_NAME" > "$HOST_DIR$E3_TRIAL_MARK"
  echo "e3m: elemental3ctl upgrade --trial: \"$CURRENT_OS_VERSION\" -> \"$REPO_OS_PRETTY_NAME\""
  if ! e3_host "$E3_TOOL" --debug upgrade --os-image "dir://$E3M_STAGING/os-tree" --trial \
      --trial-timeout "${REPO_E3_TRIAL_TIMEOUT:-1500}" --trial-root-wait "$E3_TRIAL_ROOT_WAIT" --trial-stable "$E3_TRIAL_STABLE" \
      --trial-health-command "/bin/sh $E3_NODE_READY $HARVESTER_UPGRADE_NODE_NAME" > "$HOST_DIR$log" 2>&1; then
    tail -30 "$HOST_DIR$log"
    echo "e3m: elemental3ctl upgrade failed (log $log on the node); the running snapshot is unchanged and the default; retried"
    exit 1
  fi
  tail -5 "$HOST_DIR$log"
  st=$(e3_host "$E3_TOOL" boot status)
  echo "e3m: boot status: $st"
  trial=$(e3_status_field "$st" trialSnapshot)
  [ "$(e3_status_field "$st" state)" = armed ] || { echo "e3m: the tool did not arm a trial boot; retried"; exit 1; }
  HOST_DIR="$HOST_DIR" "$E3M_CONVERT" ext-bind "$trial" || { echo "e3m: ext-bind failed; retried"; exit 1; }
  echo "$HARVESTER_UPGRADE_NAME $trial" > "$HOST_DIR$E3_TRIAL_MARK"
  echo "e3m: snapshot $trial is armed for its trial boot; rebooting"
  if [ "$flow" = single ]; then reboot_if_job_succeed; else e3m_reboot_host_and_wait; fi
}

upgrade_os() {
  # The trap will be only effective from this point to the end of the execution
  trap clean_up_tmp_files EXIT

  CURRENT_OS_VERSION=$(source $HOST_DIR/etc/os-release && echo $PRETTY_NAME)

  # a release that targets Elemental 3 migrates or upgrades this node with the Elemental 3 tool instead of "elemental upgrade"
  if [ -n "$REPO_E3_OS_IMAGE" ]; then
    e3m_upgrade_os
    return
  fi

  if [ "$REPO_OS_PRETTY_NAME" = "$CURRENT_OS_VERSION" ]; then
    echo "Skip upgrading OS. The OS version is already \"$CURRENT_OS_VERSION\"."
    return
  fi

  # upgrade OS image and reboot
  if [ -n "$NEW_OS_SQUASHFS_IMAGE_FILE" ]; then
    tmp_rootfs_squashfs="$NEW_OS_SQUASHFS_IMAGE_FILE"
  else
    tmp_rootfs_squashfs=$(mktemp -p $UPGRADE_TMP_DIR)
    download_file "$UPGRADE_REPO_SQUASHFS_IMAGE" "$tmp_rootfs_squashfs"
  fi

  tmp_rootfs_mount=$(mktemp -d -p $HOST_DIR/tmp)
  mount $tmp_rootfs_squashfs $tmp_rootfs_mount

  tmp_elemental_config_dir=$(mktemp -d -p $HOST_DIR/tmp)
  # adjust new active.img size
  cat > $tmp_elemental_config_dir/config.yaml <<EOF
upgrade:
  system:
    size: 3072
EOF

  # we would like to clean up the incomplete state.yaml to avoid the issue of https://github.com/harvester/harvester/issues/4526
  cleanup_incomplete_state_file

  # make sure the current passive image isn't using too much disk space
  sparsify_passive_img

  # perform mount of /run/cos/state if needed when multipath is being used for boot
  check_and_mount_state

  # copy elemental from upgrade image so latest elemental binary is used for upgrades.
  cp /usr/local/bin/elemental $HOST_DIR/tmp/elemental

  elemental_upgrade_log="${UPGRADE_TMP_DIR#"$HOST_DIR"}/elemental-upgrade-$(date +%Y%m%d%H%M%S).log"
  local ret=0
  # elemental-toolkit built for SL Micro 6.1 needs a newer glibc than
  # is available on SLE Micro 5.5 hosts.  We can work around this by
  # bind mounting /lib64 from this newer container into the host
  # environment, but we only want to do this if we know there's a
  # problem (if the host is already running SL Micro 6.1, then bind
  # mounting /lib64 from a SLE 15 SP7 container will actually break
  # things).
  local glibc_too_old=$(chroot $HOST_DIR /tmp/elemental version 2>&1 | grep 'GLIBC.*not found')
  if [ -n "$glibc_too_old" ]; then
    echo "GLIBC on host is too old for new elemental build; bind mounting /lib64 to fix"
    mount -o bind /lib64 $HOST_DIR/lib64
    # /lib is also necessary for ARM
    mount -o bind /lib $HOST_DIR/lib
  fi
  chroot $HOST_DIR /tmp/elemental upgrade \
    --logfile "$elemental_upgrade_log" \
    --directory ${tmp_rootfs_mount#"$HOST_DIR"} \
    --config-dir ${tmp_elemental_config_dir#"$HOST_DIR"} \
    --debug || ret=$?
  if [ -n "$glibc_too_old" ]; then
    umount $HOST_DIR/lib64
    umount $HOST_DIR/lib
  fi
  if [ "$ret" != 0 ]; then
    echo "elemental upgrade failed with return code: $ret"
    cat "$HOST_DIR$elemental_upgrade_log"
    exit "$ret"
  fi

  # For some firmware (e.g., Dell BOSS adapter 3022), users may get
  # stuck on the grub file search for about 30 minutes, this can be
  # mitigated by adding the `grubenv` file.
  #
  # We need to patch grubenv, grubcustom

  # PATCH1: add /oem/grubenv if it does not exist
  # grubenv use load_env to load, so we use grub2-editenv
  GRUBENV_FILE="/oem/grubenv"
  chroot $HOST_DIR /bin/bash -c "if ! [ -f ${GRUBENV_FILE} ]; then grub2-editenv ${GRUBENV_FILE} create; fi"

  # PATCH2: add /oem/grubcustom if it does not exist
  # grubcustom use source to load, so we can use touch directly
  GRUBENV_FILE="/oem/grubcustom"
  chroot $HOST_DIR /bin/bash -c "if ! [ -f ${GRUBENV_FILE} ]; then touch ${GRUBENV_FILE}; fi"

  multiPathEnabled=$(yq '.os.externalstorage.enabled // false' ${HOST_DIR}/oem/harvester.config)
  if [ ${multiPathEnabled} == false ]
  then
    thirdPartyArgs=$(chroot $HOST_DIR grub2-editenv /oem/grubenv list |grep third_party_kernel_args | awk -F"third_party_kernel_args=" '{print $2}')
    # tweaked check to ensure the multipath arguments are only added in 1.6.x if they are not present
    # users may have multipath=on for externalStorageSupport and we need to respect that
    if [[ ${thirdPartyArgs} != *"multipath"* ]]
    then
      thirdPartyArgs="${thirdPartyArgs} multipath=off"
      thirdPartyArgs=$(echo ${thirdPartyArgs} | xargs)
      chroot $HOST_DIR grub2-editenv /oem/grubenv set third_party_kernel_args="${thirdPartyArgs}"
    fi
  fi

    # add cloud-init directive to disable multipathing for longhorn as default behaviour
  cat > ${HOST_DIR}/oem/99_disable_lh_multipathd.yaml << EOF
name: "disable longhorn multipathing"
stages:
   initramfs:
     - directories:
       - path: "/etc/multipath/conf.d"
         permissions: 0644
         owner: 0
         group: 0
     - files:
       - path: "/etc/multipath/conf.d/99-longhorn.conf"
         content: YmxhY2tsaXN0IHsgCiAgZGV2aWNlIHsgCiAgICB2ZW5kb3IgIklFVCIgCiAgICBwcm9kdWN0ICJWSVJUVUFMLURJU0siCiAgfQp9Cg==
         encoding: "base64"
         permissions: 0644
         owner: 0
         group: 0
       - path: /etc/systemd/system/multipathd.service
         permissions: 420
         owner: 0
         group: 0
         content: W1VuaXRdCkRlc2NyaXB0aW9uPURldmljZS1NYXBwZXIgTXVsdGlwYXRoIERldmljZSBDb250cm9sbGVyCkJlZm9yZT1sdm0yLWFjdGl2YXRpb24tZWFybHkuc2VydmljZQpCZWZvcmU9bG9jYWwtZnMtcHJlLnRhcmdldCBibGstYXZhaWxhYmlsaXR5LnNlcnZpY2Ugc2h1dGRvd24udGFyZ2V0CldhbnRzPXN5c3RlbWQtdWRldmQta2VybmVsLnNvY2tldCBtb2Rwcm9iZUBkbV9tdWx0aXBhdGguc2VydmljZQpBZnRlcj1zeXN0ZW1kLXVkZXZkLWtlcm5lbC5zb2NrZXQgbW9kcHJvYmVAZG1fbXVsdGlwYXRoLnNlcnZpY2UKQWZ0ZXI9bXVsdGlwYXRoZC5zb2NrZXQgc3lzdGVtZC1yZW1vdW50LWZzLnNlcnZpY2UKQmVmb3JlPWluaXRyZC1jbGVhbnVwLnNlcnZpY2UKRGVmYXVsdERlcGVuZGVuY2llcz1ubwpDb25mbGljdHM9c2h1dGRvd24udGFyZ2V0CkNvbmZsaWN0cz1pbml0cmQtY2xlYW51cC5zZXJ2aWNlCkNvbmRpdGlvbktlcm5lbENvbW1hbmRMaW5lPSFub21wYXRoCkNvbmRpdGlvblZpcnR1YWxpemF0aW9uPSFjb250YWluZXIKCltTZXJ2aWNlXQpUeXBlPW5vdGlmeQpOb3RpZnlBY2Nlc3M9bWFpbgpFeGVjU3RhcnQ9L3Vzci9zYmluL211bHRpcGF0aGQgLWQgLXMKRXhlY1JlbG9hZD0vdXNyL3NiaW4vbXVsdGlwYXRoZCByZWNvbmZpZ3VyZQpUYXNrc01heD1pbmZpbml0eQpMaW1pdFJUUFJJTz0xMApDUFVXZWlnaHQ9MTAwMAoKW0luc3RhbGxdCldhbnRlZEJ5PXN5c2luaXQudGFyZ2V0Cg==
         encoding: base64
         ownerstring: ""
EOF
  # SLE Micro 5.5 uses /usr/lib/ssh/sftp-server
  # SL Micro 6.1 uses /usr/libexec/ssh/sftp-server
  if [ -e ${HOST_DIR}/etc/ssh/sshd_config.d/sftp.conf ]; then
    sed -i 's%/usr/lib/ssh/sftp-server%/usr/libexec/ssh/sftp-server%' ${HOST_DIR}/etc/ssh/sshd_config.d/sftp.conf
  fi

  # Work around for
  #   https://github.com/harvester/harvester/issues/9802
  #   https://github.com/harvester/harvester/issues/9815
  set_nic_names_by_mac_address

  umount $tmp_rootfs_mount
  rm -rf $tmp_rootfs_squashfs

  reboot_if_job_succeed
}

start_repo_vm() {
  repo_vm=$(kubectl get vm -l "harvesterhci.io/upgrade=$HARVESTER_UPGRADE_NAME" -n harvester-system -o yaml | yq -e e '.items[0].metadata.name' -)
  if [ -z $repo_vm ]; then
    echo "Fail to get upgrade repo VM name."
    exit 1
  fi

  virtctl start $repo_vm -n harvester-system || true
}

switch_ingress() {
  if [ ! -f $HOST_DIR/etc/rancher/rke2/config.yaml.d/99-traefik.yaml ]
  then
    echo "ingress-controller: traefik" > $HOST_DIR/etc/rancher/rke2/config.yaml.d/99-traefik.yaml
  fi
}

command_post_drain() {
  wait_repo
  detect_repo

  # update max-pods to 200
  set_max_pods
  set_reserved_resource
  set_rke2_device_permissions
  set_oem_cleanup_kubelet
  # A post-drain signal from Rancher doesn't mean RKE2 agent/server is already patched and restarted
  # Let's wait until the RKE2 settled.
  wait_rke2_upgrade
  clean_rke2_archives

  kubectl taint node $HARVESTER_UPGRADE_NODE_NAME kubevirt.io/drain- || true

  generate_networkmanager_config

  generate_hostname_persistance

  upgrade_os
}

# command_migrate_check: the read-only check, before a release that moves nodes to Elemental 3 changes anything, that
# this node can be moved. The controller runs it on every node (job type migrate-check) once images are preloaded and
# before system services are upgraded; a refusal fails the Upgrade with this node's name and the tool's reasons.
# The verdict is the Elemental 3 tool's own "elemental3ctl migrate check" (UEFI, GPT, the default layout, the room for
# the new system, the units it refuses, the tools; Secure Boot is reported). The tool runs in the host's namespaces
# from this container's file system (/proc/<pid>/root), so nothing is copied to the host, and with --no-record it does
# not keep its verdict in its state directory (stateDir of migrate.yaml, on COS_PERSISTENT): nothing is written on the
# host. The node job's own check before the migration (e3m_migrate_os) still records it for "migrate status".
command_migrate_check()
{
  local root="/proc/$$/root" tool out rc fails line
  local args=(migrate check --no-record)
  case " $(cat /proc/cmdline) " in
    *" root=LABEL=SYSTEM "*|*" rootflags=subvol=@/.snapshots/"*)
      echo "migrate-check: node $HARVESTER_UPGRADE_NODE_NAME runs Elemental 3 already: nothing to migrate"
      return 0 ;;
  esac
  tool="$(command -v elemental3ctl || true)"
  if [ -z "$tool" ]; then
    stop_node_upgrade "node $HARVESTER_UPGRADE_NODE_NAME: the upgrade image has no elemental3ctl, so the Elemental 3 migration check cannot run; nothing was changed on any node"
  fi
  if [ -f "$E3_MIGRATE_CONFIG_SRC" ]; then
    args+=(--config "$root$E3_MIGRATE_CONFIG_SRC")
  fi
  rc=0
  out=$(nsenter -t 1 -m -u -i -n -- "$root$tool" "${args[@]}" 2>&1) || rc=$?
  printf '%s\n' "$out"
  if [ "$rc" = 0 ]; then
    echo "migrate-check: node $HARVESTER_UPGRADE_NODE_NAME can be migrated to Elemental 3"
    return 0
  fi
  fails=""
  while IFS= read -r line; do
    case "$line" in "FAIL "*) fails="${fails:+$fails; }${line#FAIL }" ;; esac
  done <<< "$out"
  if [ -z "$fails" ]; then
    # no verdict (the tool could not gather its facts): an ordinary failure, which the Job retries
    echo "migrate-check: elemental3ctl migrate check exited $rc without a verdict"
    exit 1
  fi
  stop_node_upgrade "$(node_job_cause "node $HARVESTER_UPGRADE_NODE_NAME cannot be migrated to Elemental 3: " "$fails" " | nothing was changed on any node; fix the node, then start a new Upgrade")"
}

command_single_node_upgrade() {
  echo "Upgrade single node"

  recover_rancher_system_agent

  wait_repo
  detect_repo

  remove_rke2_canal_config
  disable_rke2_charts

  # Copy OS things, we need to shutdown repo VMs.
  NEW_OS_SQUASHFS_IMAGE_FILE=$(mktemp -p $UPGRADE_TMP_DIR)
  download_file "$UPGRADE_REPO_SQUASHFS_IMAGE" "$NEW_OS_SQUASHFS_IMAGE_FILE"

  # Shut down non-live migratable VMs
  upgrade-helper vm-live-migrate-detector "$HARVESTER_UPGRADE_NODE_NAME" --shutdown --upgrade "$HARVESTER_UPGRADE_NAME"
  wait_vms_out

  echo "wait for fleet bundles before upgrading RKE2"
  # wait all fleet bundles in limited time
  wait_for_fleet_bundles

  # update max-pods to 200
  set_max_pods
  set_reserved_resource
  set_rke2_device_permissions
  set_oem_cleanup_kubelet

  # switch ingress
  switch_ingress
  # Upgarde RKE2
  upgrade_rke2

  wait_rke2_upgrade
  clean_rke2_archives

  generate_networkmanager_config

  generate_hostname_persistance
  
  # Upgrade OS
  upgrade_os
}

# the migration check changes nothing on the host
[ "$1" = migrate-check ] || mkdir -p $UPGRADE_TMP_DIR

case $1 in
  prepare)
    command_prepare
    ;;
  pre-drain)
    command_pre_drain
    ;;
  post-drain)
    command_post_drain
    ;;
  single-node-upgrade)
    command_single_node_upgrade
    ;;
  migrate-check)
    command_migrate_check
    ;;
esac
