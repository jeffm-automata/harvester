#!/bin/sh
# node-ready.sh NODE: the health check of a trial boot after an Elemental 3 OS upgrade.
#
# upgrade_node.sh passes it to "elemental3ctl upgrade --trial --trial-health-command". The tool's boot assessment
# unit runs it on the trial boot of the new snapshot until it holds for the stable time; otherwise the node reboots
# into the previous snapshot. It is one check, without a loop: exit 0 only if the Kubernetes node NODE is Ready as
# reported by the kubelet of THIS boot (not the status the previous boot left). The last output line becomes part of
# the tool's cause line when the trial fails.
node="${1:?usage: node-ready.sh NODE}"
kubectl=/var/lib/rancher/rke2/bin/kubectl
kubeconfig=/etc/rancher/rke2/rke2.yaml
[ -r "$kubeconfig" ] || kubeconfig=/var/lib/rancher/rke2/agent/kubelet.kubeconfig   # agent nodes
boot=$(cat /proc/sys/kernel/random/boot_id)
if [ ! -x "$kubectl" ]; then
  echo "node $node: $kubectl is missing"
  exit 1
fi
st=$("$kubectl" --kubeconfig "$kubeconfig" --request-timeout=10s get node "$node" \
  -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status} {.status.nodeInfo.bootID}' 2>&1) || {
  echo "node $node: cannot read its status: $(echo "$st" | tail -n 1)"
  exit 1
}
case "$st" in
  "True $boot"|"True $(echo "$boot" | tr -d -)")
    echo "node $node is Ready on this boot"
    exit 0 ;;
esac
echo "node $node is not Ready on this boot (Ready and boot id: ${st:-none})"
exit 1
