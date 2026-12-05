// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="failed_unit_remediation.go"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.222.1 Lane 4: structured, per-unit DEGRADED remediation renderer for the Go installer. Consumes install_state SERVICES_FAILED + attribution (no FAILURE_REASON prose parsing, no hardcoded nftban-botscan.service). Renders the exact failed unit(s) with pre-existence attribution and reset-failed/start/status steps; a safe diagnostic fallback when the structured list is unexpectedly unavailable. Only injection-safe canonical nftban unit names are ever embedded in a command."
package main

import (
	"context"
	"os/exec"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/internal/installer/validate"
)

func splitUnits(csv string) []string {
	var out []string
	for _, u := range strings.Split(csv, ",") {
		u = strings.TrimSpace(u)
		if u != "" && validate.SafeNftbanUnitName(u) {
			out = append(out, u)
		}
	}
	return out
}

// renderFailedUnitRemediation prints per-unit remediation from the structured
// install_state. NO hardcoded unit. Safe fallback if the list is unavailable.
func renderFailedUnitRemediation(sf *state.StateFile, log *logging.Logger) {
	units := splitUnits(sf.ServicesFailed)
	pre := splitUnits(sf.ServicesFailedPreexisting)

	if len(units) == 0 {
		// The assertion said a unit failed but the structured list is unavailable
		// (e.g. an old installer wrote no SERVICES_FAILED). Do NOT guess a unit.
		log.Result("[NFTBan] A failed NFTBan unit was detected, but the structured failed-unit list is unavailable.")
		log.Result("[NFTBan] Do not run a guessed reset command. Inspect:")
		log.Result("[NFTBan]   systemctl --failed 'nftban-*'")
		log.Result("[NFTBan]   nftban support")
		return
	}

	preSet := map[string]bool{}
	for _, p := range pre {
		preSet[p] = true
	}
	allPre := true
	for _, u := range units {
		if !preSet[u] {
			allPre = false
		}
	}
	// v1.239.2 (owner 2026-12-05, v1.239.1 RC lab2): "Failure classification:
	// PREEXISTING_STILL_FAILED" under "State: DEGRADED" read as "the upgrade went wrong".
	// Say in plain words what the attribution already knows: did THIS upgrade cause it,
	// is the module scheduled at all, and what reset-failed does (clears the old state only).
	// The attribution itself (install_state SERVICES_FAILED_PREEXISTING) and the state
	// machine are unchanged.
	if allPre {
		log.Result("[NFTBan] This upgrade did not cause the failure below: the service was already failed before the upgrade started.")
	}
	for _, u := range units {
		log.Result("[NFTBan] Failed unit: %s", u)
		if preSet[u] {
			log.Result("[NFTBan]   Failed before this upgrade started (not caused by this upgrade).")
			if line := timerScheduleLine(u); line != "" {
				log.Result("[NFTBan]   %s", line)
			}
			log.Result("[NFTBan]   To clear the old failed state (this does not show that the service works):")
			log.Result("[NFTBan]     systemctl reset-failed %s", u)
		} else {
			log.Result("[NFTBan]   Failed during this upgrade.")
		}
		log.Result("[NFTBan]   To run it now and check the result:")
		log.Result("[NFTBan]     systemctl start %s", u)
		log.Result("[NFTBan]     systemctl status %s --no-pager", u)
	}
}

// timerEnabledState returns `systemctl is-enabled <timer>` output ("enabled", "disabled",
// ...) or "" when it cannot be read. A variable so tests do not call systemctl.
var timerEnabledState = func(timer string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	out, _ := exec.CommandContext(ctx, "systemctl", "is-enabled", timer).Output() // #nosec G204 -- timer is a validated canonical nftban unit name (validate.SafeNftbanUnitName)
	return strings.TrimSpace(string(out))
}

// timerScheduleLine says whether the failed service's own timer schedules it, so an operator
// knows whether the module is in use. "" when there is no matching timer or its state is unknown.
func timerScheduleLine(unit string) string {
	if !strings.HasSuffix(unit, ".service") || strings.Contains(unit, "@") {
		return ""
	}
	timer := strings.TrimSuffix(unit, ".service") + ".timer"
	if !validate.SafeNftbanUnitName(timer) {
		return ""
	}
	switch timerEnabledState(timer) {
	case "enabled":
		return "Its timer " + timer + " is enabled: this module is in use; run it now (below) and check that it succeeds."
	case "disabled":
		return "Its timer " + timer + " is disabled: this module is not scheduled to run; the failure is an old record."
	}
	return ""
}
