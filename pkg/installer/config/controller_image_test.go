package config

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"gopkg.in/yaml.v3"

	"github.com/harvester/harvester/pkg/installer/util"
)

// apiserverImage renders the bootstrap resources of conf and returns the values of the harvester ManagedChart's
// containers.apiserver.image
func apiserverImage(t *testing.T, conf *HarvesterConfig) map[string]interface{} {
	t.Helper()
	setConfigDefaultValues(conf)
	res, err := genBootstrapResources(conf)
	require.NoError(t, err)
	var doc struct {
		Resources []map[string]interface{} `yaml:"resources"`
	}
	require.NoError(t, yaml.Unmarshal([]byte(res["10-harvester.yaml"]), &doc))
	for _, r := range doc.Resources {
		md, _ := r["metadata"].(map[string]interface{})
		if r["kind"] != "ManagedChart" || md["name"] != "harvester" {
			continue
		}
		spec := r["spec"].(map[string]interface{})
		values := spec["values"].(map[string]interface{})
		img := values["containers"].(map[string]interface{})["apiserver"].(map[string]interface{})["image"]
		return img.(map[string]interface{})
	}
	t.Fatal("no ManagedChart harvester in 10-harvester.yaml")
	return nil
}

func withMediaFile(t *testing.T, content *string) {
	t.Helper()
	old := MediaControllerImageFile
	MediaControllerImageFile = filepath.Join(t.TempDir(), "controller-image")
	t.Cleanup(func() { MediaControllerImageFile = old })
	if content != nil {
		require.NoError(t, os.WriteFile(MediaControllerImageFile, []byte(*content), 0644))
	}
}

func loadConf(t *testing.T) *HarvesterConfig {
	t.Helper()
	conf, err := LoadHarvesterConfig(util.LoadFixture(t, "harvester-config.yaml"))
	require.NoError(t, err)
	return conf
}

func strp(s string) *string { return &s }

func TestControllerImage_FromMedium(t *testing.T) {
	withMediaFile(t, strp("ghcr.io/jeffm-automata/harvester:v1.9.0-c81a.1\n"))
	conf := loadConf(t)
	img := apiserverImage(t, conf)
	assert.Equal(t, "ghcr.io/jeffm-automata/harvester", img["repository"])
	assert.Equal(t, "v1.9.0-c81a.1", img["tag"])
	assert.Equal(t, "IfNotPresent", img["imagePullPolicy"])
	// the saved configuration (/oem/harvester.config) records it
	assert.Equal(t, "ghcr.io/jeffm-automata/harvester:v1.9.0-c81a.1", conf.HarvesterControllerImage)
}

func TestControllerImage_RegistryWithPort(t *testing.T) {
	withMediaFile(t, strp("registry.example:5000/e3/harvester:v1.9.0-x.1"))
	img := apiserverImage(t, loadConf(t))
	assert.Equal(t, "registry.example:5000/e3/harvester", img["repository"])
	assert.Equal(t, "v1.9.0-x.1", img["tag"])
}

func TestControllerImage_NoMediumFile(t *testing.T) {
	withMediaFile(t, nil)
	conf := loadConf(t)
	img := apiserverImage(t, conf)
	assert.NotContains(t, img, "repository", "without the medium's file the chart's own image stays")
	assert.NotContains(t, img, "tag")
	assert.Equal(t, "IfNotPresent", img["imagePullPolicy"])
	assert.Empty(t, conf.HarvesterControllerImage)
}

func TestControllerImage_InvalidIgnored(t *testing.T) {
	for _, bad := range []string{
		"", "ghcr.io/jeffm-automata/harvester", // no tag
		"ghcr.io/jeffm-automata/harvester@sha256:9a13d66b0000000000000000000000000000000000000000000000000000abcd",
		"ghcr.io/Jeffm/harvester:v1", "harvester:v1 extra", "ghcr.io/x/harvester:",
	} {
		withMediaFile(t, strp(bad))
		img := apiserverImage(t, loadConf(t))
		assert.NotContains(t, img, "repository", "input %q", bad)
		assert.NotContains(t, img, "tag", "input %q", bad)
	}
}

func TestControllerImage_ConfigWins(t *testing.T) {
	withMediaFile(t, strp("ghcr.io/jeffm-automata/harvester:v1.9.0-c81a.1"))
	conf := loadConf(t)
	conf.HarvesterControllerImage = "rancher/harvester:v1.9.0"
	img := apiserverImage(t, conf)
	assert.Equal(t, "rancher/harvester", img["repository"])
	assert.Equal(t, "v1.9.0", img["tag"])
}

func TestSplitImageRef(t *testing.T) {
	for ref, want := range map[string][2]string{
		"rancher/harvester:v1.9.0":                       {"rancher/harvester", "v1.9.0"},
		"docker.io/rancher/harvester:v1.9.0":             {"docker.io/rancher/harvester", "v1.9.0"},
		"localhost:5000/e3p/harvester:v1.9.0-c84a.1":     {"localhost:5000/e3p/harvester", "v1.9.0-c84a.1"},
		"ghcr.io/jeffm-automata/harvester:v1.9.0-c81a.1": {"ghcr.io/jeffm-automata/harvester", "v1.9.0-c81a.1"},
		"harvester:dev":                                  {"harvester", "dev"},
	} {
		r, tag, ok := splitImageRef(ref)
		assert.True(t, ok, ref)
		assert.Equal(t, want[0], r, ref)
		assert.Equal(t, want[1], tag, ref)
	}
	for _, ref := range []string{"localhost:5000/e3p/harvester", "a/b@sha256:00", ":tag", "a/b:c:d"} {
		_, _, ok := splitImageRef(ref)
		assert.False(t, ok, ref)
	}
}
