package upgrade

import (
	"strconv"
	"testing"

	"github.com/stretchr/testify/assert"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"

	"github.com/harvester/harvester/pkg/controller/master/upgrade/repoinfo"
)

func TestApplyNodeJob_PodFailurePolicy(t *testing.T) {
	repoInfo := &repoinfo.RepoInfo{Release: repoinfo.HarvesterRelease{Harvester: testVersion}}
	for _, jobType := range []string{upgradeJobTypePreDrain, upgradeJobTypePostDrain, upgradeJobTypeSingleNodeUpgrade} {
		job := applyNodeJob(newTestUpgradeBuilder().Build(), repoInfo, testNodeName, jobType)

		// podFailurePolicy is only valid with restartPolicy Never
		assert.Equal(t, corev1.RestartPolicyNever, job.Spec.Template.Spec.RestartPolicy, jobType)
		// ordinary failures keep the default back-off
		assert.Nil(t, job.Spec.BackoffLimit, jobType)

		if assert.NotNil(t, job.Spec.PodFailurePolicy, jobType) && assert.Len(t, job.Spec.PodFailurePolicy.Rules, 1, jobType) {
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

func TestNodeJobNoRetryExitCode(t *testing.T) {
	// The code must not collide with an ordinary failure, the shell's own codes or signal exits.
	assert.NotEqual(t, 0, nodeJobNoRetryExitCode)
	assert.NotEqual(t, 1, nodeJobNoRetryExitCode)
	assert.NotEqual(t, 2, nodeJobNoRetryExitCode)
	assert.Less(t, nodeJobNoRetryExitCode, 126)
}
