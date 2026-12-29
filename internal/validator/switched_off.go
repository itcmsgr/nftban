// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// =============================================================================
// meta:name="switched_off"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="A switched-off NFTBan (NFTBAN_ENABLED=false) has no rules, daemon or timers by choice: one INFO finding instead of errors that ask the administrator to start units by hand (v1.242)"
// meta:inventory.files="/etc/nftban/conf.d/services.conf,/etc/nftban/conf.d/services.conf.local"
// meta:inventory.binaries=""
// meta:inventory.env_vars="NFTBAN_VALIDATE_IN_REBUILD"
// meta:inventory.config_files="/etc/nftban/conf.d/services.conf"
// meta:inventory.systemd_units="nftband.service"
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package validator

import (
	"os"

	"github.com/itcmsgr/nftban/internal/configloader"
)

// CodeSwitchedOff is the one finding that stands for the absent rules, daemon and timers.
const CodeSwitchedOff = "VAL-INACTIVE-001"

// Findings that only say "it does not run". They are the expected state of a switched-off NFTBan.
var switchedOffExpected = map[string]bool{
	CodeTableMissing: true, CodeTableBothMissing: true, CodeNftNoOutput: true,
	CodeServiceDown: true, CodeTimerNone: true, CodeModuleDegraded: true,
	CodeLoginMonInputUnknown: true, CodeLoginMonNoEvidence: true, CodeLoginMonNoInput: true,
	CodeBotGuardStateUnknown: true, CodeBotGuardNoEvidence: true, CodePortscanRunsUnknown: true,
	CodeFeedsKernelEmpty: true, CodeFeedsKernelUnknown: true, CodeGeobanNotApplied: true,
	CodeBootContentNotRestored: true, CodeBootContentUnverifiable: true,
}

// Findings that stay visible, but are no fault while NFTBan is switched off: another firewall
// may do its work, and the lookup database is not refreshed.
var switchedOffInfo = map[string]bool{
	CodeFirewallConflict: true, CodeCSFConflict: true, CodeGeobanDBMissing: true,
}

// applySwitchedOff rewrites the findings of a switched-off NFTBan. It acts only when the choice is
// readable and off, no nftban table is in the kernel and nftband does not run. The status stays
// DOWN: this server is not protected by NFTBan, and no reader may take it for protected.
func applySwitchedOff(result *ValidationResult) {
	if os.Getenv("NFTBAN_VALIDATE_IN_REBUILD") == "1" {
		return
	}
	for _, fr := range result.Families {
		if fr.TablePresent {
			return
		}
	}
	if st, _, _, _ := configloader.MasterSwitch(ConfigDir); st != configloader.SwitchOff {
		return
	}
	if result.ServiceState.Nftband == "" {
		result.ServiceState = checkServiceState()
	}
	if result.ServiceState.Nftband != RuntimeStopped {
		return
	}
	kept := []Finding{{
		Code:        CodeSwitchedOff,
		Severity:    SeverityInfo,
		Component:   "service",
		Message:     "NFTBan is switched off (NFTBAN_ENABLED=false): no rules, no daemon, no timers. It does not protect this server",
		Remediation: "To turn it on, as root: nftban enable",
	}}
	for _, f := range result.Findings {
		if switchedOffExpected[f.Code] {
			continue
		}
		if switchedOffInfo[f.Code] {
			f.Severity = SeverityInfo
		}
		kept = append(kept, f)
	}
	result.Findings = kept
}
