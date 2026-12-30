// =============================================================================
// NFTBan v1.241 - Source install preflight
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="source_preflight"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="Checks a source install before anything is written: the binaries must match the source tree and its SELinux policy module must load"
// meta:inventory.files="cmd/nftban-installer/source_preflight.go"
// meta:inventory.binaries="semodule,make,perl"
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
	"github.com/itcmsgr/nftban/pkg/version"
)

const (
	installedBinDir      = "/usr/lib/nftban/bin"
	selinuxDevelMakefile = "/usr/share/selinux/devel/Makefile"
)

// sourcePreflight runs before a source install writes anything, install_state included: a failed
// state recorded over a working install would make nftband refuse to start. An error means the
// existing install (or the empty host) is as it was.
func sourcePreflight(exec executor.Executor, srcDir string, log *logging.Logger) error {
	if err := checkSourceBinaries(exec, srcDir); err != nil {
		return err
	}
	if err := checkSourceTools(exec); err != nil {
		return err
	}
	return loadSourceSELinuxModule(exec, srcDir, log)
}

// checkSourceBinaries: the binaries that will run after the install must be the version of the
// source tree. A plain git clone carries none (bin/ is not in git); without this check the new
// scripts were installed next to the old binaries. Binaries already in installedBinDir with the
// right version are accepted (install/download-binaries.sh puts them there).
func checkSourceBinaries(exec executor.Executor, srcDir string) error {
	b, err := exec.ReadFile(filepath.Join(srcDir, "VERSION"))
	want := strings.TrimSpace(string(b))
	if err != nil || want == "" {
		return fmt.Errorf("no VERSION file in %s", srcDir)
	}
	hint := "Build it first: cd " + srcDir + " && ./build.sh (or update from a package: nftban update github)"
	if version.Version != want {
		return fmt.Errorf("the source tree is %s but the installer that runs is %s: bin/ is missing or was built from another version. %s", want, version.Version, hint)
	}
	for _, name := range []string{"nftban-core", "nftband", "nftban-validate", "nftban-installer"} {
		p := filepath.Join(srcDir, "bin", name)
		if !exec.FileExists(p) {
			p = filepath.Join(installedBinDir, name)
		}
		if !exec.FileExists(p) {
			return fmt.Errorf("%s is not built for %s. %s", name, want, hint)
		}
		// Only these two print their version.
		if name != "nftban-core" && name != "nftband" {
			continue
		}
		if f := strings.Fields(exec.Run(p, "--version").Stdout); len(f) < 2 || f[1] != "v"+want {
			return fmt.Errorf("%s is not version %s. %s", p, want, hint)
		}
	}
	return nil
}

// checkSourceTools: the firewall rebuild needs perl. The packages require it; a source install on a
// minimal host has nothing that brings it, and ended FAILED_REBUILD after the files were written.
func checkSourceTools(exec executor.Executor) error {
	if exec.CommandExists("perl") {
		return nil
	}
	return fmt.Errorf("perl is missing and the firewall rebuild needs it. Install it and repeat: " +
		"'dnf install perl-interpreter' (EL) or 'apt install perl' (Debian, Ubuntu) or 'zypper install perl' (SUSE)")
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
		"The nftban-core RPM carries a built module", err)
}

func buildAndLoadSELinuxModule(exec executor.Executor, tree string) error {
	if !exec.FileExists(selinuxDevelMakefile) {
		return fmt.Errorf("the policy tools are missing, run 'dnf install selinux-policy-devel make' (SUSE: zypper install) and repeat")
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
		return fmt.Errorf("the module does not build (make exit %d): %s", r.ExitCode, firstError(r.Stdout+"\n"+r.Stderr))
	}
	if r := exec.RunTimeout(3*time.Minute, "semodule", "-i", filepath.Join(dir, "nftban.pp")); r.ExitCode != 0 {
		return fmt.Errorf("semodule -i failed (exit %d): %s", r.ExitCode, firstError(r.Stdout+"\n"+r.Stderr))
	}
	return nil
}

// firstError returns the first line of a tool output that names an error, else the last line.
func firstError(s string) string {
	l := strings.Split(strings.TrimSpace(s), "\n")
	for _, x := range l {
		if strings.Contains(x, "ERROR") || strings.Contains(x, "Failed to") {
			return strings.TrimSpace(x)
		}
	}
	return strings.TrimSpace(l[len(l)-1])
}
