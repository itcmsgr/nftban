// =============================================================================
// NFTBan v1.242 - NFTBan never changes another firewall: find, back up, inform, stop
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-exclusive-firewall"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-28"
// meta:description="The refusal of an installation beside another firewall: what counts as another firewall, the backup, and the message (owner 2026-12-28)"
// =============================================================================
package main

import (
	"os"
	"slices"
	"strings"

	"github.com/itcmsgr/nftban/internal/installer/authority"
	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/extfw"
	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/internal/installer/switchop"
)

// firewallBackupFn is a variable for the tests.
var firewallBackupFn = switchop.TakeoverBackup

// activeConflicts drops CSF seen only by its configuration file: files left over by a CSF that
// is switched off or was replaced earlier are no conflict. Its services, and rules it loaded,
// are found on their own.
func activeConflicts(conflicts []detect.Conflict) []detect.Conflict {
	var out []detect.Conflict
	for _, c := range conflicts {
		if c.Name != "CSF" || c.Service != "" {
			out = append(out, c)
		}
	}
	return out
}

// bootConflicts adds the firewalls that Detect does not report as active but that run, or start
// at the next boot, by their service (twin of nftban_exclusive_firewall_conflicts in
// cli/lib/nftban/lib/nftban_immutable_owned.sh).
func bootConflicts(exec executor.Executor) []detect.Conflict {
	var out []detect.Conflict
	if extfw.UFWStartsAtBoot(exec) {
		out = append(out, detect.Conflict{Name: "UFW", Service: "ufw.service"})
	}
	for _, u := range []struct{ name, unit string }{
		{"firewalld", "firewalld.service"}, {"CSF", "csf.service"}, {"CSF", "lfd.service"},
		{"iptables", "iptables.service"}, {"iptables", "ip6tables.service"}, {"iptables", "netfilter-persistent.service"},
	} {
		if a := exec.ServiceActive(u.unit); a || exec.ServiceEnabled(u.unit) {
			out = append(out, detect.Conflict{Name: u.name, Service: u.unit, Active: a})
		}
	}
	return out
}

// refuseBesideOtherFirewall turns the decision into ABORT when another firewall is active or
// starts at boot and NFTBan does not protect this host yet, writes the backup and keeps the
// message for report. An existing NFTBan (UPDATE, AMBIGUOUS) goes on; nothing is changed either way.
func refuseBesideOtherFirewall(exec executor.Executor, pd *phaseData, sf *state.StateFile, log *logging.Logger) {
	if pd.decision == authority.Fresh {
		if b := bootConflicts(exec); len(b) > 0 {
			pd.conflicts = append(pd.conflicts, b...)
			pd.decision = authority.Abort
			sf.Conflicts = strings.Join(uniqueNames(pd.conflicts), ",")
		}
	}
	if pd.decision != authority.Abort {
		return
	}
	running, boot := false, []string{}
	for _, c := range pd.conflicts {
		if c.Active {
			running = true
		} else if !slices.Contains(boot, c.Name) {
			boot = append(boot, c.Name)
		}
	}
	res, where := "SUCCESS", ""
	dir, err := firewallBackupFn(exec, pd.conflicts)
	if err != nil {
		res, where = "FAILED ("+err.Error()+")", "none"
	} else {
		where = dir
	}
	log.Info("another firewall: %s; backup: %s %s", sf.Conflicts, res, where)
	rep := []string{
		"NFTBan — Installation Stopped",
		"══════════════════════════════════════════════",
		"",
		"Conflicting firewall detected: " + strings.Join(uniqueNames(pd.conflicts), ", "),
		"",
		"NFTBan requires exclusive firewall management.",
		"",
		"Existing configuration backup: " + res,
		"Backup location: " + where,
		"",
	}
	if running {
		rep = append(rep, "Your existing firewall remains active.")
	}
	if len(boot) > 0 {
		rep = append(rep, "Not running now, but set to start at the next boot: "+strings.Join(boot, ", "))
	}
	rep = append(rep,
		"No firewall rules have been modified.",
		"",
		"Please resolve the firewall conflict manually",
		"before continuing installation.",
		"",
		"Ensure you have recovery access before making",
		"changes to your existing firewall.",
	)
	if exec.Getenv("NFTBAN_TAKEOVER") != "" || exec.Getenv("NFTBAN_PANEL_AUTO_TAKEOVER") != "" || pd.takeoverAsked {
		rep = append(rep, "", "NFTBAN_TAKEOVER, NFTBAN_PANEL_AUTO_TAKEOVER, --takeover and --panel-auto-takeover have no effect any more.")
	}
	pd.refusal = rep
}

func uniqueNames(conflicts []detect.Conflict) []string {
	var out []string
	for _, n := range detect.ConflictNames(conflicts) {
		if n == "iptables-nft" {
			n = "iptables"
		}
		if !slices.Contains(out, n) {
			out = append(out, n)
		}
	}
	return out
}

// reportRefusal prints the message of a refused installation (FAILED_AUTHORITY_ABORT).
func reportRefusal(sf *state.StateFile, log *logging.Logger) {
	lines := globalPhaseData.refusal
	if len(lines) == 0 {
		names := sf.Conflicts
		if names == "" {
			names = "see " + log.LogPath()
		}
		lines = []string{"NFTBan — Installation Stopped", "", "Conflicting firewall detected: " + names, "NFTBan did not change it. Please resolve the conflict manually."}
	}
	log.Result("")
	for _, l := range lines {
		log.Result("%s", l)
	}
	log.Result("")
	log.Result("NFTBan's files are installed, but NFTBan is not active and does not protect this server.")
	log.Result("When no other firewall is active or set to start at boot, run as root:")
	log.Result("    /usr/lib/nftban/bin/nftban-installer --repair")
	if _, err := os.Stat("/var/lib/dpkg/status"); err == nil {
		log.Result("    dpkg --configure -a")
	}
	log.Result("Or remove NFTBan; your existing firewall is not touched.")
	log.Result("")
}

// reportOtherFirewalls names, after a finished run, the other firewalls NFTBan left as they are.
func reportOtherFirewalls(log *logging.Logger) {
	if c := uniqueNames(globalPhaseData.conflicts); len(c) > 0 {
		log.Result("[NFTBan] WARNING: another firewall is present: %s. NFTBan did not change it. Please resolve the conflict manually.", strings.Join(c, ", "))
	}
	for _, d := range globalPhaseData.dormant {
		log.Result("[NFTBan] %s. NFTBan did not change it.", d.Detail)
	}
}
