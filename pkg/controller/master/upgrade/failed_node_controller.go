package upgrade

import (
	"encoding/json"
	"fmt"

	rkev1 "github.com/rancher/rancher/pkg/apis/rke.cattle.io/v1"
	ctlcorev1 "github.com/rancher/wrangler/v3/pkg/generated/controllers/core/v1"
	"github.com/rancher/wrangler/v3/pkg/relatedresource"
	"github.com/sirupsen/logrus"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/runtime"
	clusterv1 "sigs.k8s.io/cluster-api/api/v1beta1"

	harvesterv1 "github.com/harvester/harvester/pkg/apis/harvesterhci.io/v1beta1"
	ctlharvesterv1 "github.com/harvester/harvester/pkg/generated/controllers/harvesterhci.io/v1beta1"
	"github.com/harvester/harvester/pkg/util"
)

const (
	// rke2DrainOptionsAnnotation and rke2UnCordonAnnotation are set by Rancher's planner on a machine plan secret:
	// the first when it drains the machine, the second when it undrains it. Rancher's machine-drain controller then
	// waits for every post-drain hook annotation to hold the drain options before it uncordons the node and removes
	// all drain annotations.
	rke2DrainOptionsAnnotation = "rke.cattle.io/drain-options"
	rke2UnCordonAnnotation     = "rke.cattle.io/uncordon"

	// kubevirtDrainTaintKey is the taint the pre-drain job puts on a node and the post-drain job removes before the OS
	// upgrade.
	kubevirtDrainTaintKey = "kubevirt.io/drain"
)

// failedNodeHandler releases Harvester's post-drain hook of a node whose upgrade ended Failed after the node came
// back on the OS it ran before (node status reason nodeReasonStoppedOnPreviousOS), so that Rancher's planner, which
// otherwise waits for the hook forever ("waiting for uncordon to finish"), uncordons the node and the cluster local
// becomes Ready again: a new Upgrade can then be created.
//
// The hook is the one Harvester added to the drain options of cluster local (upgradeKubernetes) and would have set
// itself if the node's upgrade had succeeded (job controller and node controller). Setting it is Rancher's own success
// path: Rancher's machine-drain controller uncordons the node and removes the drain annotations. Harvester does not
// uncordon the node itself (Rancher cordoned it, and only Rancher's undrain clears its planner state).
//
// The hook is released only when all of these hold; otherwise nothing is changed and the documented manual steps
// apply:
//   - the node's Upgrade is the latest one, ended Failed, and its cleanup completed (the cluster's drain options and
//     hooks are reset: nothing of the Upgrade runs any more);
//   - it is not a single-node Upgrade (that one has no drain hooks);
//   - the node's status is Failed with reason nodeReasonStoppedOnPreviousOS: its job stopped on purpose and the node
//     runs the OS it ran before the Upgrade; any other failure leaves the node in an unknown state;
//   - the node is Ready, not on the Upgrade's new OS, not in maintenance mode, and without the pre-drain job's taint;
//   - every other node of the Upgrade Succeeded, and no node is missing from the Upgrade: with another node still
//     waiting for its upgrade, the release would let Rancher's planner go on to that node and apply its new plan
//     without Harvester's drain hooks (the cleanup removed them), i.e. restart RKE2 there without a drain;
//   - Rancher waits on exactly this hook: the plan secret has post-drain and uncordon set to its drain options, those
//     options list the hook, and the hook does not hold them yet.
//
// The Upgrade is not written: it stays Failed with the node's reason and message.
type failedNodeHandler struct {
	namespace    string
	nodeCache    ctlcorev1.NodeCache
	upgradeCache ctlharvesterv1.UpgradeCache
	secretClient ctlcorev1.SecretClient
}

func (h *failedNodeHandler) OnChanged(_ string, node *corev1.Node) (*corev1.Node, error) {
	if node == nil || node.DeletionTimestamp != nil || node.Annotations[clusterv1.MachineAnnotation] == "" {
		return node, nil
	}

	upgradeControllerLock.Lock()
	defer upgradeControllerLock.Unlock()

	upgrade, err := latestUpgrade(h.namespace, h.upgradeCache)
	if err != nil || upgrade == nil {
		return node, err
	}
	if status, ok := upgrade.Status.NodeStatuses[node.Name]; !ok || status.State != StateFailed ||
		status.Reason != nodeReasonStoppedOnPreviousOS {
		return node, nil
	}

	nodes, err := h.nodeCache.List(labels.Everything())
	if err != nil {
		return node, err
	}
	if ok, why := failedNodeReleasable(upgrade, node, nodes); !ok {
		logrus.WithFields(logrus.Fields{"upgrade": upgrade.Name, "node": node.Name}).
			Debugf("Not releasing the post-drain hook of the failed node: %s", why)
		return node, nil
	}

	machineName := node.Annotations[clusterv1.MachineAnnotation]
	secrets, err := h.secretClient.List(rancherPlanSecretNamespace, metav1.ListOptions{
		LabelSelector: fmt.Sprintf("%s=%s", rancherPlanSecretMachineLabel, machineName),
		FieldSelector: fmt.Sprintf("type=%s", rancherPlanSecretType),
	})
	if err != nil {
		return node, err
	}
	if len(secrets.Items) != 1 {
		return node, fmt.Errorf("found %d plan secret for machine %s", len(secrets.Items), machineName)
	}
	secret := &secrets.Items[0]
	if ok, why := planWaitsForPostHook(secret); !ok {
		logrus.WithFields(logrus.Fields{"upgrade": upgrade.Name, "node": node.Name, "secret": secret.Name}).
			Debugf("Not releasing the post-drain hook of the failed node: %s", why)
		return node, nil
	}

	toUpdate := secret.DeepCopy()
	toUpdate.Annotations[postDrainAnnotation] = secret.Annotations[rke2PostDrainAnnotation]
	if _, err := h.secretClient.Update(toUpdate); err != nil {
		return node, err
	}
	logrus.WithFields(logrus.Fields{"upgrade": upgrade.Name, "node": node.Name, "secret": secret.Namespace + "/" + secret.Name}).
		Infof("The upgrade of node %s failed and the node is Ready on the OS it ran before; released its post-drain hook "+
			"so that Rancher uncordons it (the Upgrade stays Failed: %s)", node.Name, upgrade.Status.NodeStatuses[node.Name].Message)
	return node, nil
}

