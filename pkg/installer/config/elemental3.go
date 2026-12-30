package config

// Install backend for an Elemental 3 operating system ("route F").
//
// On Elemental 1 the installer hands a yip document (the result of ConvertToCOS) to `elemental install`, which stores
// it as /oem/90_custom.yaml; yip applies it again on every boot. An Elemental 3 system has no yip runner, so this file
// turns the same yip document into what an Elemental 3 install takes:
//
//   - a deployment description for `elemental3ctl install --description` (the installer media's own description with
//     Harvester's disk layout and kernel command line),
//   - an overlay tree for `--overlay` (files the yip stages would write, placed where they survive: paths below a
//     persistent bind go to the bind's directory on COS_PERSISTENT),
//   - a configuration hook for `--config`, which the tool runs inside the installed system (units to enable, the
//     password, the persistent binds in fstab, the after-install-chroot commands).
//
// The layout is the one `elemental3ctl migrate` gives a Harvester node that comes from Elemental 1 (package/upgrade/
// elemental3/migrate.yaml on the migration branch): EFI and SYSTEM (btrfs, /oem a read-write volume), COS_PERSISTENT
// mounted at /usr/local with elemental-toolkit's persistent binds, HARV_LH_DEFAULT at /var/lib/harvester/defaultdisk.
// A fresh node and a migrated node then look the same to Harvester's upgrade and to the migration code.
//
// Every field of a yip stage is either translated or refused: nothing the installer asks for is dropped silently.

import (
	"bytes"
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
	"text/template"

	yipSchema "github.com/rancher/yip/pkg/schema"
	"gopkg.in/yaml.v3"
)

const (
	// Elemental3InstallDescription is where Elemental 3 installer media keep their deployment description.
	Elemental3InstallDescription = "/run/initramfs/live/Install/install.yaml"

	// Elemental3EFISizeMiB is the EFI partition size, as the migration makes it (migrate.yaml espSizeMiB default).
	Elemental3EFISizeMiB = 1024
	// Elemental3SystemSizeMiB is the size of the SYSTEM partition: the size a migrated node's SYSTEM partition has
	// after the migration's cleanup (7 GiB from COS_RECOVERY plus the 15 GiB of COS_STATE).
	Elemental3SystemSizeMiB = 7168 + DefaultCosStateSizeMiB

	// Elemental3PersistentMountPoint and Elemental3PersistentStateDir: elemental-toolkit's persistent state.
	Elemental3PersistentMountPoint = "/usr/local"
	Elemental3PersistentStateDir   = Elemental3PersistentMountPoint + "/.state"

	// Elemental3DataMountPoint is where Longhorn's default disk is mounted.
	Elemental3DataMountPoint = "/var/lib/harvester/defaultdisk"

	elemental3BootCommandsScript = "/etc/harvester/boot-commands.sh"
	elemental3BootCommandsUnit   = "harvester-boot-commands.service"
	elemental3DataMountUnit      = "var-lib-harvester-defaultdisk.mount"
	elemental3RelabelUnit        = "harvester-relabel-persistent.service"
	elemental3RelabelDone        = "/var/lib/harvester/.persistent-relabel-done"
	elemental3HarvesterConfig    = "/oem/harvester.config"
	elemental3CustomConfig       = "/oem/90_custom.yaml"
)

// Elemental3PersistentBinds are the paths a migrated node binds from COS_PERSISTENT (migrate.yaml persistentBinds).
var Elemental3PersistentBinds = []string{
	"/etc/rancher", "/etc/cni", "/etc/iscsi", "/etc/nvme", "/opt", "/var/lib/rancher", "/var/lib/kubelet",
	"/var/lib/cni", "/var/lib/longhorn", "/var/lib/third-party",
}

// Elemental3KernelArgs is the kernel command line of a migrated node (migrate.yaml cmdline), without the console.
var Elemental3KernelArgs = []string{
	"enforcing=1", "audit=1", "net.ifnames=1", multipathOffArg, "intel_iommu=on", "amd_iommu=on", "iommu=pt",
	"rd.emergency=reboot", "rd.shell=0", "panic=10", "systemd.crash_reboot", "systemd.crash_shell=0",
}

const multipathOffArg = "multipath=off"

// cosNotRecoveryMode is the condition of the installer's after-install-chroot stage (cos-after-install-chroot.yaml).
const cosNotRecoveryMode = `[ ! -f "/run/cos/recovery_mode" ]`

