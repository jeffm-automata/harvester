package upgrade

import (
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"

	harvesterv1 "github.com/harvester/harvester/pkg/apis/harvesterhci.io/v1beta1"
	"github.com/harvester/harvester/pkg/controller/master/upgrade/repoinfo"
	"github.com/harvester/harvester/pkg/generated/clientset/versioned/fake"
	"github.com/harvester/harvester/pkg/util"
	"github.com/harvester/harvester/pkg/util/fakeclients"
)

const testE3OSImage = "registry.example.com/harvester/os:elemental3"

func testRepoInfo(t *testing.T, e3 bool) (*repoinfo.RepoInfo, string) {
	info := &repoinfo.RepoInfo{Release: repoinfo.HarvesterRelease{Harvester: testVersion, OS: "Harvester " + testVersion}}
	if e3 {
		info.Release.Elemental3 = &repoinfo.Elemental3Release{OSImage: testE3OSImage}
	}
	s, err := info.Marshall()
	assert.Nil(t, err)
	return info, s
}

func TestRepoInfo_TargetsElemental3(t *testing.T) {
	var testCases = []struct {
		name     string
		release  string
		expected bool
	}{
		{name: "ordinary release", release: "harvester: v1.9.0\nos: Harvester v1.9.0\n", expected: false},
		{name: "elemental3 block without OS image", release: "harvester: v1.10.0\nelemental3:\n  jobFlow: single\n", expected: false},
		{
			name: "elemental3 block with OS image (other keys are the scripts')",
			release: "harvester: v1.10.0\nos: SUSE Linux Micro 6.2\nelemental3:\n  osImage: " + testE3OSImage +
				"\n  extension: harvester-host.raw\n  extensionSHA256: abc\n  trialTimeout: 1500\n  jobFlow: two-pass\n",
			expected: true,
		},
	}
	for _, tc := range testCases {
		// as the controller reads the release file from the repo, and as it caches it in the Upgrade's status
		info := &repoinfo.RepoInfo{}
		assert.Nil(t, info.Load("release:\n  "+indent(tc.release)), tc.name)
		assert.Equal(t, tc.expected, info.Release.TargetsElemental3(), tc.name)
		s, err := info.Marshall()
		assert.Nil(t, err, tc.name)
		again := &repoinfo.RepoInfo{}
		assert.Nil(t, again.Load(s), tc.name)
		assert.Equal(t, info, again, tc.name)
	}
}

func indent(s string) string {
	out := ""
	for i, c := range s {
		out += string(c)
		if c == '\n' && i < len(s)-1 {
			out += "  "
		}
	}
	return out
}

