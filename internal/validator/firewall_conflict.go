// =============================================================================
// NFTBan v1.242 - PROTECTED is not reported beside another firewall or fail2ban
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="validator-firewall-conflict"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="Read-only check for ufw, firewalld, the iptables services and fail2ban, running or set to start at boot. Follows csf_conflict.go, which stays the check for CSF. No mutation, no vendor binary execution."
// meta:inventory.files="internal/validator/firewall_conflict.go"
// meta:inventory.binaries="systemctl"
// meta:inventory.env_vars="NFTBAN_VALIDATE_IN_REBUILD"
// meta:inventory.config_files="/etc/ufw/ufw.conf"
// meta:inventory.privileges="none"
// =============================================================================
package validator

import (
	"os"
	"regexp"
	"strings"
)

// CodeFirewallConflict is the finding for a live conflict with a product of conflictUnits or ufw.
const CodeFirewallConflict = "VAL-CONFLICT-001"

var (
	conflictUnits = []string{"firewalld", "iptables", "ip6tables", "netfilter-persistent", "fail2ban"}

	// ufw.service is active also when ufw is switched off, so ufw is judged by its own switch.
	// The file can stay behind after the package is removed: without the program it is no conflict.
	ufwConfPath = "/etc/ufw/ufw.conf"
	ufwBinPath  = "/usr/sbin/ufw"
	ufwSwitchOn = regexp.MustCompile(`(?mi)^[ \t]*ENABLED[ \t]*=[ \t]*["']?yes["']?[ \t]*$`)

	// Test seams.
	conflictUnitState   = func(u string) RuntimeState { s, _ := SystemdChecker{}.CheckUnit(u); return s }
	conflictUnitEnabled = unitEnabledState
)

// detectFirewallConflicts names the products that run or start at boot, with their state.
// Installed, stopped and disabled software is no conflict (owner 2026-12-29).
func detectFirewallConflicts() []string {
	var found []string
	if b, err := os.ReadFile(ufwConfPath); err == nil && ufwSwitchOn.Match(b) && isExecutableFile(ufwBinPath) {
		found = append(found, "ufw (switched on)")
	}
	for _, name := range conflictUnits {
		var how []string
		if conflictUnitState(name+".service") == RuntimeRunning {
			how = append(how, "running")
		}
		if en, ok := conflictUnitEnabled(name + ".service"); ok && (en == "enabled" || en == "enabled-runtime") {
			how = append(how, "starts at boot")
		}
		if len(how) > 0 {
			found = append(found, name+" ("+strings.Join(how, ", ")+")")
		}
	}
	return found
}

// firewallConflictFinding: SeverityError = DEGRADED, not DOWN: the rules of NFTBan can be in order,
// but NFTBan is not alone.
func firewallConflictFinding(found []string) *Finding {
	if len(found) == 0 {
		return nil
	}
	return &Finding{
		Code:        CodeFirewallConflict,
		Severity:    SeverityError,
		Component:   "firewall",
		Message:     "NFTBan is not alone: " + strings.Join(found, ", "),
		Remediation: "NFTBan did not change them. See: nftban health conflicts",
	}
}

// conflictSeverity: a rebuild cannot end a conflict, so in its own before/after comparison
// (NFTBAN_VALIDATE_IN_REBUILD, see selinux_domain.go) it is a warning. As an error it would roll back
// every rebuild and update of a working NFTBan.
func conflictSeverity(f *Finding) *Finding {
	if f != nil && os.Getenv("NFTBAN_VALIDATE_IN_REBUILD") == "1" {
		f.Severity = SeverityWarn
	}
	return f
}
