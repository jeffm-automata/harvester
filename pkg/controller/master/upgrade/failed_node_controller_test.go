package upgrade

import (
	"testing"

	"github.com/rancher/wrangler/v3/pkg/relatedresource"
	"github.com/stretchr/testify/assert"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	clusterv1 "sigs.k8s.io/cluster-api/api/v1beta1"

	harvesterv1 "github.com/harvester/harvester/pkg/apis/harvesterhci.io/v1beta1"
	"github.com/harvester/harvester/pkg/generated/clientset/versioned/fake"
	"github.com/harvester/harvester/pkg/util"
	"github.com/harvester/harvester/pkg/util/fakeclients"
)

const (
	testFailedNodeName   = "node-3"
	testOtherNodeName    = "node-1"
	testPreviousOSImage  = "Harvester previous-version"
	testFailedNodeReason = "E3M-UPGRADE-ROLLED-BACK: snapshot 2 failed its trial boot | node node-3"
	// what Rancher's planner wrote as drain options for cluster local during the Upgrade (L84, metadata of the plan
	// secret of the failed node)
	testDrainOptions = `{"deleteEmptyDirData":true,"disableEviction":false,"enabled":true,"force":true,"gracePeriod":0,"ignoreDaemonSets":true,"postDrainHooks":[{"annotation":"harvesterhci.io/post-hook"}],"preDrainHooks":[{"annotation":"harvesterhci.io/pre-hook"}],"skipWaitForDeleteTimeoutSeconds":0,"timeout":0}`
)

// newFailedUpgrade returns the latest Upgrade as the controller leaves it after the job of testFailedNodeName stopped
// on its previous OS and the cleanup ran: Failed, cleanup Succeeded, the other node Succeeded.
func newFailedUpgrade(t *testing.T) *harvesterv1.Upgrade {
	_, info := testRepoInfo(t, true)
	upgrade := newTestUpgradeBuilder().
		WithLabel(upgradeStateLabel, StateUpgradingNodes).
		NodeUpgradeStatus(testOtherNodeName, StateSucceeded, "", "").
		Build()
	upgrade.Status.RepoInfo = info
	harvesterv1.SystemServicesUpgraded.True(upgrade)
	setNodeUpgradeStatus(upgrade, testFailedNodeName, StateFailed, nodeReasonStoppedOnPreviousOS, testFailedNodeReason)
	upgrade.Labels[upgradeCleanupLabel] = StateSucceeded
	return upgrade
}

func newFailedNode(name string, ready bool) *corev1.Node {
	node := newNodeBuilder(name).Managed().Build()
	node.Annotations = map[string]string{clusterv1.MachineAnnotation: "machine-" + name}
	status := corev1.ConditionFalse
	if ready {
		status = corev1.ConditionTrue
	}
	node.Status.Conditions = []corev1.NodeCondition{{Type: corev1.NodeReady, Status: status}}
	node.Status.NodeInfo.OSImage = testPreviousOSImage
	node.Spec.Unschedulable = true // cordoned by Rancher's drain
	return node
}

// newWaitingPlanSecret returns the machine plan secret of the node as Rancher leaves it while it waits for
// Harvester's post-drain hook.
func newWaitingPlanSecret(nodeName string) *corev1.Secret {
	return &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{
			Name:      "machine-" + nodeName + "-machine-plan",
			Namespace: rancherPlanSecretNamespace,
			Labels:    map[string]string{rancherPlanSecretMachineLabel: "machine-" + nodeName},
			Annotations: map[string]string{
				rke2DrainOptionsAnnotation:         testDrainOptions,
				"rke.cattle.io/drain-done":         testDrainOptions,
				rke2PreDrainAnnotation:             testDrainOptions,
				preDrainAnnotation:                 testDrainOptions,
				rke2PostDrainAnnotation:            testDrainOptions,
				rke2UnCordonAnnotation:             testDrainOptions,
				"rke.cattle.io/plan-probes-passed": "2026-12-31T12:08:11Z",
			},
		},
		Type: rancherPlanSecretType,
	}
}