func TestMigrateCheckJob(t *testing.T) {
	info, _ := testRepoInfo(t, true)
	upgrade := newTestUpgradeBuilder().Build()
	job := migrateCheckJob(upgrade, info, testNodeName)

	assert.Equal(t, migrateCheckJobName(upgrade, testNodeName), job.Name)
	assert.Equal(t, upgradeNamespace, job.Namespace)
	assert.Equal(t, upgradeJobTypeMigrateCheck, job.Labels[upgradeJobTypeLabel])
	assert.Equal(t, nodeComponent, job.Labels[harvesterUpgradeComponentLabel])
	assert.Equal(t, testNodeName, job.Labels[harvesterNodeLabel])
	assert.Equal(t, testUpgradeName, job.Labels[harvesterUpgradeLabel])

	// bounded: a pod that never starts, or a check that fails without a verdict, fails the Upgrade in time
	if assert.NotNil(t, job.Spec.ActiveDeadlineSeconds) {
		assert.EqualValues(t, migrateCheckJobDeadlineSeconds, *job.Spec.ActiveDeadlineSeconds)
	}
	if assert.NotNil(t, job.Spec.BackoffLimit) {
		assert.EqualValues(t, migrateCheckJobBackoffLimit, *job.Spec.BackoffLimit)
	}
	// a refusal fails the Job at once
	if assert.NotNil(t, job.Spec.PodFailurePolicy) && assert.Len(t, job.Spec.PodFailurePolicy.Rules, 3) {
		rule := job.Spec.PodFailurePolicy.Rules[0]
		assert.Equal(t, batchv1.PodFailurePolicyActionFailJob, rule.Action)
		assert.Equal(t, []int32{nodeJobNoRetryExitCode}, rule.OnExitCodes.Values)
	}
	spec := job.Spec.Template.Spec
	assert.Equal(t, corev1.RestartPolicyNever, spec.RestartPolicy)
	assert.True(t, spec.HostPID, "the tool runs in the host's namespaces (nsenter -t 1)")
	if assert.Len(t, spec.Containers, 1) {
		c := spec.Containers[0]
		assert.Equal(t, nodeJobContainerName, c.Name)
		assert.Equal(t, []string{"do_upgrade_node.sh"}, c.Command)
		assert.Equal(t, []string{upgradeJobTypeMigrateCheck}, c.Args)
		assert.Equal(t, upgrade.GetUpgradeImage(util.HarvesterUpgradeImageRepository, testVersion), c.Image)
		assert.Contains(t, c.Env, corev1.EnvVar{Name: "HARVESTER_UPGRADE_NODE_NAME", Value: testNodeName})
		if assert.NotNil(t, c.SecurityContext) {
			assert.True(t, *c.SecurityContext.Privileged)
			assert.Nil(t, c.SecurityContext.Capabilities, "a check does not reboot: no CAP_SYS_BOOT")
		}
	}
	// pinned to its node
	terms := spec.Affinity.NodeAffinity.RequiredDuringSchedulingIgnoredDuringExecution.NodeSelectorTerms
	assert.Equal(t, []string{testNodeName}, terms[0].MatchExpressions[0].Values)

	// the node upgrade jobs are unchanged
	pre := applyNodeJob(upgrade, info, testNodeName, upgradeJobTypePreDrain)
	assert.Nil(t, pre.Spec.ActiveDeadlineSeconds)
	assert.Nil(t, pre.Spec.BackoffLimit)
	assert.NotNil(t, pre.Spec.Template.Spec.Containers[0].SecurityContext.Capabilities)
}

// preparedUpgrade is an Upgrade whose nodes are prepared (images preloaded) and whose system services are not
// upgraded yet: the point where the migration check runs.
func preparedUpgrade(repoInfo string, nodes ...string) *harvesterv1.Upgrade {
	b := newTestUpgradeBuilder().InitStatus().
		WithLabel(upgradeStateLabel, StatePreparingNodes).
		WithLabel(harvesterLatestUpgradeLabel, "true").
		LogReadyCondition(corev1.ConditionFalse, "Disabled", "Upgrade observability is administratively disabled").
		ImageReadyCondition(corev1.ConditionTrue, "", "").
		RepoProvisionedCondition(corev1.ConditionTrue, "", "").
		NodesPreparedCondition(corev1.ConditionTrue, "", "")
	for _, n := range nodes {
		b = b.NodeUpgradeStatus(n, nodeStateImagesPreloaded, "", "")
	}
	u := b.Build()
	u.Status.RepoInfo = repoInfo
	return u
}

func migrateCheckJobFor(upgrade *harvesterv1.Upgrade, node string) *jobBuilder {
	return newJobBuilder(migrateCheckJobName(upgrade, node)).
		WithLabel(harvesterUpgradeLabel, upgrade.Name).
		WithLabel(harvesterUpgradeComponentLabel, nodeComponent).
		WithLabel(harvesterNodeLabel, node).
		WithLabel(upgradeJobTypeLabel, upgradeJobTypeMigrateCheck)
}

