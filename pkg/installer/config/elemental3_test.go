package config

import (
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	yipSchema "github.com/rancher/yip/pkg/schema"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

var updateGolden = flag.Bool("update-golden", false, "rewrite the golden files of the Elemental 3 install backend")

// the description an Elemental 3 installer medium carries (shape of elemental3ctl's deployment description)
const testMediaDescription = `sourceOS:
  uri: dir:///run/initramfs/live/LiveOS/rootfs
disks:
- target: /dev/sda
  partitions:
  - label: EFI
    role: efi
    fileSystem: vfat
    size: 1024
  - label: SYSTEM
    role: system
    fileSystem: btrfs
    size: 0
firmware:
  entries: []
bootloader:
  name: grub
  kernelCmdline: console=ttyS0
security:
  cryptoPolicy: default
snapshotter:
  name: snapper
`

const gib = uint64(1) << 30

func testJoinConfig() *HarvesterConfig {
	c := NewHarvesterConfig()
	c.ServerURL = "https://cluster-vip.example:443"
	c.Token = "join-token"
	c.OS.Hostname = "node-2"
	c.OS.Password = "$6$salt$hash"
	c.OS.SSHAuthorizedKeys = []string{"ssh-ed25519 AAAAC3Nza-test key@example"}
	c.OS.Modules = []string{"kvm"}
	c.OS.Sysctls = map[string]string{"kernel.printk": "4 4 1 7"}
	c.OS.NTPServers = []string{"0.pool.ntp.example", "1.pool.ntp.example"}
	c.OS.DNSNameservers = []string{"192.0.2.53"}
	c.OS.Environment = map[string]string{"http_proxy": "http://proxy.example:3128"}
	c.OS.SSHD.DisablePasswordAuth = true
	c.Install.Mode = "join"
	c.Install.Device = "/dev/vda"
	c.Install.TTY = "ttyS0"
	c.Install.ManagementInterface = Network{Interfaces: []NetworkInterface{{Name: "ens3"}}, Method: NetworkMethodDHCP}
	c.RuntimeVersion = "v1.36.3+rke2r1"
	c.RancherVersion = "v2.15.0"
	return c
}

// golden renders a plan as text; files whose content depends on the host's CPU count are shown by size class only
func golden(p *Elemental3Plan) string {
	var b strings.Builder
	fmt.Fprintf(&b, "=== kernel command line\n%s\n=== description\n%s=== directories\n", p.KernelCmdline, p.Description)
	for _, d := range p.Directories {
		b.WriteString(d + "\n")
	}
	for _, f := range p.Files {
		fmt.Fprintf(&b, "=== file %s mode %04o owner %q\n", f.Path, f.Mode, f.Owner)
		switch {
		case strings.Contains(f.Path, "reserved-resources"):
			b.WriteString("(kubelet reservations computed from the CPU count; not compared)\n")
		case strings.HasSuffix(f.Path, "/oem/harvester.config"), strings.HasSuffix(f.Path, "/oem/90_custom.yaml"):
			fmt.Fprintf(&b, "(the installer's configuration as YAML, %s)\n", map[bool]string{true: "non-empty", false: "EMPTY"}[len(f.Content) > 0])
		default:
			b.Write(f.Content)
			if len(f.Content) > 0 && f.Content[len(f.Content)-1] != '\n' {
				b.WriteString("\n(no newline at end)\n")
			}
		}
	}
	fmt.Fprintf(&b, "=== hook\n%s", p.Hook)
	return b.String()
}

func checkGolden(t *testing.T, name, got string) {
	t.Helper()
	file := filepath.Join("testdata", "elemental3", name+".golden")
	if *updateGolden {
		require.NoError(t, os.MkdirAll(filepath.Dir(file), 0755))
		require.NoError(t, os.WriteFile(file, []byte(got), 0644))
	}
	want, err := os.ReadFile(file)
	require.NoError(t, err, "golden file missing; run with -update-golden")
	assert.Equal(t, string(want), got)
}

func TestElemental3Plan_JoinSharedDisk(t *testing.T) {
	c := testJoinConfig()
	cos, err := ConvertToCOS(c)
	require.NoError(t, err)
	p, err := NewElemental3Plan(c, cos, Elemental3Options{BaseDescription: []byte(testMediaDescription),
		DiskSizeBytes: 300 * gib, TTY: c.Install.TTY})
	require.NoError(t, err)
	checkGolden(t, "join-shared-disk", golden(p))

	// what a migrated node has, checked directly besides the golden file
	assert.Contains(t, p.KernelCmdline, "enforcing=1")
	assert.Contains(t, p.KernelCmdline, "multipath=off")
	assert.True(t, strings.HasPrefix(p.KernelCmdline, "console=ttyS0 console=tty1 "))
	paths := map[string]Elemental3File{}
	for _, f := range p.Files {
		paths[f.Path] = f
	}
	// RKE2 and rancherd configuration lives on COS_PERSISTENT, behind the /etc/rancher bind
	assert.Contains(t, paths, "/usr/local/.state/etc-rancher.bind/rancherd/config.yaml")
	assert.Contains(t, paths, "/usr/local/.state/etc-rancher.bind/rke2/config.yaml.d/90-harvester-agent.yaml")
	assert.NotContains(t, paths, "/etc/rancher/rancherd/config.yaml")
	// a join node has no bootstrap resources and no server config of its own
	assert.NotContains(t, paths, "/usr/local/.state/etc-rancher.bind/rke2/config.yaml.d/90-harvester-server.yaml")
	assert.Contains(t, string(paths["/usr/local/.state/etc-rancher.bind/rancherd/config.yaml"].Content), "role: agent")
	assert.Contains(t, paths, "/usr/local/.state/etc-rancher.bind/installer/env")
	assert.Contains(t, paths, "/etc/systemd/system/getty@tty1.service.d/90-harvester-console.conf")
	// the console is the service's own process (unconfined_service_t), not agetty's login program (getty_t)
	console := string(paths["/etc/systemd/system/getty@tty1.service.d/90-harvester-console.conf"].Content)
	assert.Contains(t, console, "ExecStart=-/usr/bin/start-installer.sh\n")
	assert.NotContains(t, console, "agetty")
	assert.Contains(t, paths, "/oem/harvester.config")
	assert.Contains(t, paths, "/oem/90_custom.yaml")
	assert.Equal(t, uint32(0600), paths["/root/.ssh/authorized_keys"].Mode)
	assert.Contains(t, string(p.Hook), "enable_unit 'rancherd.service'")
	// sshd is enabled (the Elemental 3 base OS ships it disabled), root with keys only as on a migrated node
	assert.Contains(t, string(p.Hook), "enable_unit 'sshd.service'")
	assert.Equal(t, "PermitRootLogin prohibit-password\n", string(paths["/etc/ssh/sshd_config.d/10-harvester.conf"].Content))
	// time: chrony, the base OS's NTP service, with the configuration's servers; no timesyncd units, whose
	// systemd-time-wait-sync would block rancherd for ever (chronyd stops systemd-timesyncd)
	assert.Contains(t, string(p.Hook), "enable_unit 'chronyd.service'")
	assert.Contains(t, string(p.Hook), "enable_unit 'chrony-wait.service'")
	assert.NotContains(t, string(p.Hook), "timesyncd")
	assert.NotContains(t, string(p.Hook), "time-wait-sync")
	assert.NotContains(t, paths, "/etc/systemd/timesyncd.conf.d/90-harvester.conf")
	assert.Contains(t, string(paths["/etc/chrony.d/90-harvester.conf"].Content), "\nserver ")
	assert.Contains(t, string(p.Hook), "| chpasswd ${R:+-R \"$R\"} -e\n")
	assert.Contains(t, string(p.Hook), "PasswordAuthentication no")
	// SELinux: the persistent state is labelled once by the paths it is mounted at, before rancherd and RKE2 run
	relabel := string(paths["/etc/systemd/system/harvester-relabel-persistent.service"].Content)
	assert.Contains(t, string(p.Hook), "enable_unit 'harvester-relabel-persistent.service'")
	assert.Contains(t, relabel, "\nExecStart=/usr/sbin/restorecon -R -F -x -i "+strings.Join(Elemental3PersistentBinds, " ")+"\n")
	assert.Contains(t, relabel, "\nExecStart=-/usr/sbin/restorecon -F -i /usr/local /usr/local/.state /var/lib/harvester/defaultdisk\n")
	assert.Contains(t, relabel, "\nBefore=sysinit.target rancherd.service rke2-server.service rke2-agent.service rancher-system-agent.service")
	assert.Contains(t, relabel, "\nConditionPathExists=!/var/lib/harvester/.persistent-relabel-done\n")
	assert.Contains(t, relabel, "\nWantedBy=sysinit.target\n")
	assert.NotContains(t, relabel, "/usr/local/.state/", "labelled by the mount paths, not below /usr/local/.state")
}

func TestElemental3Plan_CreateSeparateDataDisk(t *testing.T) {
	c := testJoinConfig()
	c.ServerURL, c.Install.Mode, c.DataDisk = "", "create", "/dev/vdb"
	// ConvertToCOS renders rancherd-22-addons.yaml for a create, a file the build generates; the stage is built by
	// hand here with what initRancherdStage writes for a create
	cos := &yipSchema.YipConfig{Name: "Harvester Configuration", Stages: map[string][]yipSchema.Stage{
		"rootfs": {{Name: "Rootfs layout overwrite", If: `[ ! -f "/run/cos/recovery_mode" ]`}},
		"initramfs": {{
			Hostname: "node-1",
			Users:    map[string]yipSchema.User{"rancher": {PasswordHash: "plain-password"}},
			Files: []yipSchema.File{
				{Path: "/etc/rancher/rancherd/config.yaml", Content: "role: cluster-init\n", Permissions: 0600},
				{Path: "/etc/rancher/rancherd/config.yaml.d/12-monitoring-dashboard.yaml",
					Content: "json: {{ `{{ .Values.x }}` }}\n", Permissions: 0600},
				{Path: "/etc/rancher/rke2/config.yaml.d/90-harvester-server.yaml", Content: "cni: multus,canal\n", Permissions: 0600},
				{Path: "/etc/multipath/conf.d/99-longhorn.conf", Encoding: "base64", Content: "YmxhY2tsaXN0IHt9", Permissions: 0644},
			},
			Directories: []yipSchema.Directory{{Path: "/etc/rancher/rke2/config.yaml.d", Permissions: 0600}},
			Commands:    []string{"modprobe kvm", "rm -f /var/lib/kubelet/cpu_manager_state"},
		}},
		"network": {{Hostname: "node-1", SSHKeys: map[string][]string{"rancher": nil}}},
	}}
	p, err := NewElemental3Plan(c, cos, Elemental3Options{BaseDescription: []byte(testMediaDescription), DiskSizeBytes: 300 * gib})
	require.NoError(t, err)
	checkGolden(t, "create-separate-data-disk", golden(p))
	assert.True(t, strings.HasPrefix(p.KernelCmdline, "console=tty1 "))
	// the separate data disk is formatted whole by harv-install-e3 and mounted by the unit, as on Elemental 1
	assert.NotContains(t, string(p.Description), "HARV_LH_DEFAULT")
	assert.Contains(t, string(p.Hook), "enable_unit 'var-lib-harvester-defaultdisk.mount'")
	assert.Contains(t, string(p.Hook), "echo 'root:plain-password' | chpasswd ${R:+-R \"$R\"}\n")
}

func TestElemental3Plan_CreateSharedDiskLayout(t *testing.T) {
	c := testJoinConfig()
	c.ServerURL, c.Install.Mode = "", "create"
	cos := &yipSchema.YipConfig{Stages: map[string][]yipSchema.Stage{"initramfs": {{Hostname: "node-1"}}}}
	p, err := NewElemental3Plan(c, cos, Elemental3Options{BaseDescription: []byte(testMediaDescription), DiskSizeBytes: 500 * gib})
	require.NoError(t, err)
	d := string(p.Description)
	// EFI 1 GiB, SYSTEM 22 GiB, COS_PERSISTENT 150 GiB (the installer's default), HARV_LH_DEFAULT the rest
	assert.Contains(t, d, "size: 1024")
	assert.Contains(t, d, fmt.Sprintf("size: %d", Elemental3SystemSizeMiB))
	assert.Contains(t, d, "size: 153600")
	assert.Equal(t, 4, strings.Count(d, "label:"))
	assert.Contains(t, d, "sourceOS:")
	assert.Contains(t, d, "target: /dev/vda")
	assert.NotContains(t, d, "/dev/sda")
	assert.Contains(t, d, "path: /oem")
	assert.NotContains(t, d, "path: /opt")
	assert.NotContains(t, d, "path: /usr/local")
}

func TestElemental3Plan_Refusals(t *testing.T) {
	base := Elemental3Options{BaseDescription: []byte(testMediaDescription), DiskSizeBytes: 300 * gib}
	stage := func(st yipSchema.Stage) *yipSchema.YipConfig {
		return &yipSchema.YipConfig{Stages: map[string][]yipSchema.Stage{"initramfs": {st}}}
	}
	cases := []struct {
		name string
		mod  func(c *HarvesterConfig)
		cos  *yipSchema.YipConfig
		opts *Elemental3Options
		want string
	}{
		{"mbr", func(c *HarvesterConfig) { c.Install.ForceMBR = true }, stage(yipSchema.Stage{}), nil, "GPT"},
		{"install-only mode", func(c *HarvesterConfig) { c.Install.Mode = ModeInstall }, stage(yipSchema.Stage{}), nil, "configure later"},
		{"raw image", func(c *HarvesterConfig) { c.Install.RawDiskImagePath = "/x.raw" }, stage(yipSchema.Stage{}), nil, "streaming"},
		{"remote keys", nil, &yipSchema.YipConfig{Stages: map[string][]yipSchema.Stage{"network": {{
			SSHKeys: map[string][]string{"rancher": {"github:someone"}}}}}}, nil, "fetches such keys"},
		{"unknown stage", nil, &yipSchema.YipConfig{Stages: map[string][]yipSchema.Stage{"boot": {{}}}}, nil, "no Elemental 3 counterpart"},
		{"conditional", nil, stage(yipSchema.Stage{If: "true"}), nil, "conditional"},
		{"systemctl start", nil, stage(yipSchema.Stage{Systemctl: yipSchema.Systemctl{Start: []string{"x"}}}), nil, "start"},
		{"dns", nil, stage(yipSchema.Stage{Dns: yipSchema.DNS{Nameservers: []string{"192.0.2.1"}}}), nil, "without an Elemental 3 translation"},
		{"other user", nil, stage(yipSchema.Stage{Users: map[string]yipSchema.User{"bob": {}}}), nil, "user \"bob\""},
		{"user groups", nil, stage(yipSchema.Stage{Users: map[string]yipSchema.User{"rancher": {Groups: []string{"wheel"}}}}), nil, "only the password"},
		{"yip system data", nil, stage(yipSchema.Stage{Files: []yipSchema.File{{Path: "/etc/x", Content: "{{ .Values.node.hostname }}"}}}), nil, "system data"},
		{"file owner", nil, stage(yipSchema.Stage{Files: []yipSchema.File{{Path: "/etc/x", Owner: 1000}}}), nil, "owner"},
		{"bad encoding", nil, stage(yipSchema.Stage{Files: []yipSchema.File{{Path: "/etc/x", Encoding: "gz+b64"}}}), nil, "encoding"},
		{"no media description", nil, stage(yipSchema.Stage{}), &Elemental3Options{DiskSizeBytes: 300 * gib}, "sourceOS"},
		{"small disk", nil, stage(yipSchema.Stage{}), &Elemental3Options{BaseDescription: []byte(testMediaDescription), DiskSizeBytes: 160 * gib}, "too small"},
		{"persistent leaves no room", func(c *HarvesterConfig) { c.Install.PersistentPartitionSize = "228Gi" }, stage(yipSchema.Stage{}),
			&Elemental3Options{BaseDescription: []byte(testMediaDescription), DiskSizeBytes: 250 * gib}, "too large"},
		{"chroot stage other condition", nil, &yipSchema.YipConfig{Stages: map[string][]yipSchema.Stage{"after-install-chroot": {{
			If: "false", Commands: []string{"true"}}}}}, nil, "only commands"},
		{"chroot stage with files", nil, &yipSchema.YipConfig{Stages: map[string][]yipSchema.Stage{"after-install-chroot": {{
			Files: []yipSchema.File{{Path: "/x"}}}}}}, nil, "only commands"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := testJoinConfig()
			c.ServerURL, c.Install.Mode = "", "create"
			if tc.mod != nil {
				tc.mod(c)
			}
			opts := base
			if tc.opts != nil {
				opts = *tc.opts
			}
			_, err := NewElemental3Plan(c, tc.cos, opts)
			require.Error(t, err)
			assert.Contains(t, err.Error(), tc.want)
		})
	}
}

