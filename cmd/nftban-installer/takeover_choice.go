// =============================================================================
// NFTBan v1.240 - Takeover: explicit choice, access preview, container-runtime stop
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-takeover-choice"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-07"
// meta:description="FEAT-TAKEOVER-EXPLICIT-CHOICE-AND-ACCESS-PREVIEW (owner 2026-12-07). Container runtime active: inventory + backup, then STOP before the existing firewall is disabled. UFW-only host: NFTBAN_TAKEOVER=1 = backup + access-change preview + plan id (UFW stays active); NFTBAN_TAKEOVER=apply with NFTBAN_TAKEOVER_CONFIRM=<plan id> proceeds."
// meta:inventory.files="cmd/nftban-installer/takeover_choice.go"
// meta:inventory.binaries="nftban-core"
// meta:inventory.env_vars="NFTBAN_TAKEOVER,NFTBAN_TAKEOVER_CONFIRM"
// meta:inventory.config_files="/etc/ufw/user.rules,/etc/ufw/user6.rules,/etc/default/ufw"
// meta:inventory.systemd_units="docker.service,containerd.service,podman.service,podman.socket"
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package main

import (
	"fmt"
	"strconv"
	"strings"

	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/extfw"
	"github.com/itcmsgr/nftban/internal/installer/fhs"
	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/safety"
	"github.com/itcmsgr/nftban/internal/installer/switchop"
)

// ContainerForwardWarning is printed exactly (owner text 2026-12-07).
const ContainerForwardWarning = "With the current forwarding policy, containers may lose their published ports and outbound connectivity."

// takeoverApproved reports whether NFTBAN_TAKEOVER asks for a takeover ("1" or "apply").
func takeoverApproved(exec executor.Executor) bool {
	v := exec.Getenv("NFTBAN_TAKEOVER")
	return v == "1" || v == "apply"
}

// containerRuntimeActive returns the first active container runtime unit ("" = none).
func containerRuntimeActive(exec executor.Executor) string {
	for _, u := range []string{"docker.service", "containerd.service", "podman.service", "podman.socket"} {
		if exec.ServiceActive(u) {
			return u
		}
	}
	return ""
}

// ufwOnly reports whether UFW is the only other firewall: ufw.service is a conflict, and every
// other conflict is an iptables(-nft) RULE observation without a service (ufw itself writes its
// rules through iptables-nft, so an active ufw always adds those observations). Any other service
// (firewalld, csf/lfd, iptables.service) or CSF's config file makes the host not UFW-only. A
// container runtime is checked before this (its rules are iptables observations too).
func ufwOnly(conflicts []detect.Conflict) bool {
	sawUFW := false
	for _, c := range conflicts {
		switch {
		case c.Name == "UFW" && c.Service == "ufw.service":
			sawUFW = true
		case (c.Name == "iptables" || c.Name == "iptables-nft") && c.Service == "":
		default:
			return false
		}
	}
	return sawUFW
}

// nftbanInbound asks the effective service-port authority (nftban-core ports render-effective,
// the same values the rebuild render and daemon sync use) which inbound ports NFTBan will accept.
func nftbanInbound(exec executor.Executor, sshPorts []int) (extfw.NftbanInbound, error) {
	var csv []string
	for _, p := range sshPorts {
		csv = append(csv, strconv.Itoa(p))
	}
	r := exec.Run("env", "NFTBAN_EFFECTIVE_SSH_PORTS="+strings.Join(csv, ","), fhs.NftbanCoreBin, "ports", "render-effective")
	if r.ExitCode != 0 {
		return extfw.NftbanInbound{}, fmt.Errorf("nftban-core ports render-effective failed (exit %d): %s", r.ExitCode, strings.TrimSpace(r.Stderr))
	}
	var in extfw.NftbanInbound
	got := 0
	for _, line := range strings.Split(r.Stdout, "\n") {
		k, v, ok := strings.Cut(strings.TrimSpace(line), "=")
		if !ok || (k != "NFTBAN_SVC_TCP_IN" && k != "NFTBAN_SVC_UDP_IN") {
			continue
		}
		got++
		for _, tok := range strings.Split(v, ",") {
			tok = strings.TrimSpace(tok)
			if tok == "" {
				continue
			}
			n, err := strconv.Atoi(tok)
			if err != nil {
				return extfw.NftbanInbound{}, fmt.Errorf("render-effective: bad port %q", tok)
			}
			if k == "NFTBAN_SVC_TCP_IN" {
				in.TCP = append(in.TCP, n)
			} else {
				in.UDP = append(in.UDP, n)
			}
		}
	}
	if got != 2 {
		return extfw.NftbanInbound{}, fmt.Errorf("render-effective: inbound sets missing from the answer")
	}
	return in, nil
}