// Elemental3File is one file of the overlay tree.
type Elemental3File struct {
	Path    string
	Content []byte
	Mode    uint32
	Owner   string // empty: root
}

// Elemental3Plan is everything an Elemental 3 install of one Harvester node needs from the installer.
type Elemental3Plan struct {
	// Description is the deployment description for `elemental3ctl install --description`.
	Description []byte
	// Files and Directories make the overlay tree for `elemental3ctl install --overlay`.
	Files       []Elemental3File
	Directories []string
	// Hook is the configuration script for `elemental3ctl install --config`.
	Hook []byte
	// KernelCmdline is the command line the description carries (also for logs).
	KernelCmdline string
}

// Elemental3Options are the facts of the installing machine the plan depends on.
type Elemental3Options struct {
	// BaseDescription is the installer media's deployment description (Elemental3InstallDescription).
	BaseDescription []byte
	// DiskSizeBytes is the size of the installation disk.
	DiskSizeBytes uint64
	// TTY is the console the installer runs on (empty or tty1: only tty1 on the kernel command line).
	TTY string
}

// Elemental3Supported refuses the installer settings an Elemental 3 install does not cover (yet).
func Elemental3Supported(c *HarvesterConfig) error {
	var errs []error
	if c.Install.ForceMBR {
		errs = append(errs, errors.New("forceMbr: Elemental 3 installs on GPT disks only"))
	}
	if c.Install.Mode == ModeInstall {
		errs = append(errs, errors.New("install mode \"install\" (configure later) is not supported on Elemental 3 yet: "+
			"the later configuration step applies yip documents"))
	}
	if c.Install.RawDiskImagePath != "" {
		errs = append(errs, errors.New("rawDiskImagePath: streaming a disk image is not supported on Elemental 3"))
	}
	return errors.Join(errs...)
}

// NewElemental3Plan builds the plan from the Harvester configuration and the yip document ConvertToCOS made of it.
func NewElemental3Plan(c *HarvesterConfig, cos *yipSchema.YipConfig, opts Elemental3Options) (*Elemental3Plan, error) {
	if err := Elemental3Supported(c); err != nil {
		return nil, err
	}
	p := &Elemental3Plan{KernelCmdline: elemental3Cmdline(c, opts.TTY)}

	desc, err := elemental3Description(c, opts, p.KernelCmdline)
	if err != nil {
		return nil, err
	}
	p.Description = desc

	t := newElemental3Translation()
	for _, name := range sortedStageNames(cos) {
		for i, st := range cos.Stages[name] {
			if err := t.stage(name, st); err != nil {
				return nil, fmt.Errorf("yip stage %q #%d: %w", name, i, err)
			}
		}
	}

	// The configuration files Harvester keeps in /oem, as on an Elemental 1 node and a migrated node.
	hc, err := yaml.Marshal(c)
	if err != nil {
		return nil, err
	}
	t.file(elemental3HarvesterConfig, hc, 0600, "")
	cy, err := yaml.Marshal(cos)
	if err != nil {
		return nil, err
	}
	t.file(elemental3CustomConfig, cy, 0600, "")

	if c.ShouldMountDataPartition() {
		t.dirs[Elemental3DataMountPoint] = true
		t.file("/etc/systemd/system/"+elemental3DataMountUnit, []byte(elemental3DataMountUnitText), 0644, "")
		t.enable = append(t.enable, elemental3DataMountUnit)
	}
	// rancherd bootstraps the node (create and join); the Elemental 1 image enables it with a yip stage.
	if c.Install.Mode != ModeInstall {
		t.enable = append(t.enable, "rancherd.service")
	}
	// SSH: the Elemental 1 image enables sshd; the Elemental 3 base OS ships it disabled. Root logs in with keys only,
	// as on a migrated node (migrate-hook.sh writes the same drop-in).
	t.file("/etc/ssh/sshd_config.d/10-harvester.conf", []byte("PermitRootLogin prohibit-password\n"), 0644, "")
	t.enable = append(t.enable, "sshd.service")
	// Harvester's console (harvester-installer in dashboard mode) on the first virtual console, which the Elemental 1
	// image sets up on every boot (system/oem/91_installer.yaml, setup-installer.sh)
	t.file("/etc/rancher/installer/env", []byte(elemental3ConsoleEnv), 0644, "")
	t.file("/etc/systemd/system/getty@tty1.service.d/90-harvester-console.conf", []byte(elemental3ConsoleDropIn), 0644, "")
	// SELinux: the overlay writes the persistent state below /usr/local/.state, so it is labelled for that path
	// (usr_t), not for the paths it is mounted at (L82 checklist E9). Label it once by those paths, at the first boot,
	// before rancherd and RKE2 write into it, as the migration's relabel unit does on a migrated node.
	t.file("/etc/systemd/system/"+elemental3RelabelUnit, []byte(elemental3RelabelUnitText()), 0644, "")
	t.enable = append(t.enable, elemental3RelabelUnit)
	if len(t.bootCommands) > 0 {
		t.file(elemental3BootCommandsScript, []byte(bootCommandsScript(t.bootCommands)), 0700, "")
		t.file("/etc/systemd/system/"+elemental3BootCommandsUnit, []byte(elemental3BootCommandsUnitText), 0644, "")
		t.enable = append(t.enable, elemental3BootCommandsUnit)
	}

	p.Files, p.Directories = t.result()
	p.Hook = []byte(t.hook())
	return p, nil
}