func TestUpgradeHandler_migrateChecks(t *testing.T) {
	const (
		node1     = "node-1"
		node2     = "node-2"
		unmanaged = "node-unmanaged"
	)
	_, e3Info := testRepoInfo(t, true)
	_, plainInfo := testRepoInfo(t, false)
	applyManifests := applyManifestsJob(preparedUpgrade(e3Info), &repoinfo.RepoInfo{Release: repoinfo.HarvesterRelease{Harvester: testVersion}}).Name

	var testCases = []struct {
		name string
		info string
		// jobs that exist already: node -> "running" | "complete" | "failed"
		jobs map[string]string
		// expected
		checkJobs      []string
		applyManifests bool
		state          string
	}{
		{
			name:      "Elemental 3 target: a check job per managed node, nothing else yet",
			info:      e3Info,
			checkJobs: []string{node1, node2},
			state:     StatePreparingNodes,
		},
		{
			name:      "Elemental 3 target: a check still running holds the Upgrade",
			info:      e3Info,
			jobs:      map[string]string{node1: "complete", node2: "running"},
			checkJobs: []string{node1, node2},
			state:     StatePreparingNodes,
		},
		{
			name:      "Elemental 3 target: a failed check holds the Upgrade (the job controller fails it)",
			info:      e3Info,
			jobs:      map[string]string{node1: "complete", node2: "failed"},
			checkJobs: []string{node1, node2},
			state:     StatePreparingNodes,
		},
		{
			name:           "Elemental 3 target: every check passed, system services are upgraded",
			info:           e3Info,
			jobs:           map[string]string{node1: "complete", node2: "complete"},
			checkJobs:      []string{node1, node2},
			applyManifests: true,
			state:          StateUpgradingSystemServices,
		},
		{
			name:           "ordinary release: no check, system services are upgraded as before",
			info:           plainInfo,
			applyManifests: true,
			state:          StateUpgradingSystemServices,
		},
	}

	for _, tc := range testCases {
		upgrade := preparedUpgrade(tc.info, node1, node2, unmanaged)
		objects := []runtime.Object{
			upgrade,
			newNodeBuilder(node1).Managed().ControlPlane().Build(),
			newNodeBuilder(node2).Managed().Build(),
			newNodeBuilder(unmanaged).Build(),
		}
		for node, state := range tc.jobs {
			b := migrateCheckJobFor(upgrade, node)
			switch state {
			case "running":
				b = b.Running()
			case "complete":
				b = b.Completed()
			case "failed":
				b = b.Failed("PodFailurePolicy", "Container apply for pod x failed with exit code 42")
			}
			objects = append(objects, b.Build())
		}
		clientset := fake.NewSimpleClientset(objects...)
		handler := &upgradeHandler{
			namespace:     harvesterSystemNamespace,
			upgradeClient: fakeclients.UpgradeClient(clientset.HarvesterhciV1beta1().Upgrades),
			upgradeCache:  fakeclients.UpgradeCache(clientset.HarvesterhciV1beta1().Upgrades),
			nodeCache:     fakeclients.NodeCache(clientset.CoreV1().Nodes),
			jobClient:     fakeclients.JobClient(clientset.BatchV1().Jobs),
			jobCache:      fakeclients.JobCache(clientset.BatchV1().Jobs),
		}

		actual, err := handler.OnChanged(upgrade.Name, upgrade)
		if !assert.Nil(t, err, tc.name) {
			continue
		}
		assert.Equal(t, tc.state, actual.Labels[upgradeStateLabel], tc.name)

		jobs, err := clientset.BatchV1().Jobs(upgradeNamespace).List(t.Context(), metav1.ListOptions{})
		assert.Nil(t, err, tc.name)
		var checks []string
		manifests := false
		for _, j := range jobs.Items {
			switch {
			case j.Labels[upgradeJobTypeLabel] == upgradeJobTypeMigrateCheck:
				checks = append(checks, j.Labels[harvesterNodeLabel])
			case j.Name == applyManifests:
				manifests = true
			}
		}
		assert.ElementsMatch(t, tc.checkJobs, checks, tc.name)
		assert.Equal(t, tc.applyManifests, manifests, tc.name)
		assert.NotContains(t, checks, unmanaged, tc.name)
	}
}

