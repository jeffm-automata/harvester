package repoinfo

import "gopkg.in/yaml.v2"

type HarvesterRelease struct {
	Harvester            string `yaml:"harvester,omitempty"`
	HarvesterChart       string `yaml:"harvesterChart,omitempty"`
	OS                   string `yaml:"os,omitempty"`
	Kubernetes           string `yaml:"kubernetes,omitempty"`
	Rancher              string `yaml:"rancher,omitempty"`
	MonitoringChart      string `yaml:"monitoringChart,omitempty"`
	MinUpgradableVersion string `yaml:"minUpgradableVersion,omitempty"`
	// Elemental3 is set by a release that moves nodes to Elemental 3 (the "elemental3" block of
	// harvester-release.yaml, read by package/upgrade/lib.sh as REPO_E3_*). Only the OS image is read here: it
	// tells that the release targets Elemental 3.
	Elemental3 *Elemental3Release `yaml:"elemental3,omitempty"`
}

// Elemental3Release is the part of the "elemental3" block of harvester-release.yaml the controller reads.
type Elemental3Release struct {
	OSImage string `yaml:"osImage,omitempty"`
}

// TargetsElemental3 tells whether the release moves nodes to Elemental 3.
func (r HarvesterRelease) TargetsElemental3() bool {
	return r.Elemental3 != nil && r.Elemental3.OSImage != ""
}

type RepoInfo struct {
	Release HarvesterRelease
}

func (info *RepoInfo) Marshall() (string, error) {
	out, err := yaml.Marshal(info)
	if err != nil {
		return "", err
	}
	return string(out), nil
}

func (info *RepoInfo) Load(data string) error {
	return yaml.Unmarshal([]byte(data), info)
}
