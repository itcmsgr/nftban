// =============================================================================
// NFTBan v1.241 - Source install preflight
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="source_preflight"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="Checks a source install before anything is written: the SELinux policy module of the source tree must load"
// meta:inventory.files="cmd/nftban-installer/source_preflight.go"
// meta:inventory.binaries="semodule,make"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================

package main

import (
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
)

const (
	selinuxDevelMakefile = "/usr/share/selinux/devel/Makefile"
)

// sourcePreflight runs before a source install writes anything, install_state included: a failed
// state recorded over a working install would make nftband refuse to start. An error means the
// existing install (or the empty host) is as it was.
func sourcePreflight(exec executor.Executor, srcDir string, log *logging.Logger) error {
	return loadSourceSELinuxModule(exec, srcDir, log)
}

// loadSourceSELinuxModule builds and loads the policy module of the source tree, as the RPM
// scriptlet does when its built module does not load. Without it nftband has no domain and cannot
// apply bans. Always the module of this tree: a loaded module may be of another version, and semodule
// cannot tell. Not Enforcing: a failure is a warning, the install continues as before.
func loadSourceSELinuxModule(exec executor.Executor, srcDir string, log *logging.Logger) error {
	if exec.Run("selinuxenabled").ExitCode != 0 {
		return nil
	}
	err := buildAndLoadSELinuxModule(exec, filepath.Join(srcDir, "install/selinux"))
	if err == nil {
		log.Info("SELinux policy module nftban built from the source tree and loaded")
		return nil
	}
	if strings.TrimSpace(exec.Run("getenforce").Stdout) != "Enforcing" {
		log.Warn("SELinux policy module nftban not loaded: %v. NFTBan will not work when SELinux is Enforcing", err)
		return nil
	}
	return fmt.Errorf("SELinux is Enforcing and the NFTBan policy module of this source tree could not be loaded: %w. "+
		"Run 'dnf install selinux-policy-devel make' and repeat, or install the nftban-core RPM", err)
}

func buildAndLoadSELinuxModule(exec executor.Executor, tree string) error {
	if !exec.FileExists(selinuxDevelMakefile) {
		return fmt.Errorf("selinux-policy-devel is not installed")
	}
	// Built in a temporary directory, never in the source tree.
	dir := strings.TrimSpace(exec.Run("mktemp", "-d", "/var/tmp/nftban-selinux.XXXXXX").Stdout)
	if !strings.HasPrefix(dir, "/var/tmp/nftban-selinux.") {
		return fmt.Errorf("no temporary directory in /var/tmp")
	}
	defer exec.Run("rm", "-rf", "--", dir)
	for _, f := range []string{"nftban.te", "nftban.fc", "nftban.if"} {
		if r := exec.Run("cp", "--", filepath.Join(tree, f), dir+"/"); r.ExitCode != 0 {
			return fmt.Errorf("%s is missing in %s", f, tree)
		}
	}
	if r := exec.RunTimeout(3*time.Minute, "make", "-C", dir, "-f", selinuxDevelMakefile, "nftban.pp"); r.ExitCode != 0 {
		return fmt.Errorf("the module does not build (make exit %d): %s", r.ExitCode, lastLine(r.Stdout+r.Stderr))
	}
	if r := exec.RunTimeout(3*time.Minute, "semodule", "-i", filepath.Join(dir, "nftban.pp")); r.ExitCode != 0 {
		return fmt.Errorf("semodule -i failed (exit %d): %s", r.ExitCode, lastLine(r.Stdout+r.Stderr))
	}
	return nil
}

func lastLine(s string) string {
	l := strings.Split(strings.TrimSpace(s), "\n")
	return strings.TrimSpace(l[len(l)-1])
}
