package config

import (
	"os"
	"regexp"
	"strings"

	"github.com/sirupsen/logrus"
)

// MediaControllerImageFile names the Harvester controller image an installer medium carries in its image bundle
// (one line, repository:tag). scripts/package-harvester-iso-e3 writes it next to the image archive it adds, so that
// a cluster installed from the medium runs the controller of the medium's own build from its first boot, as a
// Harvester ISO built by scripts/build-iso runs the controller its chart was packaged with. A variable for tests.
var MediaControllerImageFile = "/run/initramfs/live/bundle/harvester/controller-image"

// imageRefPattern is a repository:tag reference without a digest: an optional registry host (with a port), path
// components, and a tag
var imageRefPattern = regexp.MustCompile(`^([a-zA-Z0-9.-]+(:[0-9]+)?/)?[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)*:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$`)

// splitImageRef splits repository:tag; ok is false for anything else (no tag, a digest, an invalid name).
func splitImageRef(ref string) (repository, tag string, ok bool) {
	if !imageRefPattern.MatchString(ref) {
		return "", "", false
	}
	i := strings.LastIndex(ref, ":")
	return ref[:i], ref[i+1:], true
}

// mediaControllerImage reads MediaControllerImageFile; empty when the medium has none (Elemental 1 media, a PXE
// boot) or the file does not hold a repository:tag reference.
func mediaControllerImage() string {
	b, err := os.ReadFile(MediaControllerImageFile)
	if err != nil {
		if !os.IsNotExist(err) {
			logrus.Warnf("Reading the medium's controller image (%s): %v; the cluster runs the chart's own controller image", MediaControllerImageFile, err)
		}
		return ""
	}
	ref := strings.TrimSpace(string(b))
	if _, _, ok := splitImageRef(ref); !ok {
		logrus.Warnf("%s holds %q, not a repository:tag reference; the cluster runs the chart's own controller image", MediaControllerImageFile, ref)
		return ""
	}
	return ref
}

// ControllerImageRepository is the repository of HarvesterControllerImage, empty when it is not set or invalid
// (the rancherd template then leaves the chart's own image).
func (c HarvesterConfig) ControllerImageRepository() string {
	r, _, _ := splitImageRef(c.HarvesterControllerImage)
	return r
}

// ControllerImageTag is the tag of HarvesterControllerImage, empty when it is not set or invalid.
func (c HarvesterConfig) ControllerImageTag() string {
	_, t, _ := splitImageRef(c.HarvesterControllerImage)
	return t
}
