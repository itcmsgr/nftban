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
// meta:inventory.binaries=""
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
)

// Seams (tests replace them).
var (
	selinuxEnforcePath = "/sys/fs/selinux/enforce"
	procRoot           = "/proc"
)

// daemonDomainFinding reports an nftband that is active but not in nftband_t on an SELinux
// Enforcing host. systemd calls it active, the tables are loaded, and still a ban may never reach
// the kernel. A domain that cannot be read is not proven, so it is an error too.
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
	if err == nil && strings.Contains(label, ":nftband_t:") {
		return nil
	}
	msg := "nftband runs as " + label + " instead of nftband_t on an SELinux Enforcing host: bans may not reach the kernel"
	if err != nil {
		msg = "the SELinux domain of nftband could not be read (" + err.Error() + "): enforcement is not proven"
	}
	sev := SeverityError
	if os.Getenv("NFTBAN_VALIDATE_IN_REBUILD") == "1" {
		sev = SeverityWarn
	}
	return &Finding{
		Code:        CodeServiceDomain,
		Severity:    sev,
		Component:   "service",
		Message:     msg,
		Remediation: "Check: semodule -l | grep nftban; ps -C nftband -o label=. Then reinstall NFTBan the way it was installed (package or source); it loads the policy module and the labels",
	}
}

// daemonLabel returns the label of the running nftband. /proc is used because a confined caller
// may not ask systemd for the PID.
func daemonLabel() (string, error) {
	comms, err := filepath.Glob(filepath.Join(procRoot, "[0-9]*", "comm"))
	if err != nil {
		return "", err
	}
	for _, c := range comms {
		name, err := os.ReadFile(c) // #nosec G304 -- fixed /proc pattern (test: temp dir)
		if err != nil || strings.TrimSpace(string(name)) != "nftband" {
			continue
		}
		l, err := os.ReadFile(filepath.Join(filepath.Dir(c), "attr", "current")) // #nosec G304 -- as above
		if err != nil {
			return "", errors.New("permission or read error on its label")
		}
		return strings.TrimRight(string(l), "\x00\n"), nil
	}
	return "", errors.New("no nftband process found")
}