func TestElemental3OverlayPath(t *testing.T) {
	for in, want := range map[string]string{
		"/etc/rancher":                           "/usr/local/.state/etc-rancher.bind",
		"/etc/rancher/rke2/config.yaml.d/a":      "/usr/local/.state/etc-rancher.bind/rke2/config.yaml.d/a",
		"/etc/rancherd-not-a-bind":               "/etc/rancherd-not-a-bind",
		"/var/lib/rancher/agent/images/x.tar":    "/usr/local/.state/var-lib-rancher.bind/agent/images/x.tar",
		"/opt/cni/bin":                           "/usr/local/.state/opt.bind/cni/bin",
		"/etc/NetworkManager/system-connections": "/etc/NetworkManager/system-connections",
		"/oem/harvester.config":                  "/oem/harvester.config",
		"/etc/../etc/iscsi/iscsid.conf":          "/usr/local/.state/etc-iscsi.bind/iscsid.conf",
	} {
		assert.Equal(t, want, Elemental3OverlayPath(in), in)
	}
}

func TestElemental3Cmdline(t *testing.T) {
	c := testJoinConfig()
	c.OS.ExternalStorage.Enabled = true
	c.OS.AdditionalKernelArguments = " rd.iscsi.firmware=1 "
	got := elemental3Cmdline(c, "tty1")
	assert.NotContains(t, got, "multipath=off")
	assert.True(t, strings.HasPrefix(got, "console=tty1 enforcing=1"))
	assert.True(t, strings.HasSuffix(got, " systemd.crash_shell=0 rd.iscsi.firmware=1"))
}

