// =============================================================================
// NFTBan v1.242 - NFTBan never changes another firewall: find, back up, inform
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-exclusive-firewall"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-28"
// meta:description="A new installation beside another firewall or Fail2ban completes INACTIVE (owner 2026-12-29): what counts as another program, the decision, and the guidance (texts and backup: cli/lib/nftban/lib/firewall_conflict_guide.sh)"
// =============================================================================
package main

import (
	"slices"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/authority"
	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/extfw"
	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/services"
	"github.com/itcmsgr/nftban/internal/installer/state"
)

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

// serviceConflicts lists the other firewalls and Fail2ban that run, or start at the next boot, by
// their service (twin of nftban_exclusive_firewall_conflicts in
// cli/lib/nftban/lib/nftban_immutable_owned.sh).
func serviceConflicts(exec executor.Executor) []detect.Conflict {
	var out []detect.Conflict
	if extfw.UFWStartsAtBoot(exec) || extfw.UFWLoaded(exec) {
		out = append(out, detect.Conflict{Name: "ufw", Service: "ufw.service"})
	}
	for _, u := range []struct{ name, unit string }{
		{"firewalld", "firewalld.service"}, {"csf", "csf.service"}, {"csf", "lfd.service"},
		{"iptables", "iptables.service"}, {"ip6tables", "ip6tables.service"},
		{"netfilter-persistent", "netfilter-persistent.service"}, {"fail2ban", "fail2ban.service"},
	} {
		if a := exec.ServiceActive(u.unit); a || exec.ServiceEnabled(u.unit) {
			// On Debian and Ubuntu iptables and ip6tables are only other names of netfilter-persistent.
			if strings.HasSuffix(u.name, "tables") &&
				strings.TrimSpace(exec.Run("systemctl", "show", "-p", "Id", "--value", u.unit).Stdout) == "netfilter-persistent.service" {
				continue
			}
			out = append(out, detect.Conflict{Name: u.name, Service: u.unit, Active: a})
		}
	}
	return out
}

// otherProgramNames names every other firewall and Fail2ban once, in the words of the shell side:
// the services, which are complete; without one, what Detect found (rules of an unknown program).
func otherProgramNames(services, active []detect.Conflict) []string {
	found := services
	if len(found) == 0 {
		found = active
	}
	var out []string
	for _, c := range found {
		n := strings.TrimSuffix(strings.ToLower(c.Name), "-nft")
		if !slices.Contains(out, n) {
			out = append(out, n)
		}
	}
	return out
}

// decideBesideOthers completes the authority decision with the programs Detect does not report.
// NFTBan does not protect this host yet (FRESH) and another program is there: ABORT, no grant to
// manage the firewall. An existing NFTBan (UPDATE, AMBIGUOUS) goes on. Nothing is changed.
func decideBesideOthers(exec executor.Executor, pd *phaseData, sf *state.StateFile, log *logging.Logger) {
	pd.others = otherProgramNames(serviceConflicts(exec), pd.conflicts)
	if pd.gaveBack && pd.decision != authority.Update && !pd.bypassActive {
		pd.decision = authority.Abort
	}
	if len(pd.others) == 0 {
		return
	}
	sf.Conflicts = strings.Join(pd.others, ",")
	log.Detect("conflicts", "programs", sf.Conflicts)
	if pd.decision != authority.Fresh || pd.bypassActive {
		return
	}
	if pd.rulesWereLoaded && len(pd.others) == 1 && pd.others[0] == "fail2ban" {
		return // --repair of a working installation loads its rules again; Fail2ban is no firewall
	}
	pd.decision = authority.Abort
}

// shellLook asks the shell check, the one of 'nftban enable', before a new installation is activated.
// It runs once its files are on the disk: in Detect for a package, after the staging for a source
// installation. A program that it names, or a check that cannot run, keeps NFTBan inactive.
func shellLook(exec executor.Executor, pd *phaseData, sf *state.StateFile, log *logging.Logger) {
	if pd.decision != authority.Fresh || pd.enforcementSkipped() {
		return
	}
	r := exec.Run("bash", "-c", `source "$1/lib/firewall_conflict_guide.sh" && nftban_fw_conflict_names`, "_", nftbanLibDir)
	names := strings.TrimSpace(r.Stdout)
	if r.ExitCode == 0 && names == "" {
		return
	}
	if r.ExitCode != 0 {
		pd.checkFailed = true
		log.Warn("the check for other firewalls could not run (exit %d): %s", r.ExitCode, strings.TrimSpace(r.Stderr))
	} else {
		pd.others = strings.Split(names, ",")
	}
	sf.Conflicts = names
	pd.decision = authority.Abort
	sf.Authority = string(pd.decision)
	pd.nftbanDisabled = true
	pd.conflictInactive = true
	log.Info("%s", pd.skipReason())
}

// gaveFirewallBack: the record of a --mode=restore of v1.241.1 or older that had started CSF, removed
// the NFTBan rules and masked NFTBan units. The administrator asked for that, so an update activates
// NFTBan only when it works all the same (UPDATE); else it ends inactive, and 'nftban enable'
// activates it. The other RESTORE_* records changed nothing: the ordinary decision applies.
func gaveFirewallBack(s state.InstallState) bool {
	return s == state.StateRestoreExecuted || s == state.StateRestoreDegraded || s == state.StateRestoreFailedVerification
}