func sortedStageNames(cos *yipSchema.YipConfig) []string {
	names := make([]string, 0, len(cos.Stages))
	for n := range cos.Stages {
		names = append(names, n)
	}
	// the order yip runs them in on Elemental 1; unknown names are refused in stage()
	rank := map[string]int{"rootfs": 0, "initramfs": 1, "network": 2, "after-install-chroot": 3}
	sort.Slice(names, func(i, j int) bool {
		ri, iok := rank[names[i]]
		rj, jok := rank[names[j]]
		if iok != jok {
			return iok
		}
		if ri != rj {
			return ri < rj
		}
		return names[i] < names[j]
	})
	return names
}

// elemental3Cmdline is the kernel command line: the console, a migrated node's arguments, the operator's.
func elemental3Cmdline(c *HarvesterConfig, tty string) string {
	args := []string{}
	if tty != "" && tty != "tty1" && tty != "console" {
		args = append(args, "console="+tty)
	}
	args = append(args, "console=tty1")
	for _, a := range Elemental3KernelArgs {
		if a == multipathOffArg && c.OS.ExternalStorage.Enabled {
			continue
		}
		args = append(args, a)
	}
	if extra := strings.TrimSpace(c.OS.AdditionalKernelArguments); extra != "" {
		args = append(args, extra)
	}
	return strings.Join(args, " ")
}

// elemental3Description takes the media's description and replaces the disk layout and the kernel command line.
func elemental3Description(c *HarvesterConfig, opts Elemental3Options, cmdline string) ([]byte, error) {
	base := map[string]interface{}{}
	if len(bytes.TrimSpace(opts.BaseDescription)) > 0 {
		if err := yaml.Unmarshal(opts.BaseDescription, &base); err != nil {
			return nil, fmt.Errorf("reading the installer media's description: %w", err)
		}
	}
	if _, ok := base["sourceOS"]; !ok {
		return nil, errors.New("the installer media's description has no sourceOS")
	}
	if c.Install.Device == "" {
		return nil, errors.New("no installation device")
	}

	parts := []map[string]interface{}{
		{"label": "EFI", "role": "efi", "fileSystem": "vfat", "size": Elemental3EFISizeMiB, "mountPoint": "/boot",
			"mountOpts": []string{"defaults", "x-systemd.automount"}},
		{"label": "SYSTEM", "role": "system", "fileSystem": "btrfs", "size": Elemental3SystemSizeMiB, "mountPoint": "/",
			"mountOpts": []string{"ro=vfs"}, "rwVolumes": elemental3RWVolumes()},
	}
	persistent := map[string]interface{}{"label": "COS_PERSISTENT", "role": "generic", "fileSystem": "ext4",
		"mountPoint": Elemental3PersistentMountPoint, "mountOpts": []string{"defaults", "x-initrd.mount"}}
	if c.ShouldCreateDataPartitionOnOsDisk() {
		size, err := elemental3PersistentSizeMiB(c, opts.DiskSizeBytes)
		if err != nil {
			return nil, err
		}
		persistent["size"] = size
		parts = append(parts, persistent,
			// mounted by var-lib-harvester-defaultdisk.mount, as on a migrated node
			map[string]interface{}{"label": "HARV_LH_DEFAULT", "role": "generic", "fileSystem": "ext4", "size": 0})
	} else {
		persistent["size"] = 0
		parts = append(parts, persistent)
	}
	base["disks"] = []map[string]interface{}{{"target": c.Install.Device, "partitions": parts}}

	boot, _ := base["bootloader"].(map[string]interface{})
	if boot == nil {
		boot = map[string]interface{}{}
	}
	if _, ok := boot["name"]; !ok {
		boot["name"] = "grub"
	}
	boot["kernelCmdline"] = cmdline
	base["bootloader"] = boot

	var out bytes.Buffer
	out.WriteString("# Written by harvester-installer: the installer media's description with Harvester's disk layout\n")
	enc := yaml.NewEncoder(&out)
	enc.SetIndent(2)
	if err := enc.Encode(base); err != nil {
		return nil, err
	}
	if err := enc.Close(); err != nil {
		return nil, err
	}
	return out.Bytes(), nil
}