func TestFailedNodeReleasable(t *testing.T) {
	var testCases = []struct {
		name    string
		change  func(upgrade *harvesterv1.Upgrade, node *corev1.Node) []*corev1.Node
		allowed bool
		why     string
	}{
		{
			name:    "last node stopped on its previous OS, Ready: released",
			allowed: true,
		},
		{
			name: "the Upgrade has not ended",
			change: func(upgrade *harvesterv1.Upgrade, _ *corev1.Node) []*corev1.Node {
				harvesterv1.UpgradeCompleted.Unknown(upgrade)
				upgrade.Labels[upgradeStateLabel] = StateUpgradingNodes
				return nil
			},
			why: "the Upgrade has not ended Failed",
		},
		{
			name: "the cleanup has not completed",
			change: func(upgrade *harvesterv1.Upgrade, _ *corev1.Node) []*corev1.Node {
				upgrade.Labels[upgradeCleanupLabel] = StatePending
				return nil
			},
			why: "the Upgrade's cleanup has not completed",
		},
		{
			name: "single-node Upgrade",
			change: func(upgrade *harvesterv1.Upgrade, _ *corev1.Node) []*corev1.Node {
				upgrade.Status.SingleNode = testFailedNodeName
				return nil
			},
			why: "single-node Upgrade (no drain hooks)",
		},
		{
			name: "an ordinary job failure: the node's state is unknown",
			change: func(upgrade *harvesterv1.Upgrade, _ *corev1.Node) []*corev1.Node {
				upgrade.Status.NodeStatuses[testFailedNodeName] = harvesterv1.NodeUpgradeStatus{
					State: StateFailed, Reason: "BackoffLimitExceeded", Message: "Job has reached the specified backoff limit"}
				return nil
			},
			why: "the node's upgrade did not stop on its previous OS",
		},
		{
			name: "node not Ready: stays cordoned",
			change: func(_ *harvesterv1.Upgrade, node *corev1.Node) []*corev1.Node {
				node.Status.Conditions[0].Status = corev1.ConditionUnknown
				return nil
			},
			why: "the node is not Ready",
		},
		{
			name: "node without a Ready condition",
			change: func(_ *harvesterv1.Upgrade, node *corev1.Node) []*corev1.Node {
				node.Status.Conditions = nil
				return nil
			},
			why: "the node is not Ready",
		},
		{
			name: "node on the Upgrade's new OS",
			change: func(_ *harvesterv1.Upgrade, node *corev1.Node) []*corev1.Node {
				node.Status.NodeInfo.OSImage = "Harvester " + testVersion
				return nil
			},
			why: "the node runs the Upgrade's new OS",
		},
		{
			name: "release OS unknown",
			change: func(upgrade *harvesterv1.Upgrade, _ *corev1.Node) []*corev1.Node {
				upgrade.Status.RepoInfo = ""
				return nil
			},
			why: "the Upgrade's release OS is unknown",
		},
		{
			name: "node in maintenance mode",
			change: func(_ *harvesterv1.Upgrade, node *corev1.Node) []*corev1.Node {
				node.Annotations[util.MaintainStatusAnnotationKey] = util.MaintainStatusComplete
				return nil
			},
			why: "the node is in maintenance mode",
		},
		{
			name: "pre-drain taint still on the node",
			change: func(_ *harvesterv1.Upgrade, node *corev1.Node) []*corev1.Node {
				node.Spec.Taints = []corev1.Taint{{Key: kubevirtDrainTaintKey, Value: "draining", Effect: corev1.TaintEffectNoSchedule}}
				return nil
			},
			why: "the node still has the pre-drain taint " + kubevirtDrainTaintKey,
		},
		{
			name: "another node still waits for its upgrade (L84 T: n2 not started)",
			change: func(upgrade *harvesterv1.Upgrade, _ *corev1.Node) []*corev1.Node {
				upgrade.Status.NodeStatuses["node-2"] = harvesterv1.NodeUpgradeStatus{State: nodeStateImagesPreloaded}
				return nil
			},
			why: "node node-2 has not completed its upgrade (Images preloaded)",
		},
		{
			name: "a node that is not part of the Upgrade",
			change: func(_ *harvesterv1.Upgrade, node *corev1.Node) []*corev1.Node {
				return []*corev1.Node{node, newFailedNode(testOtherNodeName, true), newFailedNode("node-4", true)}
			},
			why: "node node-4 is not part of the Upgrade",
		},
	}
	for _, tc := range testCases {
		upgrade := newFailedUpgrade(t)
		node := newFailedNode(testFailedNodeName, true)
		nodes := []*corev1.Node{node, newFailedNode(testOtherNodeName, true)}
		if tc.change != nil {
			if n := tc.change(upgrade, node); n != nil {
				nodes = n
			}
		}
		allowed, why := failedNodeReleasable(upgrade, node, nodes)
		assert.Equal(t, tc.allowed, allowed, tc.name)
		assert.Equal(t, tc.why, why, tc.name)
	}
}

