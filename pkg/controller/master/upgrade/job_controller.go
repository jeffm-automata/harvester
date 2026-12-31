package upgrade

import (
	"errors"
	"fmt"
	"reflect"
	"strings"
	"unicode/utf8"

	jobv1 "github.com/rancher/wrangler/v3/pkg/generated/controllers/batch/v1"
	ctlcorev1 "github.com/rancher/wrangler/v3/pkg/generated/controllers/core/v1"
	"github.com/sirupsen/logrus"
	batchv1 "k8s.io/api/batch/v1"
	v1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
	clusterv1 "sigs.k8s.io/cluster-api/api/v1beta1"

	harvesterv1 "github.com/harvester/harvester/pkg/apis/harvesterhci.io/v1beta1"
	"github.com/harvester/harvester/pkg/controller/master/upgrade/repoinfo"
	ctlclusterv1 "github.com/harvester/harvester/pkg/generated/controllers/cluster.x-k8s.io/v1beta1"
	ctlharvesterv1 "github.com/harvester/harvester/pkg/generated/controllers/harvesterhci.io/v1beta1"
	upgradev1 "github.com/harvester/harvester/pkg/generated/controllers/upgrade.cattle.io/v1"
	"github.com/harvester/harvester/pkg/util"
)

const (
	StateUpgrading               = "Upgrading"
	StatePreparingLoggingInfra   = util.UpgradeStatePreparingLoggingInfra
	StateLoggingInfraPrepared    = util.UpgradeStateLoggingInfraPrepared
	StateCreatingUpgradeImage    = "CreatingUpgradeImage"
	StatePreparingRepo           = "PreparingRepo"
	StateRepoPrepared            = "RepoPrepared"
	StatePreparingNodes          = "PreparingNodes"
	StateUpgradingSystemServices = "UpgradingSystemServices"
	StateUpgradingNodes          = "UpgradingNodes"
	StateSucceeded               = "Succeeded"
	StateFailed                  = "Failed"
	StatePending                 = "Pending"

	nodeStateImagesPreloading       = "Images preloading"
	nodeStateImagesPreloaded        = "Images preloaded"
	nodeStateUpgradePaused          = "Node-upgrade paused"
	nodeStatePreDraining            = "Pre-draining"
	nodeStatePreDrained             = "Pre-drained"
	nodeStatePostDraining           = "Post-draining"
	nodeStateWaitingReboot          = "Waiting Reboot"
	upgradePlanLabel                = "upgrade.cattle.io/plan"
	upgradeNodeLabel                = "upgrade.cattle.io/node"
	upgradeStateLabel               = util.LabelHarvesterUpgradeState
	upgradeJobTypeLabel             = "harvesterhci.io/upgradeJobType"
	upgradeCleanupLabel             = "harvesterhci.io/upgradeCleanup"
	upgradeJobTypePreDrain          = "pre-drain"
	upgradeJobTypePostDrain         = "post-drain"
	upgradeJobTypeRestoreVM         = "restore-vm"
	upgradeJobTypeSingleNodeUpgrade = "single-node-upgrade"
	// upgradeJobTypeMigrateCheck is the read-only job that runs the Elemental 3 tool's migration check on a node
	// before a release that moves nodes to Elemental 3 changes anything (see migrateCheckJob).
	upgradeJobTypeMigrateCheck = "migrate-check"

	// maxNodeJobMessageLength bounds the termination message of a failed node job pod that is copied into the
	// Upgrade's node status (the kubelet itself keeps up to 4096 bytes per container).
	maxNodeJobMessageLength = 1024

	// nodeReasonStoppedOnPreviousOS is the node status reason when a node job exited with nodeJobNoRetryExitCode:
	// the job stopped on purpose, was not retried, and the node runs the OS it ran before the job (for example its
	// new OS failed to boot and it came back on the previous one). The node state is Failed, so the Upgrade stops.
	nodeReasonStoppedOnPreviousOS = "StoppedOnPreviousOS"
	// nodeMessageStoppedOnPreviousOS is the message for that reason when the job wrote no termination message.
	nodeMessageStoppedOnPreviousOS = "The node's upgrade job stopped and was not retried; the node runs the OS it ran before the upgrade. See the job's pod log for the cause."

	// nodeReasonMigrationRefused is the node status reason when the Elemental 3 migration check refused the node:
	// the node cannot be moved to Elemental 3 by this release. The Upgrade fails before system services are upgraded
	// and before any node is drained.
	nodeReasonMigrationRefused = "Elemental3MigrationRefused"
	// nodeReasonMigrationCheckFailed is the node status reason when the migration check job failed without a verdict.
	nodeReasonMigrationCheckFailed = "Elemental3MigrationCheckFailed"
	// nodeReasonMigrationCheckPassed is the node status reason once the check passed. The state stays as it was and
	// the message stays empty: Harvester's Upgrade page shows every node message in its error style, so a message
	// would make a passed check look like a failure. Setting the reason changes the Upgrade, which lets the upgrade
	// controller go on once every node's check job completed.
	nodeReasonMigrationCheckPassed = "Elemental3MigrationCheckPassed"
)

