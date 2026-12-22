// =============================================================================
// NFTBan v1.241 - nftband SELinux domain check
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="selinux_domain"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="Read-only check: on an SELinux Enforcing host nftband must run in nftband_t, otherwise it cannot apply bans"
// meta:inventory.files="internal/validator/selinux_domain.go"
// meta:inventory.binaries="systemctl"
// meta:inventory.env_vars="NFTBAN_VALIDATE_IN_REBUILD"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package validator

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/procenv"
)

// Seams (tests replace them).
var (
	selinuxEnforcePath = "/sys/fs/selinux/enforce"
	procRoot           = "/proc"
	domainRetryWait    = 300 * time.Millisecond
	runsAsRoot         = func() bool { return os.Geteuid() == 0 }
	daemonMainPID      = func() string {
		out, _ := procenv.Command("systemctl", "show", "-p", "MainPID", "--value", "nftband").Output()
		return strings.TrimSpace(string(out))
	}
)

// daemonDomainFinding reports an nftband that is active but not in nftband_t on an SELinux
// Enforcing host. systemd calls it active, the tables are loaded, and still a ban may never reach
// the kernel. A domain that root cannot read is not proven, so it is an error too. For another
// account it is a warning: with hidepid on /proc that account does not see the daemon, which says
// nothing about the protection.
//
// NFTBAN_VALIDATE_IN_REBUILD (set by firewall rebuild for its own before/after comparison): a
// rebuild cannot change the domain of the daemon, so there it is a warning. As an error it would
// roll back a good rebuild.
func daemonDomainFinding() *Finding {
	b, err := os.ReadFile(selinuxEnforcePath)
	if err != nil || strings.TrimSpace(string(b)) != "1" {
		return nil // no SELinux, or Permissive
	}
	label, err := daemonLabel()
	// Read again before reporting: the daemon may be restarting.
	for i := 0; i < 3 && !inDaemonDomain(label); i++ {
		time.Sleep(domainRetryWait)
		label, err = daemonLabel()
	}
	if inDaemonDomain(label) {
		return nil
	}
	f := &Finding{
		Code:        CodeServiceDomain,
		Severity:    SeverityError,
		Component:   "service",
		Message:     "nftband runs as " + label + " instead of nftband_t on an SELinux Enforcing host: bans may not reach the kernel",
		Remediation: "Check: semodule -l | grep nftban; ps -C nftband -o label=. Then reinstall NFTBan the way it was installed (package or source); it loads the policy module and the labels",
	}
	if err != nil {
		f.Message = "the SELinux domain of nftband could not be read (" + err.Error() + "): enforcement is not proven"
		if !runsAsRoot() {
			f.Severity = SeverityWarn
			f.Message = "the SELinux domain of nftband was not checked: this account cannot read it (" + err.Error() + ")"
			f.Remediation = "Run nftban status as root to check it"
		}
	}
	if os.Getenv("NFTBAN_VALIDATE_IN_REBUILD") == "1" {
		f.Severity = SeverityWarn
	}
	return f
}

func inDaemonDomain(label string) bool { return strings.Contains(label, ":nftband_t:") }

// daemonLabel returns the label of the main process of nftband.service.
func daemonLabel() (string, error) {
	pid := daemonMainPID()
	if pid == "" || pid == "0" {
		return "", errors.New("systemd gives no main PID for nftband")
	}
	l, err := os.ReadFile(filepath.Join(procRoot, filepath.Base(pid), "attr", "current")) // #nosec G304 -- /proc/<main PID>
	if err != nil {
		return "", errors.New("its label is not readable")
	}
	return strings.TrimRight(string(l), "\x00\n"), nil
}