// captureSessionIP is a variable for the tests.
var captureSessionIP = safety.CaptureSSHPeerIP

// takeoverNotes are the plan lines that do not come from a UFW rule.
func takeoverNotes(pd *phaseData) []string {
	var ports []string
	for _, p := range pd.sshPorts {
		ports = append(ports, strconv.Itoa(p))
	}
	out := []string{
		"SSH port(s) " + strings.Join(ports, ", ") + " will be open for every address. A limit by address, interface or rate in UFW ends.",
		"While the change runs, no firewall filters for a few seconds: every port can answer, also a port that is closed before and after it.",
	}
	if ip := captureSessionIP(); ip != "" && pd.sessionWhitelistTTL > 0 {
		out = append(out, fmt.Sprintf("The address of your SSH session (%s) reaches every port for %d minutes after the change.", ip, int(pd.sessionWhitelistTTL.Minutes())))
	}
	return out
}

// takeoverGate runs in phaseDetect after an approved takeover was classified, BEFORE anything
// changes. It returns stop=true with a reason when the takeover must stop here; report holds the
// operator lines (printed in the FAILED_AUTHORITY_ABORT block).
//
//	container runtime active -> backup (inventory), stop: forwarding would break containers
//	UFW on beside another firewall -> backup, stop
//	UFW filters but ufw.service is not active -> stop, nothing changed (restart, then the plan)
//	UFW-only + NFTBAN_TAKEOVER=1 -> backup + access-change preview + plan id, stop (UFW stays)
//	UFW-only + NFTBAN_TAKEOVER=apply + NFTBAN_TAKEOVER_CONFIRM=<current plan id> -> proceed
//	anything else -> proceed (unchanged behaviour)
func takeoverGate(exec executor.Executor, pd *phaseData, log *logging.Logger) (stop bool, reason string, report []string) {
	backup := func() []string {
		dir, err := switchop.TakeoverBackup(exec, pd.conflicts)
		if err != nil {
			return []string{"Backup FAILED (nothing was changed): " + err.Error()}
		}
		return []string{"Backup of the current firewall state: " + dir + " (restore commands in " + dir + "/RESTORE)"}
	}
	if rt := containerRuntimeActive(exec); rt != "" {
		report = append(report, "Takeover stopped: a container runtime is active ("+rt+").")
		report = append(report, ContainerForwardWarning)
		report = append(report, "Detected firewalls: "+strings.Join(detect.ConflictNames(pd.conflicts), ", "))
		report = append(report, backup()...)
		report = append(report, "Nothing was stopped or disabled; no forward rules were added.")
		log.Warn("takeover stopped: container runtime %s active — %s", rt, ContainerForwardWarning)
		return true, "takeover stopped: container runtime " + rt + " active (" + ContainerForwardWarning + ")", report
	}
	// v1.242 (B1-115): a UFW that filters is never replaced without its plan and the second
	// confirmation. A state for which no plan can be made stops here.
	ufwActive := false
	var others []detect.Conflict
	for _, c := range pd.conflicts {
		switch {
		case c.Name == "UFW":
			ufwActive = true
		case (c.Name == "iptables" || c.Name == "iptables-nft") && c.Service == "":
		default:
			others = append(others, c)
		}
	}
	filters, readable := extfw.UFWFilters(exec)
	if !readable && (ufwActive || extfw.UFWSwitchedOn(exec)) {
		report = append(report, "Takeover stopped: UFW is switched on, but its loaded rules could not be read (iptables-save failed). Nothing was changed.")
		return true, "takeover stopped: UFW is on and iptables-save could not be read", report
	}
	if (ufwActive || filters) && len(others) > 0 {
		if !ufwActive { // so that the backup holds /etc/ufw too
			pd.conflicts = append(pd.conflicts, detect.Conflict{Name: "UFW", Service: "ufw.service", Active: true})
		}
		names := strings.Join(detect.ConflictNames(others), ", ")
		report = append(report, "Takeover stopped: UFW is on, and another firewall is present too ("+names+").")
		report = append(report, backup()...)
		report = append(report, "Nothing was stopped or disabled. NFTBan takes over from UFW only when UFW is the only other firewall.")
		report = append(report, "To go on, remove the other firewall ("+names+") yourself, restart the server and run the same command again.")
		return true, "takeover stopped: UFW together with " + names, report
	}
	if filters && !ufwActive {
		report = append(report, "Takeover stopped: UFW filters now, but its service (ufw.service) is not active. Nothing was changed.")
		if extfw.UFWUnitMasked(exec) {
			report = append(report, "ufw.service is masked, so UFW would not start again. As root run first: systemctl unmask ufw.service && systemctl enable ufw.service")
		} else if !exec.ServiceEnabled("ufw.service") {
			report = append(report, "ufw.service is not enabled, so UFW would not start again. As root run first: systemctl enable ufw.service")
		}
		report = append(report, "Restart the server, then run the same command again: it shows the plan before anything changes.")
		return true, "takeover stopped: UFW filters but ufw.service is not active (restart the server, then run the command again)", report
	}
	if !ufwOnly(pd.conflicts) {
		return false, "", nil
	}
	in, err := nftbanInbound(exec, pd.sshPorts)
	if err != nil {
		report = append(report, "Takeover stopped: NFTBan's inbound policy could not be read ("+err.Error()+"); UFW stays active.")
		report = append(report, backup()...)
		return true, "takeover stopped: NFTBan inbound policy unreadable", report
	}
	plan := extfw.BuildUFWPlan(exec, in)
	if exec.Getenv("NFTBAN_TAKEOVER") == "apply" && exec.Getenv("NFTBAN_TAKEOVER_CONFIRM") == plan.ID {
		log.Info("takeover plan %s confirmed (NFTBAN_TAKEOVER=apply): applying the NFTBan policy", plan.ID)
		pd.takeoverPlanID = plan.ID
		return false, "", nil
	}
	if exec.Getenv("NFTBAN_TAKEOVER") == "apply" {
		report = append(report, fmt.Sprintf("NFTBAN_TAKEOVER_CONFIRM=%q does not match the current plan id %s (the UFW rules or the NFTBan policy changed, or no id was given). Nothing was changed.",
			exec.Getenv("NFTBAN_TAKEOVER_CONFIRM"), plan.ID))
	}
	report = append(report, "Takeover plan only: UFW stays active and nothing was stopped (safe default).")
	report = append(report, backup()...)
	report = append(report, "Access-change preview (UFW today vs the NFTBan policy):")
	lines := append(plan.Lines(), takeoverNotes(pd)...)
	for _, l := range lines {
		report = append(report, "  "+l)
	}
	report = append(report, "Plan id: "+plan.ID)
	report = append(report, "To apply the NFTBan policy (second, explicit confirmation):")
	report = append(report, "    sudo NFTBAN_TAKEOVER=apply NFTBAN_TAKEOVER_CONFIRM="+plan.ID+" /usr/lib/nftban/bin/nftban-installer --repair")
	for _, l := range lines {
		log.Info("takeover preview: %s", l)
	}
	return true, "takeover plan " + plan.ID + " printed; UFW stays active (confirm with NFTBAN_TAKEOVER=apply NFTBAN_TAKEOVER_CONFIRM=" + plan.ID + ")", report
}