func elemental3PersistentSizeMiB(c *HarvesterConfig, diskSizeBytes uint64) (uint64, error) {
	if diskSizeBytes == 0 {
		return 0, errors.New("the installation disk's size is unknown")
	}
	ps := c.Install.PersistentPartitionSize
	if ps == "" {
		ps = fmt.Sprintf("%dGi", PersistentSizeMinGiB)
	}
	size, err := calcCosPersistentPartSize(diskSizeBytes>>30, ps, c.SkipChecks)
	if err != nil {
		return 0, err
	}
	need := uint64(Elemental3EFISizeMiB+Elemental3SystemSizeMiB) + size
	if need >= diskSizeBytes>>20 {
		return 0, fmt.Errorf("the disk has %d MiB, EFI, SYSTEM and COS_PERSISTENT need %d MiB and Longhorn's default disk more",
			diskSizeBytes>>20, need)
	}
	return size, nil
}

// elemental3RWVolumes are the read-write volumes of SYSTEM on a migrated node: Elemental 3's defaults without the
// paths COS_PERSISTENT provides (/opt, /usr/local), plus /oem.
func elemental3RWVolumes() []map[string]interface{} {
	return []map[string]interface{}{
		{"path": "/var", "noCopyOnWrite": true, "mountOpts": []string{"x-initrd.mount"}},
		{"path": "/root", "mountOpts": []string{"x-initrd.mount"}},
		{"path": "/etc", "snapshotted": true, "mountOpts": []string{"x-initrd.mount"}},
		{"path": "/srv", "mountOpts": []string{"x-initrd.mount"}},
		{"path": "/home", "mountOpts": []string{"x-initrd.mount"}},
		{"path": "/oem"},
	}
}

// Elemental3BindName is elemental-toolkit's name of a path's persistent directory: /var/lib/x -> var-lib-x.bind.
func Elemental3BindName(p string) string {
	return strings.ReplaceAll(strings.TrimPrefix(p, "/"), "/", "-") + ".bind"
}

// Elemental3OverlayPath is where a file of the running system has to be written in the overlay tree: below a
// persistent bind it lives in the bind's directory on COS_PERSISTENT, which the bind mount shows at boot.
func Elemental3OverlayPath(p string) string {
	p = path.Clean(p)
	for _, b := range Elemental3PersistentBinds {
		if p == b || strings.HasPrefix(p, b+"/") {
			return path.Join(Elemental3PersistentStateDir, Elemental3BindName(b), strings.TrimPrefix(p, b))
		}
	}
	return p
}

type elemental3Translation struct {
	files        map[string]Elemental3File
	dirs         map[string]bool
	enable       []string
	disable      []string
	mask         []string
	bootCommands []string
	chroot       []string
	sysctl       map[string]string
	environment  map[string]string
	timesyncd    map[string]string
	keys         []string
	password     string
	hostname     string
}

func newElemental3Translation() *elemental3Translation {
	return &elemental3Translation{files: map[string]Elemental3File{}, dirs: map[string]bool{},
		sysctl: map[string]string{}, environment: map[string]string{}, timesyncd: map[string]string{}}
}

func (t *elemental3Translation) file(p string, content []byte, mode uint32, owner string) {
	op := Elemental3OverlayPath(p)
	t.files[op] = Elemental3File{Path: op, Content: content, Mode: mode, Owner: owner}
}