// jobHandler syncs upgrade CRD status on upgrade job changes
type jobHandler struct {
	namespace     string
	planCache     upgradev1.PlanCache
	upgradeClient ctlharvesterv1.UpgradeClient
	upgradeCache  ctlharvesterv1.UpgradeCache

	machineCache   ctlclusterv1.MachineCache
	secretClient   ctlcorev1.SecretClient
	nodeClient     ctlcorev1.NodeClient
	nodeCache      ctlcorev1.NodeCache
	jobClient      jobv1.JobClient
	jobCache       jobv1.JobCache
	configMapCache ctlcorev1.ConfigMapCache
	settingCache   ctlharvesterv1.SettingCache
	podCache       ctlcorev1.PodCache
}

func (h *jobHandler) OnChanged(_ string, job *batchv1.Job) (*batchv1.Job, error) {
	if job == nil || job.DeletionTimestamp != nil || job.Labels == nil || (job.Namespace != upgradeNamespace && job.Namespace != sucNamespace) {
		return job, nil
	}

	upgradeControllerLock.Lock()
	defer upgradeControllerLock.Unlock()

	planName := job.Labels[upgradePlanLabel]
	nodeName := job.Labels[upgradeNodeLabel]

	switch {
	case planName != "" && nodeName != "":
		return h.syncPlanJob(job, planName, nodeName)
	case job.Labels[harvesterUpgradeComponentLabel] == nodeComponent && job.Labels[upgradeJobTypeLabel] == upgradeJobTypeMigrateCheck:
		return h.syncMigrateCheckJob(job)
	case job.Labels[harvesterUpgradeComponentLabel] == nodeComponent:
		return h.syncNodeJob(job)
	case job.Labels[harvesterUpgradeComponentLabel] == manifestComponent:
		return h.syncManifestJob(job)
	}

	return job, nil
}