func TestPlanWaitsForPostHook(t *testing.T) {
	var testCases = []struct {
		name    string
		change  func(annotations map[string]string)
		allowed bool
		why     string
	}{
		{
			name:    "Rancher undrains and waits for Harvester's hook",
			allowed: true,
		},
		{
			name: "no drain in progress (Rancher cleaned up)",
			change: func(a map[string]string) {
				for k := range a {
					delete(a, k)
				}
			},
			why: "no drain in progress",
		},
		{
			name:   "Rancher has not reached the undrain",
			change: func(a map[string]string) { delete(a, rke2UnCordonAnnotation); delete(a, rke2PostDrainAnnotation) },
			why:    "Rancher is not undraining the machine",
		},
		{
			name:   "post-drain of another drain",
			change: func(a map[string]string) { a[rke2PostDrainAnnotation] = "{}" },
			why:    "Rancher is not undraining the machine",
		},
		{
			name:   "already released",
			change: func(a map[string]string) { a[postDrainAnnotation] = testDrainOptions },
			why:    "the post-drain hook is already released",
		},
		{
			name: "drain options without Harvester's hook",
			change: func(a map[string]string) {
				for _, k := range []string{rke2DrainOptionsAnnotation, rke2PostDrainAnnotation, rke2UnCordonAnnotation} {
					a[k] = `{"enabled":true}`
				}
			},
			why: "the drain options do not wait for " + postDrainAnnotation,
		},
		{
			name: "drain options unreadable",
			change: func(a map[string]string) {
				for _, k := range []string{rke2DrainOptionsAnnotation, rke2PostDrainAnnotation, rke2UnCordonAnnotation} {
					a[k] = "{"
				}
			},
			why: "drain options unreadable: unexpected end of JSON input",
		},
	}
	for _, tc := range testCases {
		secret := newWaitingPlanSecret(testFailedNodeName)
		if tc.change != nil {
			tc.change(secret.Annotations)
		}
		allowed, why := planWaitsForPostHook(secret)
		assert.Equal(t, tc.allowed, allowed, tc.name)
		assert.Equal(t, tc.why, why, tc.name)
	}
}

func TestFailedNodeHandler_OnChanged(t *testing.T) {
	var testCases = []struct {
		name         string
		ready        bool
		otherState   string
		noUpgrade    bool
		notLatest    bool
		released     bool
		expectsError bool
	}{
		{name: "released: Rancher may uncordon the node", ready: true, otherState: StateSucceeded, released: true},
		{name: "node not Ready: hook kept, node stays cordoned", ready: false, otherState: StateSucceeded},
		{name: "another node not upgraded: hook kept (no RKE2 restart without drain there)", ready: true, otherState: nodeStateImagesPreloaded},
		{name: "no Upgrade: nothing", ready: true, otherState: StateSucceeded, noUpgrade: true},
		{name: "a newer Upgrade exists: nothing", ready: true, otherState: StateSucceeded, notLatest: true},
	}
	for _, tc := range testCases {
		upgrade := newFailedUpgrade(t)
		setNodeUpgradeStatus(upgrade, testOtherNodeName, tc.otherState, "", "")
		// setNodeUpgradeStatus marks the Upgrade from its node states; the Upgrade ended Failed with its cleanup done
		harvesterv1.UpgradeCompleted.False(upgrade)
		upgrade.Labels[upgradeStateLabel] = StateFailed
		upgrade.Labels[upgradeCleanupLabel] = StateSucceeded
		if tc.notLatest {
			delete(upgrade.Labels, harvesterLatestUpgradeLabel)
		}
		before := upgrade.DeepCopy()
		node := newFailedNode(testFailedNodeName, tc.ready)
		objects := []runtime.Object{node, newFailedNode(testOtherNodeName, true), newWaitingPlanSecret(testFailedNodeName)}
		if !tc.noUpgrade {
			objects = append(objects, upgrade)
		}
		clientset := fake.NewSimpleClientset(objects...)
		handler := &failedNodeHandler{
			namespace:    harvesterSystemNamespace,
			nodeCache:    fakeclients.NodeCache(clientset.CoreV1().Nodes),
			upgradeCache: fakeclients.UpgradeCache(clientset.HarvesterhciV1beta1().Upgrades),
			secretClient: fakeclients.SecretClient(clientset.CoreV1().Secrets),
		}

		_, err := handler.OnChanged(node.Name, node)
		assert.Nil(t, err, tc.name)

		secret, err := handler.secretClient.Get(rancherPlanSecretNamespace, "machine-"+testFailedNodeName+"-machine-plan", metav1.GetOptions{})
		assert.Nil(t, err, tc.name)
		if tc.released {
			assert.Equal(t, testDrainOptions, secret.Annotations[postDrainAnnotation], tc.name)
		} else {
			assert.NotContains(t, secret.Annotations, postDrainAnnotation, tc.name)
		}
		// Rancher's own annotations are not touched; Rancher removes them after its uncordon
		for _, k := range []string{rke2DrainOptionsAnnotation, rke2PostDrainAnnotation, rke2UnCordonAnnotation, preDrainAnnotation} {
			assert.Equal(t, testDrainOptions, secret.Annotations[k], tc.name)
		}
		// the node is not changed: Harvester does not uncordon it, Rancher does after the release
		actualNode, err := handler.nodeCache.Get(testFailedNodeName)
		assert.Nil(t, err, tc.name)
		assert.True(t, actualNode.Spec.Unschedulable, tc.name)
		// the Upgrade is not written: it stays Failed with the node's cause
		if !tc.noUpgrade {
			actual, err := handler.upgradeCache.Get(harvesterSystemNamespace, testUpgradeName)
			assert.Nil(t, err, tc.name)
			assert.Equal(t, before, actual, tc.name)
			assert.Equal(t, testFailedNodeReason, actual.Status.NodeStatuses[testFailedNodeName].Message, tc.name)
		}
	}
}