// yipTemplate renders a value the way yip does before it applies it (file contents and commands are Go templates;
// Harvester escapes literal mustaches for that reason). A template that needs yip's system data is refused.
func yipTemplate(s string) (string, error) {
	if !strings.Contains(s, "{{") {
		return s, nil
	}
	tpl, err := template.New("yip").Option("missingkey=error").Parse(s)
	if err != nil {
		return "", err
	}
	var b bytes.Buffer
	if err := tpl.Execute(&b, nil); err != nil {
		return "", fmt.Errorf("the value uses yip's system data, which an Elemental 3 install does not have: %w", err)
	}
	return b.String(), nil
}

func (t *elemental3Translation) stage(name string, st yipSchema.Stage) error {
	switch name {
	case "rootfs":
		// elemental-toolkit's layout: replaced by the description and the persistent binds
		return nil
	case "initramfs", "network":
	case "after-install-chroot":
		for _, c := range st.Commands {
			r, err := yipTemplate(c)
			if err != nil {
				return err
			}
			t.chroot = append(t.chroot, r)
		}
		st.Commands = nil
		st.Name = ""
		// the installer's own condition "not in recovery mode" always holds during an install
		if st.If == cosNotRecoveryMode {
			st.If = ""
		}
		if !reflect.DeepEqual(st, yipSchema.Stage{}) {
			return errors.New("after-install-chroot: only commands are translated")
		}
		return nil
	default:
		return fmt.Errorf("stage %q has no Elemental 3 counterpart", name)
	}
	if st.If != "" {
		return fmt.Errorf("conditional stages (if: %q) are not translated", st.If)
	}

	for _, d := range st.Directories {
		t.dirs[Elemental3OverlayPath(d.Path)] = true
		if d.Owner != 0 || d.Group != 0 {
			return fmt.Errorf("directory %s: owner %d:%d is not translated", d.Path, d.Owner, d.Group)
		}
	}
	for _, f := range st.Files {
		content := f.Content
		if f.Encoding != "" {
			if f.Encoding != "base64" && f.Encoding != "b64" {
				return fmt.Errorf("file %s: encoding %q is not translated", f.Path, f.Encoding)
			}
			raw, err := base64.StdEncoding.DecodeString(f.Content)
			if err != nil {
				return fmt.Errorf("file %s: %w", f.Path, err)
			}
			content = string(raw)
		}
		r, err := yipTemplate(content)
		if err != nil {
			return fmt.Errorf("file %s: %w", f.Path, err)
		}
		if f.Owner != 0 || f.Group != 0 {
			return fmt.Errorf("file %s: owner %d:%d is not translated", f.Path, f.Owner, f.Group)
		}
		mode := f.Permissions
		if mode == 0 {
			mode = 0644
		}
		t.file(f.Path, []byte(r), mode, f.OwnerString)
	}
	for _, c := range st.Commands {
		r, err := yipTemplate(c)
		if err != nil {
			return err
		}
		t.bootCommands = append(t.bootCommands, r)
	}
	if st.Hostname != "" {
		t.hostname = st.Hostname
	}
	for k, v := range st.Sysctl {
		t.sysctl[k] = v
	}
	for k, v := range st.Environment {
		t.environment[k] = v
	}
	for k, v := range st.TimeSyncd {
		if k != "NTP" {
			return fmt.Errorf("timesyncd setting %q is not translated (the Elemental 3 OS keeps time with chrony)", k)
		}
		t.timesyncd[k] = v
	}
	for user, keys := range st.SSHKeys {
		if user != cosLoginUser {
			return fmt.Errorf("authorized keys of user %q are not translated", user)
		}
		// as on a migrated node: the rancher user's keys are root's (the image has no rancher user)
		for _, k := range keys {
			if strings.HasPrefix(k, "github:") || strings.HasPrefix(k, "gitlab:") {
				return fmt.Errorf("authorized key %q: yip fetches such keys at boot; an Elemental 3 install needs the key itself", k)
			}
		}
		t.keys = append(t.keys, keys...)
	}
	for user, u := range st.Users {
		if user != cosLoginUser {
			return fmt.Errorf("user %q is not translated", user)
		}
		if !reflect.DeepEqual(u, yipSchema.User{PasswordHash: u.PasswordHash}) {
			return fmt.Errorf("user %q: only the password is translated", user)
		}
		t.password = u.PasswordHash
	}
	for _, u := range st.Systemctl.Enable {
		t.enable = append(t.enable, elemental3Unit(u))
	}
	t.disable = append(t.disable, st.Systemctl.Disable...)
	t.mask = append(t.mask, st.Systemctl.Mask...)

	rest := st
	rest.Name, rest.Directories, rest.Files, rest.Commands, rest.Hostname = "", nil, nil, nil, ""
	rest.Sysctl, rest.Environment, rest.TimeSyncd, rest.SSHKeys, rest.Users = nil, nil, nil, nil, nil
	rest.Systemctl = yipSchema.Systemctl{Start: st.Systemctl.Start}
	if len(rest.Systemctl.Start) > 0 {
		return errors.New("systemctl start is not translated (nothing runs during the install)")
	}
	rest.Systemctl = yipSchema.Systemctl{}
	if !reflect.DeepEqual(rest, yipSchema.Stage{}) {
		return fmt.Errorf("fields without an Elemental 3 translation: %+v", rest)
	}
	return nil
}