func (h *jobHandler) syncNodeJob(job *batchv1.Job) (*batchv1.Job, error) {
	jobType, ok := job.Labels[upgradeJobTypeLabel]
	if !ok {
		return nil, errors.New("sync a job without type")
	}

	nodeName, ok := job.Labels[harvesterNodeLabel]
	if !ok {
		return job, nil
	}

	node, err := h.nodeCache.Get(nodeName)
	if err != nil {
		return job, nil
	}

	machineName, ok := node.Annotations[clusterv1.MachineAnnotation]
	if !ok {
		return job, nil
	}

	upgradeName, ok := job.Labels[harvesterUpgradeLabel]
	if !ok {
		return job, nil
	}
	upgrade, err := h.upgradeCache.Get(h.namespace, upgradeName)
	if err != nil {
		return job, err
	}
	// Only the latest Upgrade's node jobs act. A job of an earlier Upgrade is synced again when the controller
	// restarts or its leader moves (for example when a later Upgrade drains the node it ran on); a completed
	// single-node-upgrade job of an earlier release would otherwise rewrite that ended Upgrade and put the earlier
	// release's OS as harvesterhci.io/pendingOSImage on a node that runs a newer one.
	if upgrade.Labels[harvesterLatestUpgradeLabel] != "true" {
		return job, nil
	}

	repoInfo, err := getCachedRepoInfo(upgrade)
	if err != nil {
		return job, err
	}

	toUpdate := upgrade.DeepCopy()

	preDrained := false
	postDrained := false
	for _, condition := range job.Status.Conditions {
		if condition.Type == batchv1.JobFailed && condition.Status == "True" {
			reason, message, fromPod := h.nodeJobFailureStatus(job, condition)
			if current, ok := upgrade.Status.NodeStatuses[nodeName]; ok && !fromPod &&
				current.State == StateFailed && current.Message != "" {
				// The pod that gave the cause is gone (for example deleted by hand); keep what is already shown.
				reason, message = current.Reason, current.Message
			}
			if reason == nodeReasonStoppedOnPreviousOS {
				logrus.WithFields(logrus.Fields{"job": job.Name, "node": nodeName}).
					Infof("Node job stopped without retry; the node runs its previous OS: %s", message)
			}
			setNodeUpgradeStatus(toUpdate, nodeName, StateFailed, reason, message)
		} else if condition.Type == batchv1.JobComplete && condition.Status == "True" {
			nodeState := upgrade.Status.NodeStatuses[nodeName].State
			if jobType == upgradeJobTypePreDrain && nodeState == nodeStatePreDraining {
				logrus.Debugf("Pre-drain job %s is done.", job.Name)
				setNodeUpgradeStatus(toUpdate, nodeName, nodeStatePreDrained, "", "")
				preDrained = true
			} else if jobType == upgradeJobTypePostDrain && nodeState == nodeStatePostDraining {
				logrus.Debugf("Post-drain job %s is done.", job.Name)
				if repoInfo.Release.OS == node.Status.NodeInfo.OSImage {
					if err = h.sendRestoreVMJob(upgrade, node, repoInfo); err != nil {
						return job, err
					}
					setNodeUpgradeStatus(toUpdate, nodeName, StateSucceeded, "", "")
					postDrained = true
				} else {
					setNodeUpgradeStatus(toUpdate, nodeName, nodeStateWaitingReboot, "", "")
					if err := h.setNodeWaitRebootLabel(node, repoInfo); err != nil {
						logrus.Warnf("Failed to set wait-reboot label on node %s: %v, this might cause the potential issue.", node.Name, err)
						return nil, err
					}
					// postDrain ack will be handled in node controller
				}
			} else if jobType == upgradeJobTypeSingleNodeUpgrade {
				logrus.Debugf("Single-node-upgrade job %s is done.", job.Name)
				if repoInfo.Release.OS == node.Status.NodeInfo.OSImage {
					if err = h.sendRestoreVMJob(upgrade, node, repoInfo); err != nil {
						return job, err
					}
					setNodeUpgradeStatus(toUpdate, nodeName, StateSucceeded, "", "")
				} else {
					setNodeUpgradeStatus(toUpdate, nodeName, nodeStateWaitingReboot, "", "")
					if err := h.setNodeWaitRebootLabel(node, repoInfo); err != nil {
						logrus.Warnf("Failed to set wait-reboot label on node %s: %v, this might cause the potential issue.", node.Name, err)
						return nil, err
					}
				}
			}
		}
	}
	if !reflect.DeepEqual(upgrade, toUpdate) {
		if _, err := h.upgradeClient.Update(toUpdate); err != nil {
			return job, err
		}
	}

	// find machine plan secret
	secrets, err := h.secretClient.List(rancherPlanSecretNamespace, metav1.ListOptions{
		LabelSelector: fmt.Sprintf("%s=%s", rancherPlanSecretMachineLabel, machineName),
		FieldSelector: fmt.Sprintf("type=%s", rancherPlanSecretType),
	})
	if err != nil {
		return job, err
	}

	if len(secrets.Items) != 1 {
		return job, fmt.Errorf("found %d plan secret for machine %s", len(secrets.Items), machineName)
	}

	secret := secrets.Items[0]

	if preDrained {
		toUpdate := secret.DeepCopy()
		if toUpdate.Annotations == nil {
			toUpdate.Annotations = make(map[string]string)
		}
		toUpdate.Annotations[preDrainAnnotation] = secret.Annotations[rke2PreDrainAnnotation]
		if _, err := h.secretClient.Update(toUpdate); err != nil {
			return nil, err
		}
	}

	if postDrained {
		toUpdate := secret.DeepCopy()
		if toUpdate.Annotations == nil {
			toUpdate.Annotations = make(map[string]string)
		}
		toUpdate.Annotations[postDrainAnnotation] = secret.Annotations[rke2PostDrainAnnotation]
		if _, err := h.secretClient.Update(toUpdate); err != nil {
			return nil, err
		}
	}

	return job, nil
}

