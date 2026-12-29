package console

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/harvester/harvester/pkg/installer/config"
)

func TestUseElemental3Backend(t *testing.T) {
	dir := t.TempDir()
	old := elemental3DescriptionPath
	defer func() { elemental3DescriptionPath = old }()
	elemental3DescriptionPath = filepath.Join(dir, "install.yaml")

	t.Setenv(installBackendEnv, "")
	assert.False(t, useElemental3Backend(), "Elemental 1 media: no description")
	require.NoError(t, os.WriteFile(elemental3DescriptionPath, []byte("sourceOS: {}\n"), 0600))
	assert.True(t, useElemental3Backend(), "Elemental 3 media")
	t.Setenv(installBackendEnv, "elemental")
	assert.False(t, useElemental3Backend(), "forced Elemental 1")
	require.NoError(t, os.Remove(elemental3DescriptionPath))
	t.Setenv(installBackendEnv, "elemental3")
	assert.True(t, useElemental3Backend(), "forced Elemental 3")
}

func TestPrepareElemental3Install(t *testing.T) {
	dir := t.TempDir()
	oldDesc, oldSize, oldNM := elemental3DescriptionPath, diskSizeBytes, config.NMConnectionPath
	defer func() { elemental3DescriptionPath, diskSizeBytes, config.NMConnectionPath = oldDesc, oldSize, oldNM }()
	elemental3DescriptionPath = filepath.Join(dir, "media-install.yaml")
	config.NMConnectionPath = filepath.Join(dir, "nm")
	require.NoError(t, os.WriteFile(elemental3DescriptionPath, []byte("sourceOS:\n  uri: dir:///x\nbootloader:\n  name: grub\n"), 0600))
	diskSizeBytes = func(string) (uint64, error) { return 300 << 30, nil }

	c := config.NewHarvesterConfig()
	c.ServerURL, c.Token = "https://vip.example:443", "t"
	c.Install.Mode, c.Install.Device = "join", "/dev/vda"
	c.OS.Hostname = "n2"
	c.Install.ManagementInterface = config.Network{Interfaces: []config.NetworkInterface{{Name: "ens3"}}, Method: config.NetworkMethodDHCP}

	planDir := filepath.Join(dir, "plan")
	plan, err := prepareElemental3Install(c, planDir)
	require.NoError(t, err)
	assert.Contains(t, plan.KernelCmdline, "enforcing=1")
	for _, f := range []string{"install.yaml", "hook.sh", "overlay/oem/harvester.config",
		"overlay/usr/local/.state/etc-rancher.bind/rancherd/config.yaml", "overlay/etc/hostname"} {
		_, err := os.Stat(filepath.Join(planDir, f))
		assert.NoError(t, err, f)
	}
	// the live system's management network profiles were written for harv-install-e3 to carry over
	profiles, _ := filepath.Glob(filepath.Join(dir, "nm", "*.nmconnection"))
	assert.NotEmpty(t, profiles)

	env, err := elemental3Env(c, planDir)
	require.NoError(t, err)
	joined := strings.Join(env, "\n")
	assert.Contains(t, joined, "HARVESTER_E3_DIR="+planDir)
	assert.Contains(t, joined, "HARVESTER_DEVICE=/dev/vda")
	assert.NotContains(t, joined, "HARVESTER_DATA_DISK=")

	c.Install.Mode = config.ModeInstall
	_, err = prepareElemental3Install(c, planDir)
	assert.ErrorContains(t, err, "not supported on Elemental 3")
}
