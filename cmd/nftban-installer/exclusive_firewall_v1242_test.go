// =============================================================================
// NFTBan v1.242 - installation beside another firewall stays inactive, an update goes on
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-exclusive-firewall-test"
// meta:type="test"
// meta:description="A new installation beside UFW, firewalld, CSF, the iptables services or Fail2ban, running or set to start at boot, ends COMMITTED with exit 0 and INACTIVE: stored choice off, AUTHORITY=ABORT, all programs named, guidance printed, no command that changes a firewall and no table deleted (owner 2026-12-29). Left-over CSF files, Docker, switched-off tools go on; an existing NFTBan goes on beside another program and names it. Mock executor only."
// =============================================================================
package main

import (
	"context"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/authority"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/services"
	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/internal/installer/switchop"
	"github.com/itcmsgr/nftban/internal/installer/validate"
)

func detectRun(t *testing.T, setup func(*executor.MockExecutor)) (*executor.MockExecutor, *state.StateFile, *phaseData) {
	t.Helper()
	m := executor.NewMockExecutor()
	m.Files["/etc/os-release"] = []byte("ID=ubuntu\nVERSION_ID=\"24.04\"\n")
	m.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 1}
	m.RunResults["ss:-tlnp"] = executor.Result{Stdout: "LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:((\"sshd\",pid=1,fd=3))\n"}
	m.RunResults["sshd:-T"] = executor.Result{Stdout: "port 22\n"}
	setup(m)
	globalPhaseData = phaseData{}
	t.Cleanup(func() { globalPhaseData = phaseData{} })
	dir := t.TempDir()
	log := logging.New(filepath.Join(dir, "i.log"), false)
	defer log.Close()
	sf := state.NewStateFile(dir)
	_ = phaseDetect(context.Background(), m, sf, log)
	for _, c := range m.Commands {
		l := strings.Join(append([]string{c.Name}, c.Args...), " ")
		for _, bad := range []string{"systemctl stop", "systemctl disable", "systemctl mask", "nft -f", "nft flush", "nft delete", "ufw ", "csf "} {
			if strings.HasPrefix(l, bad) {
				t.Errorf("phaseDetect ran %q", l)
			}
		}
	}
	return m, sf, &globalPhaseData
}

func ufwOn(m *executor.MockExecutor) {
	m.ExistingCommands["ufw"] = true
	m.Files["/etc/ufw/ufw.conf"] = []byte("ENABLED=yes\n")
}

// shellSays is the answer of the shell check (shellLook).
func shellSays(m *executor.MockExecutor, r executor.Result) {
	old := m.RunHook
	m.RunHook = func(name string, args []string) (executor.Result, bool) {
		if name == "bash" && strings.Contains(strings.Join(args, " "), "nftban_fw_conflict_names") {
			return r, true
		}
		if old != nil {
			return old(name, args)
		}
		return executor.Result{}, false
	}
}

// The shell check cannot run (a damaged package): a new installation ends inactive and says why, for a
// package and for a source installation. An existing NFTBan is not asked.
func TestCheckThatCannotRunDoesNotActivate(t *testing.T) {
	h := inactiveHost(t)
	shellSays(h.m, executor.Result{ExitCode: 1, Stderr: "could not be loaded"})
	inner := h.m.RunHook
	h.m.RunHook = func(name string, args []string) (executor.Result, bool) {
		if strings.Contains(strings.Join(args, " "), "nftban_fw_conflict_guide") {
			return executor.Result{ExitCode: 1}, true
		}
		return inner(name, args)
	}
	sf, rc, out := h.runTransaction(t)
	if rc != state.ExitCommitted || sf.State != state.StateCommitted || sf.Authority != string(authority.Abort) || h.m.Services[authority.NftbanDaemonUnit] || h.m.NftTables["ip:nftban"] {
		t.Errorf("rc = %d state = %s authority = %s\n%s", rc, sf.State, sf.Authority, out)
	}
	if !strings.Contains(out, "could not check whether another firewall") || strings.Contains(out, "earlier restore") {
		t.Errorf("the reason is not given\n%s", out)
	}

	m := executor.NewMockExecutor()
	shellSays(m, executor.Result{ExitCode: 1})
	log := newApplyTestLogger()
	for _, d := range []authority.Decision{authority.Fresh, authority.Update, authority.Ambiguous} {
		pd := &phaseData{decision: d, source: true}
		shellLook(m, pd, state.NewStateFile(t.TempDir()), log)
		if pd.enforcementSkipped() != (d == authority.Fresh) {
			t.Errorf("%s: inactive = %v", d, pd.enforcementSkipped())
		}
	}
}

