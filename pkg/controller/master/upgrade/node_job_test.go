package upgrade

import (
	"strconv"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/stretchr/testify/assert"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	clusterv1 "sigs.k8s.io/cluster-api/api/v1beta1"

	harvesterv1 "github.com/harvester/harvester/pkg/apis/harvesterhci.io/v1beta1"
	"github.com/harvester/harvester/pkg/controller/master/upgrade/repoinfo"
	"github.com/harvester/harvester/pkg/generated/clientset/versioned/fake"
	"github.com/harvester/harvester/pkg/util/fakeclients"
)

func TestApplyNodeJob_PodFailurePolicy(t *testing.T) {
	repoInfo := &repoinfo.RepoInfo{Release: repoinfo.HarvesterRelease{Harvester: testVersion}}
	for _, jobType := range []string{upgradeJobTypePreDrain, upgradeJobTypePostDrain, upgradeJobTypeSingleNodeUpgrade} {
		job := applyNodeJob(newTestUpgradeBuilder().Build(), repoInfo, testNodeName, jobType)

		// podFailurePolicy is only valid with restartPolicy Never
		assert.Equal(t, corev1.RestartPolicyNever, job.Spec.Template.Spec.RestartPolicy, jobType)
		// ordinary failures keep the default back-off
		assert.Nil(t, job.Spec.BackoffLimit, jobType)

		// rule 0 fails the Job; rules 1 and 2 (the host went down, a disruption) are TestApplyNodeJob_HostLost's
		if assert.NotNil(t, job.Spec.PodFailurePolicy, jobType) && assert.Len(t, job.Spec.PodFailurePolicy.Rules, 3, jobType) {
			rule := job.Spec.PodFailurePolicy.Rules[0]
			assert.Equal(t, batchv1.PodFailurePolicyActionFailJob, rule.Action, jobType)
			if assert.NotNil(t, rule.OnExitCodes, jobType) {
				assert.Equal(t, batchv1.PodFailurePolicyOnExitCodesOpIn, rule.OnExitCodes.Operator, jobType)
				assert.Equal(t, []int32{nodeJobNoRetryExitCode}, rule.OnExitCodes.Values, jobType)
				if assert.NotNil(t, rule.OnExitCodes.ContainerName, jobType) {
					assert.Equal(t, nodeJobContainerName, *rule.OnExitCodes.ContainerName, jobType)
				}
			}
		}

		// the container that the rule names exists and receives the same code
		containers := job.Spec.Template.Spec.Containers
		if assert.Len(t, containers, 1, jobType) {
			assert.Equal(t, nodeJobContainerName, containers[0].Name, jobType)
			assert.Contains(t, containers[0].Env,
				corev1.EnvVar{Name: nodeJobNoRetryExitCodeEnv, Value: strconv.Itoa(nodeJobNoRetryExitCode)}, jobType)
		}
	}
}

func TestApplyNodeJob_HostLost(t *testing.T) {
	repoInfo := &repoinfo.RepoInfo{Release: repoinfo.HarvesterRelease{Harvester: testVersion}}
	for _, jobType := range []string{upgradeJobTypePreDrain, upgradeJobTypePostDrain, upgradeJobTypeSingleNodeUpgrade, upgradeJobTypeMigrateCheck} {
		job := applyNodeJob(newTestUpgradeBuilder().Build(), repoInfo, testNodeName, jobType)
		if !assert.NotNil(t, job.Spec.PodFailurePolicy, jobType) || !assert.Len(t, job.Spec.PodFailurePolicy.Rules, 3, jobType) {
			continue
		}
		rules := job.Spec.PodFailurePolicy.Rules

		// the no-retry code is matched first: a pod that stopped on purpose fails the Job even if it was disrupted
		assert.Equal(t, batchv1.PodFailurePolicyActionFailJob, rules[0].Action, jobType)

		// a pod whose host went down (containerd's unknown exit) is not counted
		assert.Equal(t, batchv1.PodFailurePolicyActionIgnore, rules[1].Action, jobType)
		if assert.NotNil(t, rules[1].OnExitCodes, jobType) {
			assert.Equal(t, batchv1.PodFailurePolicyOnExitCodesOpIn, rules[1].OnExitCodes.Operator, jobType)
			assert.Equal(t, []int32{255}, rules[1].OnExitCodes.Values, jobType)
			if assert.NotNil(t, rules[1].OnExitCodes.ContainerName, jobType) {
				assert.Equal(t, nodeJobContainerName, *rules[1].OnExitCodes.ContainerName, jobType)
			}
		}
		assert.Empty(t, rules[1].OnPodConditions, jobType)

		// a pod Kubernetes ended for a disruption is not counted
		assert.Equal(t, batchv1.PodFailurePolicyActionIgnore, rules[2].Action, jobType)
		assert.Nil(t, rules[2].OnExitCodes, jobType)
		assert.Equal(t, []batchv1.PodFailurePolicyOnPodConditionsPattern{{Type: corev1.DisruptionTarget, Status: corev1.ConditionTrue}},
			rules[2].OnPodConditions, jobType)

		// the bound on host boots reaches the script that enforces it
		assert.Contains(t, job.Spec.Template.Spec.Containers[0].Env,
			corev1.EnvVar{Name: nodeJobMaxHostBootsEnv, Value: strconv.Itoa(nodeJobMaxHostBoots)}, jobType)
	}
	// the ignored code is not one the script uses
	assert.NotEqual(t, nodeJobNoRetryExitCode, nodeJobHostLostExitCode)
	assert.Greater(t, nodeJobMaxHostBoots, 3, "a two-pass migration with a fallback sees 3 boots of its host")
}