func TestFailedNodeHandler_OnChanged_idempotent(t *testing.T) {
	upgrade := newFailedUpgrade(t)
	harvesterv1.UpgradeCompleted.False(upgrade)
	upgrade.Labels[upgradeStateLabel] = StateFailed
	upgrade.Labels[upgradeCleanupLabel] = StateSucceeded
	node := newFailedNode(testFailedNodeName, true)
	clientset := fake.NewSimpleClientset(node, newFailedNode(testOtherNodeName, true), newWaitingPlanSecret(testFailedNodeName), upgrade)
	handler := &failedNodeHandler{
		namespace:    harvesterSystemNamespace,
		nodeCache:    fakeclients.NodeCache(clientset.CoreV1().Nodes),
		upgradeCache: fakeclients.UpgradeCache(clientset.HarvesterhciV1beta1().Upgrades),
		secretClient: fakeclients.SecretClient(clientset.CoreV1().Secrets),
	}
	for i := 0; i < 2; i++ {
		_, err := handler.OnChanged(node.Name, node)
		assert.Nil(t, err)
	}
	secret, err := handler.secretClient.Get(rancherPlanSecretNamespace, "machine-"+testFailedNodeName+"-machine-plan", metav1.GetOptions{})
	assert.Nil(t, err)
	assert.Equal(t, testDrainOptions, secret.Annotations[postDrainAnnotation])

	// after Rancher's uncordon the drain annotations are gone: nothing more to do
	secret.Annotations = map[string]string{}
	_, err = handler.secretClient.Update(secret)
	assert.Nil(t, err)
	_, err = handler.OnChanged(node.Name, node)
	assert.Nil(t, err)
	secret, err = handler.secretClient.Get(rancherPlanSecretNamespace, secret.Name, metav1.GetOptions{})
	assert.Nil(t, err)
	assert.Empty(t, secret.Annotations)
}

func TestFailedNodesOfUpgrade(t *testing.T) {
	upgrade := newFailedUpgrade(t)
	harvesterv1.UpgradeCompleted.False(upgrade)
	upgrade.Labels[upgradeStateLabel] = StateFailed
	upgrade.Status.NodeStatuses["node-2"] = harvesterv1.NodeUpgradeStatus{State: StateFailed, Reason: "BackoffLimitExceeded"}

	keys, err := failedNodesOfUpgrade("", "", upgrade)
	assert.Nil(t, err)
	assert.Equal(t, []relatedresource.Key{{Name: testFailedNodeName}}, keys)

	running := upgrade.DeepCopy()
	running.Labels[upgradeStateLabel] = StateUpgradingNodes
	keys, err = failedNodesOfUpgrade("", "", running)
	assert.Nil(t, err)
	assert.Empty(t, keys)

	older := upgrade.DeepCopy()
	delete(older.Labels, harvesterLatestUpgradeLabel)
	keys, err = failedNodesOfUpgrade("", "", older)
	assert.Nil(t, err)
	assert.Empty(t, keys)

	keys, err = failedNodesOfUpgrade("", "", newNodeBuilder("x").Build())
	assert.Nil(t, err)
	assert.Empty(t, keys)
}