func sortedKeys(m map[string]string) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

func (t *elemental3Translation) result() ([]Elemental3File, []string) {
	if t.hostname != "" {
		t.file("/etc/hostname", []byte(t.hostname+"\n"), 0644, "")
	}
	if len(t.sysctl) > 0 {
		var b strings.Builder
		b.WriteString("# Written by harvester-installer (yip sysctl of the installer's configuration)\n")
		for _, k := range sortedKeys(t.sysctl) {
			fmt.Fprintf(&b, "%s = %s\n", k, t.sysctl[k])
		}
		t.file("/etc/sysctl.d/90-harvester.conf", []byte(b.String()), 0644, "")
	}
	if len(t.environment) > 0 {
		var b strings.Builder
		for _, k := range sortedKeys(t.environment) {
			fmt.Fprintf(&b, "%s=%q\n", k, t.environment[k])
		}
		t.file("/etc/environment", []byte(b.String()), 0644, "")
	}
	if len(t.timesyncd) > 0 {
		// The Elemental 3 base OS keeps time with chrony (chronyd.service conflicts with systemd-timesyncd): the
		// NTP servers of Harvester's timesyncd stage become chrony sources.
		var b strings.Builder
		b.WriteString("# Written by harvester-installer: the NTP servers of the installer's configuration\n")
		for _, srv := range strings.Fields(t.timesyncd["NTP"]) {
			fmt.Fprintf(&b, "server %s iburst\n", srv)
		}
		t.file(elemental3ChronySources, []byte(b.String()), 0644, "")
	}
	if len(t.keys) > 0 {
		t.file("/root/.ssh/authorized_keys", []byte(strings.Join(t.keys, "\n")+"\n"), 0600, "")
		t.dirs["/root/.ssh"] = true
	}
	for _, b := range Elemental3PersistentBinds {
		t.dirs[path.Join(Elemental3PersistentStateDir, Elemental3BindName(b))] = true
	}

	files := make([]Elemental3File, 0, len(t.files))
	for _, f := range t.files {
		files = append(files, f)
	}
	sort.Slice(files, func(i, j int) bool { return files[i].Path < files[j].Path })
	dirs := make([]string, 0, len(t.dirs))
	for d := range t.dirs {
		dirs = append(dirs, d)
	}
	sort.Strings(dirs)
	return files, dirs
}

// shellQuote quotes a value for a POSIX shell.
func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'"'"'`) + "'"
}