// nftban-installer --mode=upgrade without --deb or --rpm on an installation that is inactive beside
// another program: nothing is loaded and the record stays COMMITTED. It was FAILED_NO_FIREWALL.
func TestUpdateApplyOnInactiveInstallationKeepsTheRecord(t *testing.T) {
	for _, auth := range []authority.Decision{authority.Abort, authority.Fresh} {
		m := executor.NewMockExecutor()
		seedHappyApplyHost(t, m)
		delete(m.NftTables, "ip:nftban")
		m.Services["nftband.service"] = false
		m.Services["firewalld.service"] = true
		m.Files["/etc/nftban/conf.d/services.conf.local"] = []byte("NFTBAN_ENABLED=\"false\"\n")
		globalPhaseData = phaseData{}
		t.Cleanup(func() { globalPhaseData = phaseData{} })
		sf := state.NewStateFile(t.TempDir())
		sf.State, sf.Authority, sf.Conflicts = state.StateCommitted, string(auth), "firewalld"
		rc := runUpdateApply(context.Background(), m, sf, &config{mode: "upgrade"}, newApplyTestLogger())
		want := state.StateCommitted
		if auth != authority.Abort {
			want = state.StateRebuildNotExecuted // switched off by the administrator: as before (row 486)
		}
		if sf.State != want || rc != want.ExitCode() {
			t.Errorf("%s: state = %s rc = %d, want %s", auth, sf.State, rc, want)
		}
		for _, c := range m.Commands {
			if c.Name == "nftban" && len(c.Args) > 1 && c.Args[1] == "rebuild" {
				t.Error("a rebuild ran")
			}
		}
	}
}

// emptyInetFilter is the table that Debian and Ubuntu ship in /etc/nftables.conf.
func emptyInetFilter(m *executor.MockExecutor) {
	m.NftTables["inet:filter"] = true
	m.RunResults["nft:list:table:inet:filter"] = executor.Result{Stdout: "table inet filter {\n\tchain input {\n\t\ttype filter hook input priority filter; policy accept;\n\t}\n}\n"}
}