// settleOwnUnits makes the NFTBan units of such a host match the inactive installation: the units
// that the restore masked are unmasked, so that 'nftban enable' can start them, and no NFTBan unit
// but the boot guards stays enabled. Units of other programs are not touched.
func settleOwnUnits(exec executor.Executor, log *logging.Logger) {
	masked := append([]string{nftbandUnit, nftbandSocketUnit}, nftbanTableTouchingTimers...)
	r := exec.Run("systemctl", "list-unit-files", "--no-legend", "--plain", "nftban*", "nftband*")
	for _, l := range strings.Split(r.Stdout, "\n") {
		f := strings.Fields(l)
		if len(f) < 2 || slices.Contains(services.BootGuardUnits, f[0]) {
			continue
		}
		wasMasked := f[1] == "masked" && slices.Contains(masked, f[0])
		if !wasMasked && f[1] != "enabled" {
			continue
		}
		if wasMasked {
			if err := exec.ServiceUnmask(f[0]); err != nil {
				log.Warn("%v", err)
			}
		}
		_ = exec.ServiceStop(f[0])
		if err := exec.ServiceDisable(f[0]); err != nil {
			log.Warn("%v", err)
		}
		log.Info("NFTBan unit %s (%s): now disabled, NFTBan is inactive after an earlier restore", f[0], f[1])
	}
}

// conflictGuide returns the guidance of the shell library for this host, one line per element; with
// backup, the copy of the other programs is made first and its result is part of the text. Neither
// changes another program. Without the library (nothing staged yet) only the names are given.
func conflictGuide(exec executor.Executor, names []string, backup bool, log *logging.Logger) []string {
	const script = `source "$1/lib/firewall_conflict_guide.sh" || exit 1
f=""
if [ "$2" = backup ] && f=$(mktemp); then nftban_fw_conflict_backup > "$f" || true; fi
nftban_fw_conflict_guide install "$f" || exit 1
[ -z "$f" ] || rm -f -- "$f"`
	how := "show"
	if backup {
		how = "backup"
	}
	r := exec.RunTimeout(5*time.Minute, "bash", "-c", script, "_", nftbanLibDir, how)
	if r.ExitCode == 0 && strings.TrimSpace(r.Stdout) != "" {
		return strings.Split(strings.Trim(r.Stdout, "\n"), "\n")
	}
	log.Warn("the guidance for other firewalls could not be read (exit %d): %s", r.ExitCode, strings.TrimSpace(r.Stderr))
	if len(names) == 0 {
		return []string{
			"NFTBan is installed, but NOT ACTIVE",
			"",
			"NFTBan could not check whether another firewall or Fail2ban is on this server.",
			"NFTBan did not change anything of another program and does not protect this server yet.",
			"Either systemd does not run here (for example in a chroot), or a file of NFTBan is",
			"missing or damaged: then install NFTBan again. After that, on the running server,",
			"as root: nftban enable",
		}
	}
	return []string{
		"NFTBan is installed, but NOT ACTIVE",
		"",
		"Found on this server: " + strings.Join(names, ", "),
		"NFTBan did not change this and does not protect this server yet.",
		"Backup: none",
		"See this again: nftban health conflicts",
	}
}

// reportGuide prints the guidance of an installation that stays inactive beside another program.
func reportGuide(log *logging.Logger) {
	pd := &globalPhaseData
	log.Result("")
	for _, l := range pd.guide {
		log.Result("%s", l)
	}
	if pd.takeoverAsked {
		log.Result("NFTBAN_TAKEOVER, NFTBAN_PANEL_AUTO_TAKEOVER, --takeover and --panel-auto-takeover")
		log.Result("have no effect: NFTBan never changes another firewall.")
	}
	log.Result("")
}

// reportRefusal prints FAILED_AUTHORITY_ABORT: --repair found no NFTBan rules in the kernel and
// another program there, or the inactive installation could not be recorded.
func reportRefusal(sf *state.StateFile, log *logging.Logger) {
	log.Result("")
	log.Result("[NFTBan] The firewall rules of NFTBan are not loaded. NFTBan does not protect this server now.")
	if sf.FailureReason != "" {
		log.Result("[NFTBan] Reason: %s", sf.FailureReason)
	}
	if len(globalPhaseData.guide) > 0 {
		reportGuide(log)
		return
	}
	log.Result("[NFTBan] Details: nftban health conflicts, and %s", log.LogPath())
	log.Result("")
}

// reportOtherFirewalls names, after a finished run, the other programs NFTBan left as they are.
func reportOtherFirewalls(log *logging.Logger) {
	pd := &globalPhaseData
	if len(pd.others) > 0 && !pd.conflictInactive {
		log.Result("[NFTBan] WARNING: also on this server: %s. NFTBan did not change this.", strings.Join(pd.others, ", "))
		if pd.nftbanDisabled {
			log.Result("[NFTBan] NFTBan stays NOT ACTIVE.")
		} else {
			log.Result("[NFTBan] Only one program may manage the firewall and the IP bans.")
		}
		log.Result("[NFTBan] Details: nftban health conflicts")
	}
	if pd.conflictInactive {
		return // the guidance names all of them
	}
	for _, d := range pd.dormant {
		if slices.Contains(pd.others, string(d.Name)) {
			continue // named above
		}
		log.Result("[NFTBan] %s. NFTBan did not change it.", d.Detail)
	}
}