// nodeJobFailureStatus returns the reason and message for the node status of a failed node upgrade job, and whether
// they come from a pod.
//   - The upgrade container of the newest failed pod exited with nodeJobNoRetryExitCode: the job stopped on purpose
//     and the node runs the OS it ran before the job. The reason is nodeReasonStoppedOnPreviousOS and the message the
//     container's termination message, or a fixed text if it wrote none.
//   - Otherwise the reason is the Job's own condition reason, and the message the container's termination message
//     (what the job wrote to /dev/termination-log), or the Job condition's message if there is none, as before.
//
// Messages are bounded in length.
func (h *jobHandler) nodeJobFailureStatus(job *batchv1.Job, condition batchv1.JobCondition) (string, string, bool) {
	reason, message := condition.Reason, condition.Message
	terminated := h.newestFailedNodeJobContainer(job)
	if terminated == nil {
		return reason, message, false
	}
	m := boundNodeJobMessage(terminated.Message)
	if terminated.ExitCode == nodeJobNoRetryExitCode {
		if m == "" {
			m = nodeMessageStoppedOnPreviousOS
		}
		return nodeReasonStoppedOnPreviousOS, m, true
	}
	if m == "" {
		return reason, message, false
	}
	return reason, m, true
}

// newestFailedNodeJobContainer returns the terminated state of the upgrade container of the job's newest failed pod,
// or nil. Errors are logged, never returned: the node status then keeps the Job condition's text.
func (h *jobHandler) newestFailedNodeJobContainer(job *batchv1.Job) *v1.ContainerStateTerminated {
	if h.podCache == nil {
		return nil
	}
	pods, err := h.podCache.List(job.Namespace, labels.SelectorFromSet(labels.Set{batchv1.JobNameLabel: job.Name}))
	if err != nil {
		logrus.WithError(err).Warnf("Failed to list the pods of job %s/%s", job.Namespace, job.Name)
		return nil
	}

	var newest *v1.ContainerStateTerminated
	var newestPod *v1.Pod
	for _, pod := range pods {
		if pod == nil || pod.Status.Phase != v1.PodFailed {
			continue
		}
		// a pod of an older job with the same name is not this job's
		if owner := metav1.GetControllerOf(pod); owner != nil && job.UID != "" && owner.UID != job.UID {
			continue
		}
		for i := range pod.Status.ContainerStatuses {
			status := &pod.Status.ContainerStatuses[i]
			if status.Name != nodeJobContainerName || status.State.Terminated == nil {
				continue
			}
			terminated := status.State.Terminated
			if newest == nil || terminated.FinishedAt.After(newest.FinishedAt.Time) ||
				(terminated.FinishedAt.Equal(&newest.FinishedAt) && pod.CreationTimestamp.After(newestPod.CreationTimestamp.Time)) {
				newest, newestPod = terminated, pod
			}
		}
	}
	return newest
}

// boundNodeJobMessage trims a termination message and cuts it to maxNodeJobMessageLength bytes without splitting a
// UTF-8 character.
func boundNodeJobMessage(message string) string {
	const suffix = " ..."
	message = strings.TrimSpace(message)
	if len(message) <= maxNodeJobMessageLength {
		return message
	}
	cut := message[:maxNodeJobMessageLength-len(suffix)]
	for len(cut) > 0 && !utf8.ValidString(cut) {
		cut = cut[:len(cut)-1]
	}
	return cut + suffix
}