func TestNewInstallationBesideAnotherProgramIsInactive(t *testing.T) {
	unit := func(active bool, units ...string) func(*executor.MockExecutor) {
		return func(m *executor.MockExecutor) {
			for _, u := range units {
				if active {
					m.Services[u] = true
				} else {
					m.ServicesEnabled[u] = true
				}
			}
		}
	}
	for label, c := range map[string]struct {
		names string
		setup func(*executor.MockExecutor)
	}{
		"ufw active":             {"ufw", func(m *executor.MockExecutor) { ufwOn(m); m.Services["ufw.service"] = true }},
		"ufw on, starts at boot": {"ufw", ufwOn},
		"ufw loaded, unit masked": {"ufw", func(m *executor.MockExecutor) {
			ufwOn(m)
			m.Files["/etc/systemd/system/ufw.service"] = nil
			m.RunResults["iptables:-n:-L:ufw-user-input"] = executor.Result{Stdout: "Chain ufw-user-input (1 references)\n"}
		}},
		"only the shell check sees it": {"fail2ban", func(m *executor.MockExecutor) { shellSays(m, executor.Result{Stdout: "fail2ban\n"}) }},
		"firewalld active":             {"firewalld", unit(true, "firewalld.service")},
		"firewalld starts at boot":     {"firewalld", unit(false, "firewalld.service")},
		"csf active":                   {"csf", unit(true, "csf.service")},
		"lfd starts at boot":           {"csf", unit(false, "lfd.service")},
		"iptables active":              {"iptables", unit(true, "iptables.service")},
		"ip6tables starts at boot":     {"ip6tables", unit(false, "ip6tables.service")},
		"netfilter-persistent":         {"netfilter-persistent", unit(true, "netfilter-persistent.service")},
		"iptables is an alias": {"netfilter-persistent", func(m *executor.MockExecutor) {
			unit(true, "iptables.service", "ip6tables.service", "netfilter-persistent.service")(m)
			for _, u := range []string{"iptables.service", "ip6tables.service"} {
				m.RunResults["systemctl:show:-p:Id:--value:"+u] = executor.Result{Stdout: "netfilter-persistent.service\n"}
			}
		}},
		"fail2ban active":          {"fail2ban", unit(true, "fail2ban.service")},
		"fail2ban starts at boot":  {"fail2ban", unit(false, "fail2ban.service")},
		"all at once, all named":   {"firewalld,csf,fail2ban", unit(true, "firewalld.service", "csf.service", "fail2ban.service")},
		"one running, one at boot": {"firewalld,fail2ban", func(m *executor.MockExecutor) { unit(true, "fail2ban.service")(m); unit(false, "firewalld.service")(m) }},
		"old variables change this": {"firewalld", func(m *executor.MockExecutor) {
			unit(true, "firewalld.service")(m)
			m.Env["NFTBAN_TAKEOVER"] = "1"
			m.Env["NFTBAN_PANEL_AUTO_TAKEOVER"] = "1"
		}},
	} {
		m, sf, pd := detectRun(t, func(m *executor.MockExecutor) { emptyInetFilter(m); c.setup(m) })
		if sf.State != state.StateDetectComplete || pd.decision != authority.Abort || !pd.conflictInactive || !pd.enforcementSkipped() {
			t.Errorf("%s: state %s decision %s inactive %v, want an inactive installation", label, sf.State, pd.decision, pd.conflictInactive)
		}
		if sf.Conflicts != c.names {
			t.Errorf("%s: CONFLICTS=%q, want %q", label, sf.Conflicts, c.names)
		}
		if !m.NftTables["inet:filter"] {
			t.Errorf("%s: the empty inet filter table was deleted beside another program", label)
		}
	}
}

func TestNoConflictGoesOn(t *testing.T) {
	for label, setup := range map[string]func(*executor.MockExecutor){
		"clean":               func(*executor.MockExecutor) {},
		"left-over csf files": func(m *executor.MockExecutor) { m.Files["/etc/csf/csf.conf"] = []byte("TESTING=\"0\"\n") },
		"docker running": func(m *executor.MockExecutor) {
			m.Services["docker.service"] = true
			m.ServicesEnabled["docker.service"] = true
		},
		"ufw installed, off": func(m *executor.MockExecutor) {
			ufwOn(m)
			m.Files["/etc/ufw/ufw.conf"] = []byte("ENABLED=no\n")
			m.Services["ufw.service"] = true
		},
		"firewalld off": func(m *executor.MockExecutor) { m.ExistingCommands["firewall-cmd"] = true },
	} {
		_, sf, pd := detectRun(t, setup)
		if sf.State != state.StateDetectComplete || pd.conflictInactive || len(pd.others) > 0 || pd.decision != authority.Fresh {
			t.Errorf("%s: state %s decision %s %v", label, sf.State, pd.decision, pd.others)
		}
	}
}