func newMigrateCheckPod(jobName string, exitCode int32, message string) *corev1.Pod {
	t0 := time.Date(2026, 12, 22, 10, 0, 0, 0, time.UTC)
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{
			Name:              jobName + "-p1",
			Namespace:         upgradeNamespace,
			CreationTimestamp: metav1.NewTime(t0.Add(-time.Minute)),
			Labels:            map[string]string{batchv1.JobNameLabel: jobName},
		},
		Status: corev1.PodStatus{
			Phase: corev1.PodFailed,
			ContainerStatuses: []corev1.ContainerStatus{{
				Name: nodeJobContainerName,
				State: corev1.ContainerState{Terminated: &corev1.ContainerStateTerminated{
					ExitCode: exitCode, Message: message, FinishedAt: metav1.NewTime(t0),
				}},
			}},
		},
	}
}

func TestJobHandler_syncMigrateCheckJob(t *testing.T) {
	const refusal = "node test-node cannot be migrated to Elemental 3: uefi: not booted in UEFI mode; recovery-size: " +
		"COS_RECOVERY has 4096 MiB; EFI (1024 MiB) and SYSTEM (at least 7168 MiB) need 8192 MiB | nothing was changed on " +
		"any node; fix the node, then start a new Upgrade"
	_, e3Info := testRepoInfo(t, true)

	var testCases = []struct {
		name            string
		job             func(u *harvesterv1.Upgrade) *batchv1.Job
		pod             func(job string) *corev1.Pod
		servicesStarted bool
		expectedState   string
		expectedReason  string
		expectedMessage string
		upgradeFailed   bool
	}{
		{
			name: "refused: the node and the tool's reasons, the Upgrade fails",
			job: func(u *harvesterv1.Upgrade) *batchv1.Job {
				return migrateCheckJobFor(u, testNodeName).Failed("PodFailurePolicy", "Container apply for pod x failed with exit code 42").Build()
			},
			pod:             func(job string) *corev1.Pod { return newMigrateCheckPod(job, nodeJobNoRetryExitCode, refusal) },
			expectedState:   StateFailed,
			expectedReason:  nodeReasonMigrationRefused,
			expectedMessage: refusal,
			upgradeFailed:   true,
		},
		{
			name: "refused without a termination message: a fixed text that names the node",
			job: func(u *harvesterv1.Upgrade) *batchv1.Job {
				return migrateCheckJobFor(u, testNodeName).Failed("PodFailurePolicy", "exit code 42").Build()
			},
			pod:             func(job string) *corev1.Pod { return newMigrateCheckPod(job, nodeJobNoRetryExitCode, "") },
			expectedState:   StateFailed,
			expectedReason:  nodeReasonMigrationRefused,
			expectedMessage: "node test-node cannot be migrated to Elemental 3; see the pod log of job test-upgrade-migrate-check-test-node",
			upgradeFailed:   true,
		},
		{
			name: "no verdict (the pod never started): the check failed, named, the Upgrade fails",
			job: func(u *harvesterv1.Upgrade) *batchv1.Job {
				return migrateCheckJobFor(u, testNodeName).Failed("DeadlineExceeded", "Job was active longer than specified deadline").Build()
			},
			expectedState:   StateFailed,
			expectedReason:  nodeReasonMigrationCheckFailed,
			expectedMessage: "the Elemental 3 migration check of node test-node did not give a verdict (DeadlineExceeded): Job was active longer than specified deadline",
			upgradeFailed:   true,
		},
		{
			name: "passed: the node keeps its state, the reason says so, no message (the Upgrade page shows every node message as an error)",
			job: func(u *harvesterv1.Upgrade) *batchv1.Job {
				return migrateCheckJobFor(u, testNodeName).Completed().Build()
			},
			expectedState:  nodeStateImagesPreloaded,
			expectedReason: nodeReasonMigrationCheckPassed,
		},
		{
			name: "running: nothing recorded",
			job: func(u *harvesterv1.Upgrade) *batchv1.Job {
				return migrateCheckJobFor(u, testNodeName).Running().Build()
			},
			expectedState: nodeStateImagesPreloaded,
		},
		{
			name: "system services already upgrading: the check is over, nothing recorded",
			job: func(u *harvesterv1.Upgrade) *batchv1.Job {
				return migrateCheckJobFor(u, testNodeName).Failed("PodFailurePolicy", "exit code 42").Build()
			},
			pod:             func(job string) *corev1.Pod { return newMigrateCheckPod(job, nodeJobNoRetryExitCode, refusal) },
			servicesStarted: true,
			expectedState:   nodeStateImagesPreloaded,
		},
	}

	for _, tc := range testCases {
		upgrade := preparedUpgrade(e3Info, testNodeName)
		if tc.servicesStarted {
			setHelmChartUpgradeStatus(upgrade, corev1.ConditionUnknown, "", "")
			upgrade.Labels[upgradeStateLabel] = StateUpgradingSystemServices
		}
		job := tc.job(upgrade)
		objects := []runtime.Object{upgrade, job, newNodeBuilder(testNodeName).Managed().Build()}
		if tc.pod != nil {
			objects = append(objects, tc.pod(job.Name))
		}
		clientset := fake.NewSimpleClientset(objects...)
		handler := &jobHandler{
			namespace:     harvesterSystemNamespace,
			upgradeClient: fakeclients.UpgradeClient(clientset.HarvesterhciV1beta1().Upgrades),
			upgradeCache:  fakeclients.UpgradeCache(clientset.HarvesterhciV1beta1().Upgrades),
			nodeCache:     fakeclients.NodeCache(clientset.CoreV1().Nodes),
			podCache:      fakeclients.PodCache(clientset.CoreV1().Pods),
			// no secret client: a migration check job touches no machine plan secret
		}

		_, err := handler.OnChanged(job.Name, job)
		assert.Nil(t, err, tc.name)
		actual, err := handler.upgradeCache.Get(harvesterSystemNamespace, testUpgradeName)
		if !assert.Nil(t, err, tc.name) {
			continue
		}
		status := actual.Status.NodeStatuses[testNodeName]
		assert.Equal(t, tc.expectedState, status.State, tc.name)
		assert.Equal(t, tc.expectedReason, status.Reason, tc.name)
		assert.Equal(t, tc.expectedMessage, status.Message, tc.name)
		if tc.upgradeFailed {
			assert.Equal(t, StateFailed, actual.Labels[upgradeStateLabel], tc.name)
			assert.True(t, harvesterv1.UpgradeCompleted.IsFalse(actual), tc.name)
			assert.Equal(t, tc.expectedReason, harvesterv1.UpgradeCompleted.GetReason(actual), tc.name)
			assert.Equal(t, tc.expectedMessage, harvesterv1.UpgradeCompleted.GetMessage(actual), tc.name)
			assert.True(t, harvesterv1.NodesUpgraded.IsFalse(actual), tc.name)
			assert.Equal(t, tc.expectedMessage, harvesterv1.NodesUpgraded.GetMessage(actual), tc.name)
			// nothing went on to the system services
			assert.Equal(t, "", harvesterv1.SystemServicesUpgraded.GetStatus(actual), tc.name)
		} else {
			assert.NotEqual(t, StateFailed, actual.Labels[upgradeStateLabel], tc.name)
		}
	}
}