func TestNodeJobNoRetryExitCode(t *testing.T) {
	// The code must not collide with an ordinary failure, the shell's own codes or signal exits.
	assert.NotEqual(t, 0, nodeJobNoRetryExitCode)
	assert.NotEqual(t, 1, nodeJobNoRetryExitCode)
	assert.NotEqual(t, 2, nodeJobNoRetryExitCode)
	assert.Less(t, nodeJobNoRetryExitCode, 126)
}

const (
	testMachineName    = "test-machine"
	testPostDrainJob   = "test-upgrade-post-drain-test-node"
	testPlanSecretName = "test-machine-plan"
)

func newTestPostDrainJob(reason, message string) *batchv1.Job {
	return newJobBuilder(testPostDrainJob).
		WithLabel(harvesterUpgradeLabel, testUpgradeName).
		WithLabel(harvesterUpgradeComponentLabel, nodeComponent).
		WithLabel(harvesterNodeLabel, testNodeName).
		WithLabel(upgradeJobTypeLabel, upgradeJobTypePostDrain).
		Failed(reason, message).Build()
}

func newTestNodeJobPod(name string, finished time.Time, exitCode int32, message string) *corev1.Pod {
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{
			Name:              name,
			Namespace:         upgradeNamespace,
			CreationTimestamp: metav1.NewTime(finished.Add(-time.Minute)),
			Labels:            map[string]string{batchv1.JobNameLabel: testPostDrainJob},
		},
		Status: corev1.PodStatus{
			Phase: corev1.PodFailed,
			ContainerStatuses: []corev1.ContainerStatus{{
				Name: nodeJobContainerName,
				State: corev1.ContainerState{Terminated: &corev1.ContainerStateTerminated{
					ExitCode:   exitCode,
					Message:    message,
					FinishedAt: metav1.NewTime(finished),
				}},
			}},
		},
	}
}