func TestUpdateBesideAnotherProgramGoesOn(t *testing.T) {
	m, sf, pd := detectRun(t, func(m *executor.MockExecutor) {
		emptyInetFilter(m)
		m.NftTables["ip:nftban"] = true
		m.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 0}
		m.Services[authority.NftbanDaemonUnit] = true
		m.Services["firewalld.service"] = true
		m.Services["fail2ban.service"] = true
		m.Files["/etc/csf/csf.conf"] = []byte("TESTING=\"0\"\n")
	})
	if sf.State != state.StateDetectComplete || pd.decision != authority.Update || pd.conflictInactive || pd.enforcementSkipped() {
		t.Errorf("state %s decision %s", sf.State, pd.decision)
	}
	if n := strings.Join(pd.others, ","); n != "firewalld,fail2ban" {
		t.Errorf("reported %q, want firewalld,fail2ban (left-over CSF files are no conflict)", n)
	}
	if !m.NftTables["inet:filter"] {
		t.Error("the empty inet filter table was deleted beside another program")
	}
}

// inactiveHost runs the whole installation beside other programs. The shell side is a stub: it keeps
// the stored choice in the mock file system, and prints a guidance.
func inactiveHost(t *testing.T, units ...string) *recoveryHost {
	t.Helper()
	h := newRecoveryHost(t)
	delete(h.m.NftTables, "ip:nftban")
	delete(h.m.NftTables, "ip6:nftban")
	h.m.Services[authority.NftbanDaemonUnit] = false
	for _, u := range units {
		h.m.Services[u] = true
	}
	for _, u := range services.BootGuardUnits {
		h.m.Files["/usr/lib/systemd/system/"+u] = []byte("[Unit]\n")
	}
	old := h.m.RunHook
	h.m.RunHook = func(name string, args []string) (executor.Result, bool) {
		l := name + " " + strings.Join(args, " ")
		switch {
		case strings.HasSuffix(l, "render-boot --quiet --inert"):
			h.m.Files[switchop.BootProjectionPath] = []byte(validate.BootProjectionInertMarker + "\n")
			return executor.Result{}, true
		case strings.Contains(l, "_nftban_set_config NFTBAN_ENABLED false"):
			h.m.Files["/etc/nftban/conf.d/services.conf.local"] = []byte("NFTBAN_ENABLED=\"false\"\n")
			return executor.Result{}, true
		case strings.Contains(l, "nftban_fw_conflict_guide"):
			if len(units) > 0 && !strings.HasSuffix(l, " backup") {
				t.Errorf("guidance without a backup: %s", l)
			}
			return executor.Result{Stdout: "\nGUIDE-FIRST-LINE\n\nGUIDE-LAST-LINE\n"}, true
		case name == "nft" && len(args) == 5 && args[1] == "chain" && !h.m.NftTables[args[2]+":nftban"]:
			return executor.Result{ExitCode: 1}, true
		}
		if old != nil {
			return old(name, args)
		}
		return executor.Result{}, false
	}
	return h
}