func TestJobHandler_syncMigrateCheckJob_everyRefusedNodeNamed(t *testing.T) {
	_, e3Info := testRepoInfo(t, true)
	upgrade := preparedUpgrade(e3Info, "node-1", "node-2")
	jobs := []*batchv1.Job{
		migrateCheckJobFor(upgrade, "node-1").Failed("PodFailurePolicy", "exit code 42").Build(),
		migrateCheckJobFor(upgrade, "node-2").Failed("PodFailurePolicy", "exit code 42").Build(),
	}
	objects := make([]runtime.Object, 0, 1+2*len(jobs))
	objects = append(objects, upgrade)
	for _, j := range jobs {
		objects = append(objects, j, newMigrateCheckPod(j.Name, nodeJobNoRetryExitCode, "node "+j.Labels[harvesterNodeLabel]+" cannot be migrated to Elemental 3: gpt: /dev/sda is not GPT"))
	}
	clientset := fake.NewSimpleClientset(objects...)
	handler := &jobHandler{
		namespace:     harvesterSystemNamespace,
		upgradeClient: fakeclients.UpgradeClient(clientset.HarvesterhciV1beta1().Upgrades),
		upgradeCache:  fakeclients.UpgradeCache(clientset.HarvesterhciV1beta1().Upgrades),
		podCache:      fakeclients.PodCache(clientset.CoreV1().Pods),
	}
	for _, j := range jobs {
		_, err := handler.OnChanged(j.Name, j)
		assert.Nil(t, err)
	}
	actual, err := handler.upgradeCache.Get(harvesterSystemNamespace, testUpgradeName)
	assert.Nil(t, err)
	for _, n := range []string{"node-1", "node-2"} {
		assert.Equal(t, StateFailed, actual.Status.NodeStatuses[n].State, n)
		assert.Equal(t, "node "+n+" cannot be migrated to Elemental 3: gpt: /dev/sda is not GPT", actual.Status.NodeStatuses[n].Message, n)
	}
	assert.Equal(t, StateFailed, actual.Labels[upgradeStateLabel])
}