func uniq(in []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, s := range in {
		if s != "" && !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	return out
}

// hook is the configuration script `elemental3ctl install --config` runs inside the installed system.
func (t *elemental3Translation) hook() string {
	var b strings.Builder
	b.WriteString(`#!/bin/sh
# Written by harvester-installer: Harvester's part of an Elemental 3 install. elemental3ctl runs it inside the new
# system, after the overlay tree is in place and before the system is booted.
set -eu
# HARVESTER_HOOK_ROOT is empty when elemental3ctl runs the hook (it chroots into the new system); tests set it
R="${HARVESTER_HOOK_ROOT:-}"

# Persistent binds from COS_PERSISTENT, the same lines "elemental3ctl migrate" writes on a migrated node
`)
	for _, bind := range Elemental3PersistentBinds {
		line := fmt.Sprintf("%s/%s %s none bind,x-systemd.requires-mounts-for=%s 0 0",
			Elemental3PersistentStateDir, Elemental3BindName(bind), bind, Elemental3PersistentMountPoint)
		fmt.Fprintf(&b, "mkdir -p \"$R\"%s \"$R\"%s\n", shellQuote(path.Join(Elemental3PersistentStateDir, Elemental3BindName(bind))),
			shellQuote(bind))
		fmt.Fprintf(&b, "grep -qxF %s \"$R/etc/fstab\" || echo %s >> \"$R/etc/fstab\"\n", shellQuote(line), shellQuote(line))
	}
	if t.password != "" {
		b.WriteString("\n# The password the installer asked for, for root (the image has no rancher user)\n")
		if strings.HasPrefix(t.password, "$") {
			fmt.Fprintf(&b, "echo %s | chpasswd ${R:+-R \"$R\"} -e\n", shellQuote("root:"+t.password))
		} else {
			fmt.Fprintf(&b, "echo %s | chpasswd ${R:+-R \"$R\"}\n", shellQuote("root:"+t.password))
		}
	}
	if en := uniq(t.enable); len(en) > 0 {
		b.WriteString(`
# Units the installer's configuration enables. A unit of the harvester-host system extension (rancherd) is not in
# the installed system yet: the extension is merged at boot. It is enabled for multi-user.target by its link, which
# ensure-sysext.service makes systemd follow once the extension is merged.
enable_unit() {
    u="$1"
    case "$u" in *.*) ;; *) u="$u.service" ;; esac
    if [ -e "$R/etc/systemd/system/$u" ] || [ -e "$R/usr/lib/systemd/system/$u" ]; then
        systemctl ${R:+--root="$R"} enable "$u"
    else
        echo "$u is not in the installed system (a system extension's unit): linked for multi-user.target"
        mkdir -p "$R/etc/systemd/system/multi-user.target.wants"
        ln -sf "/usr/lib/systemd/system/$u" "$R/etc/systemd/system/multi-user.target.wants/$u"
    fi
}
`)
		for _, u := range en {
			fmt.Fprintf(&b, "enable_unit %s\n", shellQuote(u))
		}
	}
	if dis := uniq(t.disable); len(dis) > 0 {
		for _, u := range dis {
			fmt.Fprintf(&b, "systemctl ${R:+--root=\"$R\"} disable %s\n", shellQuote(u))
		}
	}
	if m := uniq(t.mask); len(m) > 0 {
		for _, u := range m {
			fmt.Fprintf(&b, "systemctl ${R:+--root=\"$R\"} mask %s\n", shellQuote(u))
		}
	}
	var owned []Elemental3File
	for _, f := range t.files {
		if f.Owner != "" {
			owned = append(owned, f)
		}
	}
	if len(owned) > 0 {
		sort.Slice(owned, func(i, j int) bool { return owned[i].Path < owned[j].Path })
		b.WriteString("\n# Owners of the files the installer's configuration writes\n")
		for _, f := range owned {
			fmt.Fprintf(&b, "chown %s \"$R\"%s\n", shellQuote(f.Owner), shellQuote(f.Path))
		}
	}
	if len(t.chroot) > 0 {
		b.WriteString("\n# after-install-chroot commands of the installer's configuration (run as they are, inside the new system)\n")
		for _, c := range t.chroot {
			b.WriteString(c + "\n")
		}
	}
	return b.String()
}

func bootCommandsScript(cmds []string) string {
	var b strings.Builder
	b.WriteString("#!/bin/sh\n# Written by harvester-installer: the commands Harvester's yip stage ran on every boot on Elemental 1\n")
	for _, c := range cmds {
		b.WriteString(c + "\n")
	}
	return b.String()
}

const elemental3BootCommandsUnitText = `[Unit]
Description=Harvester: commands of the installer's configuration, on every boot
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target rancherd.service rke2-server.service rke2-agent.service
ConditionPathExists=` + elemental3BootCommandsScript + `

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh ` + elemental3BootCommandsScript + `

[Install]
WantedBy=sysinit.target
`

// elemental3RelabelUnitText labels the persistent binds by the paths they are mounted at, once: each bind's tree,
// the mount points of COS_PERSISTENT and of Longhorn's default disk themselves (as e3m-relabel-adopted.service of the
// migration, package/upgrade/elemental3-interim/e3m-convert render_relabel_unit).
func elemental3RelabelUnitText() string {
	return `[Unit]
Description=Harvester: label the persistent state by the paths it is mounted at (once)
DefaultDependencies=no
After=local-fs.target
Before=sysinit.target rancherd.service rke2-server.service rke2-agent.service rancher-system-agent.service iscsid.socket iscsid.service
ConditionPathExists=!` + elemental3RelabelDone + `

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=-/usr/sbin/restorecon -F -i ` + Elemental3PersistentMountPoint + ` ` + Elemental3PersistentStateDir + ` ` + Elemental3DataMountPoint + `
ExecStart=/usr/sbin/restorecon -R -F -x -i ` + strings.Join(Elemental3PersistentBinds, " ") + `
ExecStart=/usr/bin/mkdir -p ` + path.Dir(elemental3RelabelDone) + `
ExecStart=/usr/bin/touch ` + elemental3RelabelDone + `

[Install]
WantedBy=sysinit.target
`
}

const elemental3DataMountUnitText = `[Unit]
Description=Harvester: Longhorn's default disk
Before=local-fs.target

[Mount]
What=/dev/disk/by-label/HARV_LH_DEFAULT
Where=` + Elemental3DataMountPoint + `
Type=ext4
Options=defaults

[Install]
RequiredBy=local-fs.target
`

// WriteElemental3Plan writes the plan into dir: install.yaml, hook.sh and the overlay tree in overlay/.
func WriteElemental3Plan(dir string, p *Elemental3Plan) error {
	overlay := filepath.Join(dir, "overlay")
	if err := os.MkdirAll(overlay, 0700); err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(dir, "install.yaml"), p.Description, 0600); err != nil {
		return err
	}
	hook := filepath.Join(dir, "hook.sh")
	if err := os.WriteFile(hook, p.Hook, 0600); err != nil {
		return err
	}
	if err := os.Chmod(hook, 0700); err != nil { //nolint:gosec // elemental3ctl runs the hook: it must be executable
		return err
	}
	for _, d := range p.Directories {
		if err := os.MkdirAll(filepath.Join(overlay, d), 0755); err != nil {
			return err
		}
	}
	for _, f := range p.Files {
		target := filepath.Join(overlay, f.Path)
		if err := os.MkdirAll(filepath.Dir(target), 0755); err != nil {
			return err
		}
		if err := os.WriteFile(target, f.Content, os.FileMode(f.Mode)); err != nil {
			return err
		}
		// WriteFile keeps the mode of an existing file and applies the umask to a new one
		if err := os.Chmod(target, os.FileMode(f.Mode)); err != nil {
			return err
		}
	}
	return nil
}