func TestElemental3HookQuoting(t *testing.T) {
	c := testJoinConfig()
	c.ServerURL, c.Install.Mode = "", "create"
	cos := &yipSchema.YipConfig{Stages: map[string][]yipSchema.Stage{"initramfs": {{
		Users: map[string]yipSchema.User{"rancher": {PasswordHash: "it's"}}}}}}
	p, err := NewElemental3Plan(c, cos, Elemental3Options{BaseDescription: []byte(testMediaDescription), DiskSizeBytes: 300 * gib})
	require.NoError(t, err)
	assert.Contains(t, string(p.Hook), `echo 'root:it'"'"'s' | chpasswd ${R:+-R "$R"}`+"\n")
}

func TestWriteElemental3Plan(t *testing.T) {
	p := &Elemental3Plan{Description: []byte("d\n"), Hook: []byte("#!/bin/sh\n"), Directories: []string{"/usr/local/.state/opt.bind"},
		Files: []Elemental3File{{Path: "/oem/harvester.config", Content: []byte("x"), Mode: 0600},
			{Path: "/etc/harvester/boot-commands.sh", Content: []byte("y"), Mode: 0700}}}
	dir := t.TempDir()
	require.NoError(t, WriteElemental3Plan(dir, p))
	for name, mode := range map[string]os.FileMode{"install.yaml": 0600, "hook.sh": 0700,
		"overlay/oem/harvester.config": 0600, "overlay/etc/harvester/boot-commands.sh": 0700} {
		st, err := os.Stat(filepath.Join(dir, name))
		require.NoError(t, err, name)
		assert.Equal(t, mode, st.Mode().Perm(), name)
	}
	st, err := os.Stat(filepath.Join(dir, "overlay/usr/local/.state/opt.bind"))
	require.NoError(t, err)
	assert.True(t, st.IsDir())
}

