package console

import (
	"context"
	"fmt"
	"os"
	"strings"

	"github.com/jroimartin/gocui"
	"github.com/sirupsen/logrus"

	"github.com/harvester/harvester/pkg/installer/config"
	"github.com/harvester/harvester/pkg/installer/util"
)

const (
	// installBackendEnv selects the install backend: "elemental3" or "elemental"; unset, the media decide
	installBackendEnv = "HARVESTER_INSTALL_BACKEND"
	// elemental3PlanDir holds the description, hook and overlay tree harv-install-e3 passes to elemental3ctl
	elemental3PlanDir   = "/tmp/harvester-e3"
	elemental3InstallSh = "/usr/sbin/harv-install-e3"
)

var (
	// variables for tests
	elemental3DescriptionPath = config.Elemental3InstallDescription
	diskSizeBytes             = util.GetDiskSizeBytes
)

// useElemental3Backend tells whether this installer runs from Elemental 3 installer media: they carry the
// deployment description elemental3ctl installs from; Elemental 1 media do not.
func useElemental3Backend() bool {
	switch strings.TrimSpace(os.Getenv(installBackendEnv)) {
	case "elemental3":
		return true
	case "elemental":
		return false
	}
	_, err := os.Stat(elemental3DescriptionPath)
	return err == nil
}

// elemental3Env is the environment of harv-install-e3.
func elemental3Env(hvstConfig *config.HarvesterConfig, planDir string) ([]string, error) {
	ev, err := hvstConfig.ToCosInstallEnv() // HARVESTER_DEVICE, HARVESTER_ISO_URL, HARVESTER_WITH_NET_IMAGES, ...
	if err != nil {
		return nil, err
	}
	env := append(os.Environ(), ev...)
	env = append(env,
		fmt.Sprintf("HARVESTER_E3_DIR=%s", planDir),
		fmt.Sprintf("HARVESTER_INSTALLATION_LOG=%s", defaultLogFilePath),
	)
	if hvstConfig.DataDisk != "" {
		env = append(env, fmt.Sprintf("HARVESTER_DATA_DISK=%s", hvstConfig.DataDisk))
	}
	return env, nil
}

// prepareElemental3Install converts the configuration and writes what harv-install-e3 needs into planDir.
func prepareElemental3Install(hvstConfig *config.HarvesterConfig, planDir string) (*config.Elemental3Plan, error) {
	if err := config.Elemental3Supported(hvstConfig); err != nil {
		return nil, err
	}
	base, err := os.ReadFile(elemental3DescriptionPath)
	if err != nil {
		return nil, fmt.Errorf("reading the installer media's description: %w", err)
	}
	size, err := diskSizeBytes(hvstConfig.Install.Device)
	if err != nil {
		return nil, fmt.Errorf("reading the size of %s: %w", hvstConfig.Install.Device, err)
	}
	// the same yip document an Elemental 1 install stores as /oem/90_custom.yaml; it also writes the
	// management network's NetworkManager profiles of the live system, which harv-install-e3 carries over
	cos, err := config.ConvertToCOS(hvstConfig)
	if err != nil {
		return nil, err
	}
	plan, err := config.NewElemental3Plan(hvstConfig, cos, config.Elemental3Options{
		BaseDescription: base, DiskSizeBytes: size, TTY: hvstConfig.Install.TTY})
	if err != nil {
		return nil, err
	}
	if err := os.RemoveAll(planDir); err != nil {
		return nil, err
	}
	if err := config.WriteElemental3Plan(planDir, plan); err != nil {
		return nil, err
	}
	return plan, nil
}

// doInstallElemental3 is doInstall for Elemental 3 installer media.
func doInstallElemental3(ctx context.Context, g *gocui.Gui, hvstConfig *config.HarvesterConfig, webhooks RendererWebhooks) error {
	if err := wipeDisksBeforeInstall(ctx, hvstConfig); err != nil {
		return err
	}
	plan, err := prepareElemental3Install(hvstConfig, elemental3PlanDir)
	if err != nil {
		webhooks.Handle(EventInstallFailed)
		printToPanel(g, fmt.Sprintf("Elemental 3 install: %v", err), installPanel)
		return err
	}
	logrus.Infof("Elemental 3 install: kernel command line %q, plan in %s", plan.KernelCmdline, elemental3PlanDir)

	env, err := elemental3Env(hvstConfig, elemental3PlanDir)
	if err != nil {
		return err
	}
	if err := execute(ctx, g, env, elemental3InstallSh); err != nil {
		webhooks.Handle(EventInstallFailed)
		printToPanel(g, fmt.Sprintf(installFailureMessage, defaultLogFilePath), installPanel)
		return err
	}
	webhooks.Handle(EventInstallSuceeded)

	// Enable CTRL-C to stop system from rebooting after installation
	cancellableCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	if err := g.SetKeybinding("", gocui.KeyCtrlC, gocui.ModNone,
		func(g *gocui.Gui, v *gocui.View) error {
			logrus.Info("Auto-reboot cancelled")
			cancel()
			return quit(g, v)
		}); err != nil {
		return err
	}
	if err := execute(cancellableCtx, g, env, "/usr/sbin/cos-installer-shutdown"); err != nil {
		webhooks.Handle(EventInstallFailed)
		return err
	}
	return nil
}