// syncMigrateCheckJob records the verdict of a node's Elemental 3 migration check in the Upgrade.
//   - Failed: the node's state becomes Failed, with reason nodeReasonMigrationRefused and the job's cause (it names the
//     node and the tool's refusals) when the check refused the node, or nodeReasonMigrationCheckFailed when the job
//     failed without a verdict. Failed sets NodesUpgraded to False, so the Upgrade is Failed and cleaned up; at this
//     point no system service is upgraded and no node is drained. Every refused node is recorded, also after the
//     first one failed the Upgrade.
//   - Complete: the node keeps its state and gets reason nodeReasonMigrationCheckPassed, without a message (the
//     Upgrade page shows any node message as an error). The change of the Upgrade lets the upgrade controller go on
//     when every node passed.
//
// Nothing is recorded once system services are being upgraded: the check is over by then.
func (h *jobHandler) syncMigrateCheckJob(job *batchv1.Job) (*batchv1.Job, error) {
	nodeName := job.Labels[harvesterNodeLabel]
	upgradeName := job.Labels[harvesterUpgradeLabel]
	if nodeName == "" || upgradeName == "" {
		return job, nil
	}
	upgrade, err := h.upgradeCache.Get(h.namespace, upgradeName)
	if err != nil {
		if apierrors.IsNotFound(err) {
			return job, nil
		}
		return job, err
	}
	if harvesterv1.SystemServicesUpgraded.GetStatus(upgrade) != "" {
		return job, nil
	}
	// Only the latest Upgrade records verdicts. An earlier one has ended and its cleanup does not run again: writing its
	// status again would set its cleanup label back to Pending, and the webhook would refuse every new Upgrade.
	if upgrade.Labels[harvesterLatestUpgradeLabel] != "true" {
		return job, nil
	}

	toUpdate := upgrade.DeepCopy()
	for _, condition := range job.Status.Conditions {
		if condition.Status != v1.ConditionTrue {
			continue
		}
		switch condition.Type {
		case batchv1.JobFailed:
			// The first verdict stands. A later sync of the same job, for example after its pod is gone and the
			// tool's reasons with it, must not replace the node's reasons or reopen the Upgrade's cleanup.
			if current, ok := upgrade.Status.NodeStatuses[nodeName]; ok && current.State == StateFailed {
				continue
			}
			reason, message := h.migrateCheckFailureStatus(job, nodeName, condition)
			logrus.WithFields(logrus.Fields{"job": job.Name, "node": nodeName}).
				Infof("Elemental 3 migration check failed (%s): %s", reason, message)
			setNodeUpgradeStatus(toUpdate, nodeName, StateFailed, reason, message)
			harvesterv1.UpgradeCompleted.Reason(toUpdate, reason)
			harvesterv1.UpgradeCompleted.Message(toUpdate, message)
		case batchv1.JobComplete:
			current, ok := upgrade.Status.NodeStatuses[nodeName]
			if upgrade.Labels[upgradeStateLabel] != StatePreparingNodes || (ok && current.State == StateFailed) {
				continue
			}
			setNodeUpgradeStatus(toUpdate, nodeName, current.State, nodeReasonMigrationCheckPassed, "")
		}
	}
	if !reflect.DeepEqual(upgrade, toUpdate) {
		if _, err := h.upgradeClient.Update(toUpdate); err != nil {
			return job, err
		}
	}
	return job, nil
}

// migrateCheckFailureStatus returns the reason and message for a failed migration check job. The message always
// names the node.
func (h *jobHandler) migrateCheckFailureStatus(job *batchv1.Job, nodeName string, condition batchv1.JobCondition) (string, string) {
	terminated := h.newestFailedNodeJobContainer(job)
	var m string
	if terminated != nil {
		m = boundNodeJobMessage(terminated.Message)
	}
	if terminated != nil && terminated.ExitCode == nodeJobNoRetryExitCode {
		if m == "" {
			m = fmt.Sprintf("node %s cannot be migrated to Elemental 3; see the pod log of job %s", nodeName, job.Name)
		}
		return nodeReasonMigrationRefused, m
	}
	if m == "" {
		m = condition.Message
	}
	return nodeReasonMigrationCheckFailed, boundNodeJobMessage(fmt.Sprintf(
		"the Elemental 3 migration check of node %s did not give a verdict (%s): %s", nodeName, condition.Reason, m))
}

func (h *jobHandler) syncPlanJob(job *batchv1.Job, planName string, nodeName string) (*batchv1.Job, error) {
	plan, err := h.planCache.Get(sucNamespace, planName)
	if err != nil {
		return job, err
	}
	upgradeName, ok := plan.Labels[harvesterUpgradeLabel]
	if !ok {
		return job, nil
	}
	upgrade, err := h.upgradeCache.Get(h.namespace, upgradeName)
	if err != nil {
		return job, err
	}

	if upgrade.Labels[upgradeStateLabel] != StatePreparingNodes {
		return job, nil
	}

	toUpdate := upgrade.DeepCopy()

	if job.Status.Active > 0 {
		setNodeUpgradeStatus(toUpdate, nodeName, nodeStateImagesPreloading, "", "")
	}

	for _, condition := range job.Status.Conditions {
		if condition.Type == batchv1.JobFailed && condition.Status == "True" {
			setNodeUpgradeStatus(toUpdate, nodeName, StateFailed, condition.Reason, condition.Message)
		} else if condition.Type == batchv1.JobComplete && condition.Status == "True" {
			setNodeUpgradeStatus(toUpdate, nodeName, nodeStateImagesPreloaded, "", "")
		}
	}
	if !reflect.DeepEqual(upgrade, toUpdate) {
		if _, err := h.upgradeClient.Update(toUpdate); err != nil {
			return job, err
		}
	}

	return job, nil
}