func TestInstallationBesideAnotherProgram_EndsCommittedInactive(t *testing.T) {
	for _, units := range [][]string{{"firewalld.service"}, {"fail2ban.service"}, {"firewalld.service", "fail2ban.service"}} {
		t.Run(strings.Join(units, "+"), func(t *testing.T) {
			h := inactiveHost(t, units...)
			gen, n := string(h.m.Files[switchop.ConvergenceGenerationPath]), len(h.m.Commands)
			const conf, own = "/etc/nftables.conf", "#!/usr/sbin/nft -f\nflush ruleset\ntable inet filter {\n\tchain input {\n\t\ttype filter hook input priority 0;\n\t}\n}\n"
			h.m.Files[conf] = []byte(own)
			check := func(what string, sf *state.StateFile, rc int, out string) {
				t.Helper()
				if rc != state.ExitCommitted || sf.State != state.StateCommitted || sf.Authority != string(authority.Abort) {
					t.Fatalf("%s: rc = %d state = %s authority = %s\n%s", what, rc, sf.State, sf.Authority, out)
				}
				if string(h.m.Files[switchop.ConvergenceGenerationPath]) != gen || h.m.NftTables["ip:nftban"] || h.m.Services[authority.NftbanDaemonUnit] {
					t.Errorf("%s: NFTBan was activated", what)
				}
				if string(h.m.Files[conf]) != own {
					t.Errorf("%s: %s of the administrator was changed:\n%s", what, conf, h.m.Files[conf])
				}
				for _, u := range units {
					if !h.m.Services[u] {
						t.Errorf("%s: %s was stopped", what, u)
					}
				}
				for _, bad := range []string{"PROTECTED", "EXCLUSIVE", "--repair", "SUCCESS"} {
					if strings.Contains(out, "[RESULT] "+bad) || strings.Contains(out, bad+"\n") {
						t.Errorf("%s: output says %q", what, bad)
					}
				}
			}
			sf, rc, out := h.runTransaction(t)
			check("installation", sf, rc, out)
			for _, w := range []string{"GUIDE-FIRST-LINE", "GUIDE-LAST-LINE"} {
				if !strings.Contains(out, w) {
					t.Errorf("the guidance is not printed\n%s", out)
				}
			}
			for _, c := range h.m.Commands[n:] {
				l := strings.Join(append([]string{c.Name}, c.Args...), " ")
				for _, u := range units {
					for _, verb := range []string{"stop", "disable", "mask", "restart"} {
						if strings.HasPrefix(l, "systemctl "+verb) && strings.Contains(l, strings.TrimSuffix(u, ".service")) {
							t.Errorf("ran %q", l)
						}
					}
				}
			}

			// The next package transaction: stays inactive, exit 0, names the programs in short.
			sf, rc, out = h.runTransaction(t)
			check("update", sf, rc, out)
			if strings.Contains(out, "GUIDE-FIRST-LINE") || !strings.Contains(out, "NFTBan stays NOT ACTIVE") {
				t.Errorf("update of an inactive installation: wrong text\n%s", out)
			}

			// The programs are gone: the installer step that 'nftban enable' runs records the grant.
			for _, u := range units {
				h.m.Services[u] = false
			}
			sf, rc, out = h.runTransaction(t)
			if rc != state.ExitCommitted || sf.State != state.StateCommitted || sf.Authority != string(authority.Fresh) || sf.Conflicts != "" {
				t.Errorf("after the conflict: rc = %d state = %s authority = %s conflicts = %q\n%s", rc, sf.State, sf.Authority, sf.Conflicts, out)
			}
			if !strings.Contains(string(h.m.Files[conf]), "nftban-boot.nft") {
				t.Errorf("after the conflict: no NFTBan include in %s", conf)
			}
			if h.m.NftTables["ip:nftban"] {
				t.Error("the installer activated NFTBan; only 'nftban enable' may")
			}
		})
	}
}