func TestJobHandler_syncNodeJobFailed(t *testing.T) {
	const (
		jobReason  = "BackoffLimitExceeded"
		jobMessage = "Job has reached the specified backoff limit"
	)
	t0 := time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)
	long := strings.Repeat("x", maxNodeJobMessageLength) + "ü" + strings.Repeat("y", 100)

	var testCases = []struct {
		name            string
		pods            []*corev1.Pod
		currentReason   string
		currentMessage  string
		expectedReason  string
		expectedMessage string
	}{
		{
			name:            "no pod left: the Job condition's text, as before",
			expectedReason:  jobReason,
			expectedMessage: jobMessage,
		},
		{
			name:            "ordinary failure without termination message: unchanged",
			pods:            []*corev1.Pod{newTestNodeJobPod("p1", t0, 1, "")},
			expectedReason:  jobReason,
			expectedMessage: jobMessage,
		},
		{
			name:            "ordinary failure with termination message: message copied, reason kept",
			pods:            []*corev1.Pod{newTestNodeJobPod("p1", t0, 1, "  cannot reach the upgrade repository\n")},
			expectedReason:  jobReason,
			expectedMessage: "cannot reach the upgrade repository",
		},
		{
			name: "the newest failed pod gives the message",
			pods: []*corev1.Pod{
				newTestNodeJobPod("p2", t0.Add(2*time.Minute), 1, "second"),
				newTestNodeJobPod("p1", t0, 1, "first"),
				newTestNodeJobPod("p3", t0.Add(time.Minute), 1, "third"),
			},
			expectedReason:  jobReason,
			expectedMessage: "second",
		},
		{
			name:            "long message truncated",
			pods:            []*corev1.Pod{newTestNodeJobPod("p1", t0, 1, long)},
			expectedReason:  jobReason,
			expectedMessage: strings.Repeat("x", maxNodeJobMessageLength-4) + " ...",
		},
		{
			name:            "node fell back to its previous OS: explicit reason, cause copied",
			pods:            []*corev1.Pod{newTestNodeJobPod("p1", t0, nodeJobNoRetryExitCode, "E3M-UPGRADE-ROLLED-BACK: snapshot 4 failed its trial boot | node test-node")},
			expectedReason:  nodeReasonStoppedOnPreviousOS,
			expectedMessage: "E3M-UPGRADE-ROLLED-BACK: snapshot 4 failed its trial boot | node test-node",
		},
		{
			name:            "node fell back to its previous OS without a termination message: fixed text",
			pods:            []*corev1.Pod{newTestNodeJobPod("p1", t0, nodeJobNoRetryExitCode, "")},
			expectedReason:  nodeReasonStoppedOnPreviousOS,
			expectedMessage: nodeMessageStoppedOnPreviousOS,
		},
		{
			name: "only the newest failed pod decides the reason",
			pods: []*corev1.Pod{
				newTestNodeJobPod("p1", t0, nodeJobNoRetryExitCode, "stopped"),
				newTestNodeJobPod("p2", t0.Add(time.Minute), 1, "later ordinary failure"),
			},
			expectedReason:  jobReason,
			expectedMessage: "later ordinary failure",
		},
		{
			name:            "pod gone after the fallback was shown: reason and cause kept",
			currentReason:   nodeReasonStoppedOnPreviousOS,
			currentMessage:  "E3M-UPGRADE-ROLLED-BACK: snapshot 4 failed its trial boot",
			expectedReason:  nodeReasonStoppedOnPreviousOS,
			expectedMessage: "E3M-UPGRADE-ROLLED-BACK: snapshot 4 failed its trial boot",
		},
		{
			name:            "pod gone after the cause was shown: cause kept",
			currentMessage:  "cannot reach the upgrade repository",
			expectedReason:  jobReason,
			expectedMessage: "cannot reach the upgrade repository",
		},
	}

	for _, tc := range testCases {
		node := newNodeBuilder(testNodeName).Build()
		node.Annotations = map[string]string{clusterv1.MachineAnnotation: testMachineName}
		upgrade := newTestUpgradeBuilder().
			WithLabel(upgradeStateLabel, StateUpgradingNodes).
			NodeUpgradeStatus(testNodeName, nodeStatePostDraining, "", "").Build()
		if tc.currentMessage != "" {
			// an earlier reconcile already showed the cause
			reason := tc.currentReason
			if reason == "" {
				reason = jobReason
			}
			setNodeUpgradeStatus(upgrade, testNodeName, StateFailed, reason, tc.currentMessage)
		}
		secret := &corev1.Secret{
			ObjectMeta: metav1.ObjectMeta{
				Name:      testPlanSecretName,
				Namespace: rancherPlanSecretNamespace,
				Labels:    map[string]string{rancherPlanSecretMachineLabel: testMachineName},
			},
			Type: rancherPlanSecretType,
		}
		objects := []runtime.Object{node, upgrade, secret}
		for _, pod := range tc.pods {
			objects = append(objects, pod)
		}
		clientset := fake.NewSimpleClientset(objects...)
		handler := &jobHandler{
			namespace:     harvesterSystemNamespace,
			upgradeClient: fakeclients.UpgradeClient(clientset.HarvesterhciV1beta1().Upgrades),
			upgradeCache:  fakeclients.UpgradeCache(clientset.HarvesterhciV1beta1().Upgrades),
			secretClient:  fakeclients.SecretClient(clientset.CoreV1().Secrets),
			nodeClient:    fakeclients.NodeClient(clientset.CoreV1().Nodes),
			nodeCache:     fakeclients.NodeCache(clientset.CoreV1().Nodes),
			podCache:      fakeclients.PodCache(clientset.CoreV1().Pods),
		}

		job := newTestPostDrainJob(jobReason, jobMessage)
		_, err := handler.OnChanged(job.Name, job)
		assert.Nil(t, err, tc.name)

		actual, err := handler.upgradeCache.Get(harvesterSystemNamespace, testUpgradeName)
		if !assert.Nil(t, err, tc.name) {
			continue
		}
		status := actual.Status.NodeStatuses[testNodeName]
		assert.Equal(t, StateFailed, status.State, tc.name)
		assert.Equal(t, tc.expectedReason, status.Reason, tc.name)
		assert.Equal(t, tc.expectedMessage, status.Message, tc.name)
		// the Upgrade's NodesUpgraded condition carries the same reason and message
		assert.True(t, harvesterv1.NodesUpgraded.IsFalse(actual), tc.name)
		assert.Equal(t, tc.expectedReason, harvesterv1.NodesUpgraded.GetReason(actual), tc.name)
		assert.Equal(t, tc.expectedMessage, harvesterv1.NodesUpgraded.GetMessage(actual), tc.name)
		assert.Equal(t, StateFailed, actual.Labels[upgradeStateLabel], tc.name)
	}
}

