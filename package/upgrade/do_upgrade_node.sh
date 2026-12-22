#!/bin/bash -e

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"

# A node job that must not be retried ends with the exit code the controller passes in
# HARVESTER_UPGRADE_NODE_NO_RETRY_EXIT_CODE; the Job's podFailurePolicy then fails the Job at once instead of after
# its back-off. upgrade_node.sh asks for it with stop_node_upgrade, which also creates this marker file, so that a
# command that happens to return the same code under "set -e" is still handled as an ordinary failure.
export UPGRADE_NODE_NO_RETRY_FILE="/tmp/upgrade-node-no-retry"

# A node job pod whose host goes down (the job's own reboot of a two-pass OS upgrade, or any other) ends with exit
# code 255, which the controller's podFailurePolicy does not count against the Job's backoff limit (with
# HARVESTER_UPGRADE_NODE_MAX_BOOTS set). So that a host that goes down again and again still fails the job, the boots
# this job has seen are recorded on the host, one boot id per line; with more than HARVESTER_UPGRADE_NODE_MAX_BOOTS
# the job stops before its step runs again. This script itself exits only with 0, 1 or the no-retry code, never 255.
check_host_boots()
{
  local file boot boots cause
  [ -n "${HARVESTER_UPGRADE_NODE_MAX_BOOTS:-}" ] || return 0
  case "$1" in pre-drain|post-drain|single-node-upgrade) ;; *) return 0 ;; esac
  file="${HOST_DIR:-/host}/usr/local/upgrade_tmp/node-job-boots-${HARVESTER_UPGRADE_NAME}-$1"
  boot=$(cat /proc/sys/kernel/random/boot_id)
  mkdir -p "$(dirname "$file")"
  grep -qxF "$boot" "$file" 2>/dev/null || echo "$boot" >> "$file"
  boots=$(wc -l < "$file")
  echo "[$(date)] \"$1\" job of upgrade $HARVESTER_UPGRADE_NAME: boot $boots of its host (at most $HARVESTER_UPGRADE_NODE_MAX_BOOTS)"
  if [ "$boots" -gt "$HARVESTER_UPGRADE_NODE_MAX_BOOTS" ]; then
    cause="node $HARVESTER_UPGRADE_NODE_NAME: its host started $boots times during the $1 job of upgrade $HARVESTER_UPGRADE_NAME (at most $HARVESTER_UPGRADE_NODE_MAX_BOOTS); the job is not run again; see the job's pod logs and the host's journal"
    echo "[Error] $cause"
    printf '%s\n' "$cause" > /dev/termination-log || true
    # an ordinary failure: the Job counts it, and fails at its backoff limit with this message
    exit 1
  fi
}

check_host_boots "$1"

retries=0

until $SCRIPT_DIR/upgrade_node.sh $@; do
  rc=$?
  if [ -n "$HARVESTER_UPGRADE_NODE_NO_RETRY_EXIT_CODE" ] && [ "$rc" = "$HARVESTER_UPGRADE_NODE_NO_RETRY_EXIT_CODE" ] &&
     [ -e "$UPGRADE_NODE_NO_RETRY_FILE" ]; then
    echo "[Error] \"upgrade_node.sh $*\" stopped the upgrade of this node; it must not be retried (exit $rc)"
    exit "$rc"
  fi

  # Do not fail pre-drain/post-drain jobs
  case $1 in
  "pre-drain"|"post-drain")
    ;;
  *)
    echo "[Error] Running \"upgrade_node.sh $*\""
    exit 1
    ;;
  esac

  # A fallback to exit if seeing some files
  # This could be useful to modify a running job container and resume an upgrade.
  if [ -e "/tmp/skip-retry-with-fail" ]; then
    echo "Exit 1 manually."
    exit 1
  fi

  if [ -e "/tmp/skip-retry-with-succeed" ]; then
    echo "Exit 0 manually."
    exit 0
  fi

  echo "[$(date)] Running \"upgrade_node.sh $*\" errors, will retry after 10 minutes ($retries retries)..."
  sleep 10m
  retries=$((retries+1))
done