// Records that --mode=restore of v1.241.1 left. RESTORE_REFUSED, RESTORE_INTENT_REQUIRED and
// RESTORE_FAILED_EXECUTION changed no rule: a working NFTBan is updated and the record says so. After
// a restore that was carried out, an update does not activate NFTBan, with and without CSF.
func TestUpdateAfterRestoreRecords(t *testing.T) {
	for _, st := range []state.InstallState{state.StateRestoreExecuted, state.StateRestoreDegraded, state.StateRestoreFailedVerification} {
		for _, units := range [][]string{nil, {"csf.service"}} {
			t.Run(string(st)+"/"+strings.Join(units, ""), func(t *testing.T) {
				h := inactiveHost(t, units...)
				rec := state.NewStateFile(h.dir)
				_ = rec.Read()
				rec.State, rec.Authority = st, "FRESH"
				if err := rec.WriteAtomic(); err != nil {
					t.Fatal(err)
				}
				h.m.NftTables["ip:nftban"] = true // a reboot loaded a part of the old rules again
				list, old := "nftband.service masked enabled\nnftban-health.timer enabled enabled\nnftban-botscan.timer masked enabled\nnftban-boot-normal.service enabled enabled\n", h.m.RunHook
				h.m.RunHook = func(name string, args []string) (executor.Result, bool) {
					if name == "systemctl" && args[0] == "list-unit-files" {
						now := list
						list = "nftban-boot-normal.service enabled enabled\n" // the first caller has disabled the rest
						return executor.Result{Stdout: now}, true
					}
					return old(name, args)
				}
				n := len(h.m.Commands)
				sf, _, out := h.runTransaction(t)
				if sf.Authority != string(authority.Abort) || sf.State != state.StateCommitted || !strings.Contains(out, "GUIDE-FIRST-LINE") {
					t.Errorf("state = %s authority = %s\n%s", sf.State, sf.Authority, out)
				}
				if h.m.Services[authority.NftbanDaemonUnit] {
					t.Error("an update activated NFTBan after a restore")
				}
				var got []string
				for _, c := range h.m.Commands[n:] {
					if c.Name == "systemctl" && len(c.Args) == 2 && (c.Args[0] == "unmask" || c.Args[0] == "disable") {
						got = append(got, strings.Join(c.Args, " "))
					}
				}
				if want := ",unmask nftband.service,disable nftband.service,disable nftban-health.timer"; !strings.HasSuffix(strings.Join(got, ","), want) || strings.Contains(strings.Join(got, ","), "botscan") {
					t.Errorf("unit changes = %q, want %q", got, want)
				}
			})
		}
	}
	for _, st := range []state.InstallState{state.StateRestoreRefused, state.StateRestoreIntentRequired, state.StateRestoreFailedExecution, state.StateCommitted} {
		if gaveFirewallBack(st) {
			t.Errorf("%s gave nothing back", st)
		}
	}
}

// A host that v1.241 or an earlier build refused (FAILED_AUTHORITY_ABORT): --repair, or the package
// manager, completes the installation, still inactive.
func TestRefusedByAnOlderVersion_IsCompletedInactive(t *testing.T) {
	h := inactiveHost(t, "firewalld.service")
	rec := state.NewStateFile(h.dir)
	_ = rec.Read()
	rec.State, rec.Authority, rec.Conflicts = state.StateFailedAbort, "ABORT", "firewalld"
	if err := rec.WriteAtomic(); err != nil {
		t.Fatal(err)
	}
	sf, rc, out := h.runRepairMechanism(t)
	if rc != state.ExitCommitted || sf.State != state.StateCommitted || h.m.NftTables["ip:nftban"] || !strings.Contains(out, "GUIDE-FIRST-LINE") {
		t.Fatalf("rc = %d state = %s\n%s", rc, sf.State, out)
	}
}

func TestInactiveCannotBeRecorded_IsAnError(t *testing.T) {
	h := inactiveHost(t, "firewalld.service")
	old := h.m.RunHook
	h.m.RunHook = func(name string, args []string) (executor.Result, bool) {
		if strings.Contains(strings.Join(args, " "), "_nftban_set_config") {
			return executor.Result{ExitCode: 1, Stderr: "read-only file system"}, true
		}
		return old(name, args)
	}
	sf, rc, out := h.runTransaction(t)
	if rc == state.ExitCommitted || sf.State == state.StateCommitted || !strings.Contains(out, "read-only file system") {
		t.Fatalf("rc = %d state = %s\n%s", rc, sf.State, out)
	}
}

func TestGuideFallback_WithoutTheLibrary(t *testing.T) {
	m := executor.NewMockExecutor()
	m.RunHook = func(string, []string) (executor.Result, bool) { return executor.Result{ExitCode: 1}, true }
	log := logging.New(filepath.Join(t.TempDir(), "i.log"), false)
	defer log.Close()
	out := strings.Join(conflictGuide(m, []string{"firewalld", "fail2ban"}, true, log), "\n")
	for _, w := range []string{"NOT ACTIVE", "firewalld, fail2ban", "does not protect this server yet", "Backup: none"} {
		if !strings.Contains(out, w) {
			t.Errorf("%q missing in\n%s", w, out)
		}
	}
}