// elemental3ChronySources holds the NTP servers of the installer's configuration as chrony sources
// (/usr/etc/chrony.conf of the base OS reads confdir /etc/chrony.d).
const elemental3ChronySources = "/etc/chrony.d/90-harvester.conf"

// elemental3Unit maps a unit Harvester's Elemental 1 stages enable to the Elemental 3 base OS's unit: time is kept by
// chrony there, and systemd-time-wait-sync would wait for systemd-timesyncd, which chronyd stops, for ever (rancherd
// starts after time-sync.target). chrony-wait.service orders time-sync.target after chrony's first synchronisation
// and gives up after its own timeout.
func elemental3Unit(u string) string {
	switch strings.TrimSuffix(u, ".service") {
	case ntpdService:
		return "chronyd.service"
	case timeWaitSyncService:
		return "chrony-wait.service"
	}
	return u
}

const elemental3ConsoleEnv = `HARVESTER_DASHBOARD=true
KUBECONFIG=/etc/rancher/rke2/rke2.yaml
PATH=/var/lib/rancher/rke2/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
`

// elemental3ConsoleDropIn runs the console as the service's own process on tty1 (getty@'s StandardInput=tty), not as
// agetty's login program: under Elemental 3's enforcing SELinux policy a program agetty starts stays in getty_t, which
// may not read the cluster's kubeconfig nor connect to it; a service started from bin_t runs as unconfined_service_t.
const elemental3ConsoleDropIn = `[Service]
EnvironmentFile=-/etc/rancher/installer/env
ExecStartPre=-/usr/bin/setterm --msg off
ExecStartPre=/usr/bin/kill -s 55 1
ExecStopPost=/usr/bin/kill -s 54 1
ExecStart=
ExecStart=-/usr/bin/start-installer.sh
`