func (h *jobHandler) syncManifestJob(job *batchv1.Job) (*batchv1.Job, error) {
	upgradeName, ok := job.Labels[harvesterUpgradeLabel]
	if !ok {
		return job, nil
	}

	upgrade, err := h.upgradeCache.Get(h.namespace, upgradeName)
	if err != nil {
		if apierrors.IsNotFound(err) {
			return job, nil
		}
		return job, err
	}

	if upgrade.Labels[harvesterLatestUpgradeLabel] != "true" {
		return job, nil
	}

	if !harvesterv1.SystemServicesUpgraded.IsUnknown(upgrade) || job.Status.Active > 0 {
		return job, nil
	}

	toUpdate := upgrade.DeepCopy()
	for _, condition := range job.Status.Conditions {
		if condition.Type == batchv1.JobFailed && condition.Status == "True" {
			setHelmChartUpgradeStatus(toUpdate, v1.ConditionFalse, condition.Reason, condition.Message)
		} else if condition.Type == batchv1.JobComplete && condition.Status == "True" {
			setHelmChartUpgradeStatus(toUpdate, v1.ConditionTrue, "", "")
		}
	}
	if !reflect.DeepEqual(upgrade, toUpdate) {
		if _, err := h.upgradeClient.Update(toUpdate); err != nil {
			return job, err
		}
	}

	return job, nil
}

func (h *jobHandler) setNodeWaitRebootLabel(node *v1.Node, repoInfo *repoinfo.RepoInfo) error {
	nodeUpdate := node.DeepCopy()
	if nodeUpdate.Annotations == nil {
		nodeUpdate.Annotations = make(map[string]string)
	}
	nodeUpdate.Annotations[harvesterNodePendingOSImage] = repoInfo.Release.OS
	_, err := h.nodeClient.Update(nodeUpdate)
	return err
}

func (h *jobHandler) sendRestoreVMJob(upgrade *harvesterv1.Upgrade, node *v1.Node, repoInfo *repoinfo.RepoInfo) error {
	restoreVM, err := util.IsRestoreVM(h.settingCache)
	if err != nil {
		logrus.WithFields(logrus.Fields{"name": upgrade.Name, "node": node.Name}).WithError(err).
			Errorf("Failed to get setting UpgradeConfig, skip restore VM job")
		return nil
	}
	// skip if restore VM is not enabled
	if !restoreVM {
		return nil
	}
	// skip if the node is a witness node
	if _, found := node.Labels[util.HarvesterWitnessNodeLabelKey]; found {
		return nil
	}
	cmName := util.GetRestoreVMConfigMapName(upgrade.Name)
	// skip if there is no restore VM config map or the config map does not contain any VM names
	cm, err := h.configMapCache.Get(upgrade.Namespace, cmName)
	if err != nil {
		if apierrors.IsNotFound(err) {
			return nil
		}
		return fmt.Errorf("failed to get ConfigMap %s: %w", cmName, err)
	}
	if cm.Data == nil || strings.TrimSpace(cm.Data[node.Name]) == "" {
		return nil
	}

	restoreVMJob := applyRestoreVMJob(upgrade, repoInfo, node.Name)
	_, err = h.jobCache.Get(restoreVMJob.Namespace, restoreVMJob.Name)
	if err == nil {
		// job already exists, no need to create it again
		return nil
	}
	if !apierrors.IsNotFound(err) {
		return fmt.Errorf("failed to get restore VM job for node %s: %w", node.Name, err)
	}
	// job does not exist, create it
	_, err = h.jobClient.Create(restoreVMJob)
	if err != nil && !apierrors.IsAlreadyExists(err) {
		return fmt.Errorf("failed to create restore VM job for node %s: %w", node.Name, err)
	}
	logrus.WithFields(logrus.Fields{"upgrade": upgrade.Name, "node": node.Name}).
		Info("Restore VM job has been created successfully")
	return nil
}