// latestUpgrade returns the Upgrade labeled latest, or nil if there is none or more than one.
func latestUpgrade(namespace string, upgradeCache ctlharvesterv1.UpgradeCache) (*harvesterv1.Upgrade, error) {
	upgrades, err := upgradeCache.List(namespace, labels.SelectorFromSet(labels.Set{harvesterLatestUpgradeLabel: "true"}))
	if err != nil {
		return nil, err
	}
	if len(upgrades) != 1 {
		return nil, nil
	}
	return upgrades[0], nil
}

// failedNodeReleasable tells whether the post-drain hook of the failed node may be released, and if not, why.
// nodes are all nodes of the cluster.
func failedNodeReleasable(upgrade *harvesterv1.Upgrade, node *corev1.Node, nodes []*corev1.Node) (bool, string) {
	if upgrade.Labels[upgradeStateLabel] != StateFailed || !harvesterv1.UpgradeCompleted.IsFalse(upgrade) {
		return false, "the Upgrade has not ended Failed"
	}
	if upgrade.Labels[upgradeCleanupLabel] != StateSucceeded {
		return false, "the Upgrade's cleanup has not completed"
	}
	if upgrade.Status.SingleNode != "" {
		return false, "single-node Upgrade (no drain hooks)"
	}
	status, ok := upgrade.Status.NodeStatuses[node.Name]
	if !ok || status.State != StateFailed || status.Reason != nodeReasonStoppedOnPreviousOS {
		return false, "the node's upgrade did not stop on its previous OS"
	}
	if !nodeIsReady(node) {
		return false, "the node is not Ready"
	}
	repoInfo, err := getCachedRepoInfo(upgrade)
	if err != nil || repoInfo.Release.OS == "" {
		return false, "the Upgrade's release OS is unknown"
	}
	if node.Status.NodeInfo.OSImage == repoInfo.Release.OS {
		return false, "the node runs the Upgrade's new OS"
	}
	if node.Annotations[util.MaintainStatusAnnotationKey] != "" {
		return false, "the node is in maintenance mode"
	}
	for _, taint := range node.Spec.Taints {
		if taint.Key == kubevirtDrainTaintKey {
			return false, "the node still has the pre-drain taint " + kubevirtDrainTaintKey
		}
	}
	for name, other := range upgrade.Status.NodeStatuses {
		if name != node.Name && other.State != StateSucceeded {
			return false, fmt.Sprintf("node %s has not completed its upgrade (%s)", name, other.State)
		}
	}
	for _, n := range nodes {
		if _, ok := upgrade.Status.NodeStatuses[n.Name]; !ok {
			return false, fmt.Sprintf("node %s is not part of the Upgrade", n.Name)
		}
	}
	return true, ""
}

// planWaitsForPostHook tells whether Rancher waits for Harvester's post-drain hook on the machine plan secret, and
// if not, why.
func planWaitsForPostHook(secret *corev1.Secret) (bool, string) {
	drainOptions := secret.Annotations[rke2DrainOptionsAnnotation]
	if drainOptions == "" {
		return false, "no drain in progress"
	}
	if secret.Annotations[rke2PostDrainAnnotation] != drainOptions || secret.Annotations[rke2UnCordonAnnotation] != drainOptions {
		return false, "Rancher is not undraining the machine"
	}
	if secret.Annotations[postDrainAnnotation] == drainOptions {
		return false, "the post-drain hook is already released"
	}
	var options rkev1.DrainOptions
	if err := json.Unmarshal([]byte(drainOptions), &options); err != nil {
		return false, "drain options unreadable: " + err.Error()
	}
	for _, hook := range options.PostDrainHooks {
		if hook.Annotation == postDrainAnnotation {
			return true, ""
		}
	}
	return false, "the drain options do not wait for " + postDrainAnnotation
}

func nodeIsReady(node *corev1.Node) bool {
	for _, condition := range node.Status.Conditions {
		if condition.Type == corev1.NodeReady {
			return condition.Status == corev1.ConditionTrue
		}
	}
	return false
}

// failedNodesOfUpgrade enqueues the nodes whose upgrade stopped on their previous OS when the latest Upgrade
// changes, so that the release does not wait for the node's next status update once the cleanup completed.
func failedNodesOfUpgrade(_ string, _ string, obj runtime.Object) ([]relatedresource.Key, error) {
	upgrade, ok := obj.(*harvesterv1.Upgrade)
	if !ok || upgrade.DeletionTimestamp != nil || upgrade.Labels[harvesterLatestUpgradeLabel] != "true" ||
		upgrade.Labels[upgradeStateLabel] != StateFailed {
		return nil, nil
	}
	var keys []relatedresource.Key
	for name, status := range upgrade.Status.NodeStatuses {
		if status.State == StateFailed && status.Reason == nodeReasonStoppedOnPreviousOS {
			keys = append(keys, relatedresource.Key{Name: name})
		}
	}
	return keys, nil
}