// L77 (nested run, 2026-12-29): after the Upgrade had failed and been cleaned up, a later sync of its refused check job
// (the check pod was gone with a node drain of the next Upgrade) replaced the tool's reasons with "did not give a
// verdict" and set the cleanup label back to Pending; the Upgrade was no longer the latest, so its cleanup never ran
// again and the webhook refused every new Upgrade.
func TestJobHandler_syncMigrateCheckJob_endedUpgradeKeepsItsVerdict(t *testing.T) {
	const refusal = "node test-node cannot be migrated to Elemental 3: unit:multipathd.service: multipathd.service is " +
		"enabled | nothing was changed on any node; fix the node, then start a new Upgrade"
	_, e3Info := testRepoInfo(t, true)

	for _, tc := range []struct {
		name   string
		latest bool
	}{
		{name: "no longer the latest Upgrade: nothing recorded", latest: false},
		{name: "still the latest Upgrade, node already Failed: the first verdict stands", latest: true},
	} {
		upgrade := preparedUpgrade(e3Info, testNodeName)
		if !tc.latest {
			delete(upgrade.Labels, harvesterLatestUpgradeLabel)
		}
		upgrade.Labels[upgradeStateLabel] = StateFailed
		upgrade.Labels[upgradeCleanupLabel] = StateSucceeded
		setNodeUpgradeStatus(upgrade, testNodeName, StateFailed, nodeReasonMigrationRefused, refusal)
		upgrade.Labels[upgradeCleanupLabel] = StateSucceeded // setNodeUpgradeStatus marks the cleanup Pending again
		// the job failed on exit 42, and its pod is gone: no termination message to read any more
		job := migrateCheckJobFor(upgrade, testNodeName).Failed("PodFailurePolicy", "Container apply for pod x failed with exit code 42 matching FailJob rule at index 0").Build()
		clientset := fake.NewSimpleClientset(upgrade, job)
		handler := &jobHandler{
			namespace:     harvesterSystemNamespace,
			upgradeClient: fakeclients.UpgradeClient(clientset.HarvesterhciV1beta1().Upgrades),
			upgradeCache:  fakeclients.UpgradeCache(clientset.HarvesterhciV1beta1().Upgrades),
			podCache:      fakeclients.PodCache(clientset.CoreV1().Pods),
		}

		_, err := handler.OnChanged(job.Name, job)
		assert.Nil(t, err, tc.name)
		actual, err := handler.upgradeCache.Get(harvesterSystemNamespace, testUpgradeName)
		if !assert.Nil(t, err, tc.name) {
			continue
		}
		status := actual.Status.NodeStatuses[testNodeName]
		assert.Equal(t, StateFailed, status.State, tc.name)
		assert.Equal(t, nodeReasonMigrationRefused, status.Reason, tc.name)
		assert.Equal(t, refusal, status.Message, tc.name)
		assert.Equal(t, StateSucceeded, actual.Labels[upgradeCleanupLabel], tc.name)
	}
}