func TestElemental3HookOwners(t *testing.T) {
	c := testJoinConfig()
	c.ServerURL, c.Install.Mode = "", "create"
	cos := &yipSchema.YipConfig{Stages: map[string][]yipSchema.Stage{"initramfs": {{
		Files: []yipSchema.File{{Path: "/home/x/.config", Content: "a", OwnerString: "x:users"}}}}}}
	p, err := NewElemental3Plan(c, cos, Elemental3Options{BaseDescription: []byte(testMediaDescription), DiskSizeBytes: 300 * gib})
	require.NoError(t, err)
	assert.Contains(t, string(p.Hook), `chown 'x:users' "$R"'/home/x/.config'`+"\n")
}

// TestElemental3HookRuns runs the generated hook in a scratch root: the paths of the hook are rewritten to the root,
// systemctl is a stub. It checks the fstab lines, the bind directories and the two ways a unit is enabled.
func TestElemental3HookRuns(t *testing.T) {
	if _, err := exec.LookPath("sh"); err != nil {
		t.Skip("no sh")
	}
	c := testJoinConfig()
	cos, err := ConvertToCOS(c)
	require.NoError(t, err)
	p, err := NewElemental3Plan(c, cos, Elemental3Options{BaseDescription: []byte(testMediaDescription), DiskSizeBytes: 300 * gib})
	require.NoError(t, err)

	root := t.TempDir()
	bin := filepath.Join(root, "bin")
	require.NoError(t, os.MkdirAll(bin, 0755))
	require.NoError(t, os.MkdirAll(filepath.Join(root, "etc/systemd/system"), 0755))
	require.NoError(t, os.MkdirAll(filepath.Join(root, "usr/lib/systemd/system"), 0755))
	require.NoError(t, os.WriteFile(filepath.Join(root, "etc/fstab"), []byte("LABEL=SYSTEM / btrfs ro 0 0\n"), 0644))
	for _, u := range []string{"chronyd.service", "chrony-wait.service"} {
		require.NoError(t, os.WriteFile(filepath.Join(root, "usr/lib/systemd/system", u), nil, 0644))
	}
	for _, u := range []string{"var-lib-harvester-defaultdisk.mount", "harvester-boot-commands.service"} {
		require.NoError(t, os.WriteFile(filepath.Join(root, "etc/systemd/system", u), nil, 0644))
	}
	for name, body := range map[string]string{
		"systemctl": "echo \"systemctl $*\" >> " + root + "/calls\n",
		"chpasswd":  "echo \"chpasswd $*\" >> " + root + "/calls; cat >> " + root + "/chpasswd\n",
	} {
		require.NoError(t, os.WriteFile(filepath.Join(bin, name), []byte("#!/bin/sh\n"+body), 0755)) //nolint:gosec // test stubs are executables
	}
	// the after-install-chroot commands run as they are inside the new system; not part of this run
	hook := string(p.Hook)
	hook = hook[:strings.Index(hook, "\n# after-install-chroot")] + "\n"
	script := filepath.Join(root, "hook.sh")
	require.NoError(t, os.WriteFile(script, []byte(hook), 0755)) //nolint:gosec // the hook is an executable
	env := []string{"PATH=" + bin + ":/usr/bin:/bin", "HARVESTER_HOOK_ROOT=" + root}
	cmd := exec.Command("sh", script)
	cmd.Env = env
	out, err := cmd.CombinedOutput()
	require.NoError(t, err, string(out))

	fstab, err := os.ReadFile(filepath.Join(root, "etc/fstab"))
	require.NoError(t, err)
	assert.Equal(t, 1+len(Elemental3PersistentBinds), strings.Count(string(fstab), "\n"), string(fstab))
	assert.Contains(t, string(fstab), "/usr/local/.state/var-lib-rancher.bind /var/lib/rancher none bind,x-systemd.requires-mounts-for=/usr/local 0 0\n")
	calls, err := os.ReadFile(filepath.Join(root, "calls"))
	require.NoError(t, err)
	assert.Contains(t, string(calls), "systemctl --root="+root+" enable chronyd.service\n")
	assert.Contains(t, string(calls), "systemctl --root="+root+" enable chrony-wait.service\n")
	assert.Contains(t, string(calls), "systemctl --root="+root+" enable var-lib-harvester-defaultdisk.mount\n")
	assert.NotContains(t, string(calls), "rancherd")
	link, err := os.Readlink(filepath.Join(root, "etc/systemd/system/multi-user.target.wants/rancherd.service"))
	require.NoError(t, err)
	assert.Equal(t, "/usr/lib/systemd/system/rancherd.service", link)
	pw, err := os.ReadFile(filepath.Join(root, "chpasswd"))
	require.NoError(t, err)
	assert.Equal(t, "root:$6$salt$hash\n", string(pw))
	assert.Contains(t, string(calls), "chpasswd -R "+root+" -e\n")
	_, err = os.Stat(filepath.Join(root, "usr/local/.state/opt.bind"))
	assert.NoError(t, err)

	// a second run (elemental3ctl retried) adds no line
	cmd = exec.Command("sh", script)
	cmd.Env = env
	out, err = cmd.CombinedOutput()
	require.NoError(t, err, string(out))
	fstab2, _ := os.ReadFile(filepath.Join(root, "etc/fstab"))
	assert.Equal(t, string(fstab), string(fstab2))
}