func TestBoundNodeJobMessage(t *testing.T) {
	assert.Equal(t, "", boundNodeJobMessage(" \n"))
	assert.Equal(t, "short", boundNodeJobMessage("short\n"))
	exact := strings.Repeat("a", maxNodeJobMessageLength)
	assert.Equal(t, exact, boundNodeJobMessage(exact))
	// a multi-byte character across the cut is dropped whole
	cut := strings.Repeat("a", maxNodeJobMessageLength-5) + "€" + strings.Repeat("b", 10)
	bounded := boundNodeJobMessage(cut)
	assert.True(t, utf8.ValidString(bounded))
	assert.LessOrEqual(t, len(bounded), maxNodeJobMessageLength)
	assert.Equal(t, strings.Repeat("a", maxNodeJobMessageLength-5)+" ...", bounded)
}

// TestJobHandler_syncNodeJobOfEarlierUpgrade: a completed single-node-upgrade job of an earlier Upgrade, synced again
// after a later Upgrade moved the node to a newer OS (L84: the leader moved when the next Upgrade drained a node),
// changes neither that ended Upgrade nor the node. Before, it set the node's state back to "Waiting Reboot" in the
// ended Upgrade and put the earlier release's OS as pendingOSImage on the node.
func TestJobHandler_syncNodeJobOfEarlierUpgrade(t *testing.T) {
	_, info := testRepoInfo(t, false) // the earlier release's OS: "Harvester test-version"
	for _, latest := range []bool{false, true} {
		node := newNodeBuilder(testNodeName).Build()
		node.Annotations = map[string]string{clusterv1.MachineAnnotation: testMachineName}
		node.Status.NodeInfo.OSImage = "Harvester newer-version"
		upgrade := newTestUpgradeBuilder().WithLabel(upgradeStateLabel, StateSucceeded).
			NodeUpgradeStatus(testNodeName, StateSucceeded, "", "").Build()
		upgrade.Status.RepoInfo = info
		upgrade.Status.SingleNode = testNodeName
		if !latest {
			delete(upgrade.Labels, harvesterLatestUpgradeLabel)
		}
		before := upgrade.DeepCopy()
		secret := &corev1.Secret{
			ObjectMeta: metav1.ObjectMeta{
				Name:      testPlanSecretName,
				Namespace: rancherPlanSecretNamespace,
				Labels:    map[string]string{rancherPlanSecretMachineLabel: testMachineName},
			},
			Type: rancherPlanSecretType,
		}
		clientset := fake.NewSimpleClientset(node, upgrade, secret)
		handler := &jobHandler{
			namespace:     harvesterSystemNamespace,
			upgradeClient: fakeclients.UpgradeClient(clientset.HarvesterhciV1beta1().Upgrades),
			upgradeCache:  fakeclients.UpgradeCache(clientset.HarvesterhciV1beta1().Upgrades),
			secretClient:  fakeclients.SecretClient(clientset.CoreV1().Secrets),
			nodeClient:    fakeclients.NodeClient(clientset.CoreV1().Nodes),
			nodeCache:     fakeclients.NodeCache(clientset.CoreV1().Nodes),
		}
		job := newJobBuilder("test-upgrade-single-node-upgrade-test-node").
			WithLabel(harvesterUpgradeLabel, testUpgradeName).
			WithLabel(harvesterUpgradeComponentLabel, nodeComponent).
			WithLabel(harvesterNodeLabel, testNodeName).
			WithLabel(upgradeJobTypeLabel, upgradeJobTypeSingleNodeUpgrade).
			Completed().Build()
		_, err := handler.OnChanged(job.Name, job)
		assert.Nil(t, err)

		actualNode, err := handler.nodeCache.Get(testNodeName)
		assert.Nil(t, err)
		actual, err := handler.upgradeCache.Get(harvesterSystemNamespace, testUpgradeName)
		assert.Nil(t, err)
		if latest {
			// the latest Upgrade's job still acts as before
			assert.Equal(t, "Harvester "+testVersion, actualNode.Annotations[harvesterNodePendingOSImage])
			assert.Equal(t, nodeStateWaitingReboot, actual.Status.NodeStatuses[testNodeName].State)
			continue
		}
		assert.NotContains(t, actualNode.Annotations, harvesterNodePendingOSImage, "earlier Upgrade's job")
		assert.Equal(t, before, actual, "earlier Upgrade's job")
	}
}
