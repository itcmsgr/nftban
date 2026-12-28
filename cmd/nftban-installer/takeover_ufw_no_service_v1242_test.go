// =============================================================================
// NFTBan v1.242 — takeover gate: no takeover from a filtering UFW without a plan
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer_takeover_ufw_no_service_v1242_test"
// meta:type="test"
// meta:description="takeover gate: no takeover from a filtering UFW without a plan"
// =============================================================================
package main

import (
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
)

const (
	ufwLoaded = "*filter\n:INPUT DROP [0:0]\n:ufw-user-input - [0:0]\n-A INPUT -j ufw-user-input\n-A ufw-user-input -p tcp -m tcp --dport 22 -j ACCEPT\nCOMMIT\n"
	ufwEmpty  = "*filter\n:INPUT ACCEPT [0:0]\n:ufw-user-input - [0:0]\n-A INPUT -j ufw-user-input\nCOMMIT\n"
)

func ufwNoServiceMock(save string) *executor.MockExecutor {
	m := gateMock()
	m.Services["ufw.service"] = false
	m.ServicesEnabled["ufw.service"] = true
	m.Files["/etc/ufw/ufw.conf"] = []byte("ENABLED=yes\n")
	prev := m.RunHook
	m.RunHook = func(name string, args []string) (executor.Result, bool) {
		if name == "iptables-save" {
			return executor.Result{Stdout: save}, true
		}
		return prev(name, args)
	}
	return m
}

func rulesOnly() []detect.Conflict {
	return []detect.Conflict{{Name: "iptables-nft"}, {Name: "iptables"}}
}

func TestTakeoverStopsWhenUFWFiltersWithoutService(t *testing.T) {
	for _, want := range []string{"1", "apply"} {
		m := ufwNoServiceMock(ufwLoaded)
		m.Env["NFTBAN_TAKEOVER"] = want
		stop, _, rep := takeoverGate(m, &phaseData{conflicts: rulesOnly(), sshPorts: []int{22}}, newTestLogger(t))
		all := strings.Join(rep, "\n")
		if !stop || !strings.Contains(all, "Nothing was changed") || !strings.Contains(all, "Restart the server") {
			t.Fatalf("NFTBAN_TAKEOVER=%s: a filtering UFW was taken over without a plan: stop=%v\n%s", want, stop, all)
		}
		if strings.Contains(all, "systemctl enable") {
			t.Fatalf("the unit is enabled, no advice is needed:\n%s", all)
		}
		if touchedUnits(m) || len(m.WrittenFiles) != 0 {
			t.Fatalf("something was changed: %+v %v", m.Commands, m.WrittenFiles)
		}
	}
	m := ufwNoServiceMock(ufwLoaded)
	m.ServicesEnabled["ufw.service"] = false
	m.Env["NFTBAN_TAKEOVER"] = "1"
	_, _, rep := takeoverGate(m, &phaseData{conflicts: rulesOnly(), sshPorts: []int{22}}, newTestLogger(t))
	if !strings.Contains(strings.Join(rep, "\n"), "As root run first: systemctl enable ufw.service") {
		t.Fatalf("not enabled, and the text does not say it:\n%s", strings.Join(rep, "\n"))
	}
	m.Files["/etc/systemd/system/ufw.service"] = []byte{}
	stop, _, rep := takeoverGate(m, &phaseData{conflicts: rulesOnly(), sshPorts: []int{22}}, newTestLogger(t))
	if !stop || !strings.Contains(strings.Join(rep, "\n"), "systemctl unmask ufw.service") {
		t.Fatalf("masked, and the text does not say it:\n%s", strings.Join(rep, "\n"))
	}
}

func TestTakeoverProceedsWhenUFWDoesNotFilter(t *testing.T) {
	// a second --repair before the restart: a finished takeover leaves empty chains, unit masked
	masked := ufwNoServiceMock(ufwEmpty)
	masked.Files["/etc/systemd/system/ufw.service"] = []byte{}
	off := ufwNoServiceMock("*filter\n:INPUT ACCEPT [0:0]\nCOMMIT\n")
	off.Files["/etc/ufw/ufw.conf"] = []byte("ENABLED=no\n")
	for name, m := range map[string]*executor.MockExecutor{
		"after a takeover": masked, "empty chains": ufwNoServiceMock(ufwEmpty), "switched off": off,
	} {
		for _, cs := range [][]detect.Conflict{rulesOnly(), {{Name: "firewalld", Service: "firewalld.service"}}} {
			m.Env["NFTBAN_TAKEOVER"] = "1"
			if stop, reason, _ := takeoverGate(m, &phaseData{conflicts: cs, sshPorts: []int{22}}, newTestLogger(t)); stop {
				t.Fatalf("%s: must proceed as before: %s", name, reason)
			}
		}
	}
}

func TestTakeoverStopsForUFWBesideAnotherFirewall(t *testing.T) {
	fw := detect.Conflict{Name: "firewalld", Service: "firewalld.service"}
	ufw := detect.Conflict{Name: "UFW", Service: "ufw.service"}
	for name, cs := range map[string][]detect.Conflict{
		"service active, firewalld":       {ufw, fw},
		"service active, firewalld table": {ufw, {Name: "firewalld"}},
		"service active, iptables":        {ufw, {Name: "iptables", Service: "iptables.service"}},
		"service active, CSF file":        {ufw, {Name: "CSF"}},
		"no service, firewalld":           append(rulesOnly(), fw),
	} {
		m := ufwNoServiceMock(ufwLoaded)
		m.Dirs["/etc/ufw"] = true
		m.Env["NFTBAN_TAKEOVER"] = "1"
		stop, _, rep := takeoverGate(m, &phaseData{conflicts: cs, sshPorts: []int{22}}, newTestLogger(t))
		all := strings.Join(rep, "\n")
		if !stop || !strings.Contains(all, "another firewall is present too") || !strings.Contains(all, "Backup of the current firewall state: ") || touchedUnits(m) {
			t.Fatalf("%s: must stop after the backup: stop=%v\n%s", name, stop, all)
		}
		if !strings.Contains(fmtCommands(m), " etc/ufw ") {
			t.Fatalf("%s: /etc/ufw is not in the backup: %s", name, fmtCommands(m))
		}
	}
}

func fmtCommands(m *executor.MockExecutor) string {
	var b strings.Builder
	for _, c := range m.Commands {
		b.WriteString(c.Name + " " + strings.Join(c.Args, " ") + "\n")
	}
	return b.String()
}

func TestTakeoverStopsWhenLoadedRulesAreUnreadable(t *testing.T) {
	for name, cs := range map[string][]detect.Conflict{
		"service active": {{Name: "UFW", Service: "ufw.service"}}, "switched on": {{Name: "firewalld", Service: "firewalld.service"}},
	} {
		m := ufwNoServiceMock("")
		prev := m.RunHook
		m.RunHook = func(n string, a []string) (executor.Result, bool) {
			if n == "iptables-save" {
				return executor.Result{ExitCode: 1}, true
			}
			return prev(n, a)
		}
		m.Env["NFTBAN_TAKEOVER"] = "1"
		stop, _, rep := takeoverGate(m, &phaseData{conflicts: cs, sshPorts: []int{22}}, newTestLogger(t))
		if !stop || !strings.Contains(strings.Join(rep, "\n"), "could not be read") {
			t.Fatalf("%s: unreadable rules must stop: %v %v", name, stop, rep)
		}
	}
}

func TestTakeoverPlanNotes(t *testing.T) {
	old := captureSessionIP
	defer func() { captureSessionIP = old }()
	for _, ip := range []string{"192.0.2.10", ""} {
		captureSessionIP = func() string { return ip }
		m := gateMock()
		m.Env["NFTBAN_TAKEOVER"] = "1"
		_, _, rep := takeoverGate(m, &phaseData{conflicts: []detect.Conflict{{Name: "UFW", Service: "ufw.service"}}, sshPorts: []int{22, 2222}, sessionWhitelistTTL: 30 * time.Minute}, newTestLogger(t))
		all := strings.Join(rep, "\n")
		for _, want := range []string{"SSH port(s) 22, 2222 will be open for every address. A limit by address, interface or rate in UFW ends.", "no firewall filters for a few seconds"} {
			if !strings.Contains(all, want) {
				t.Fatalf("missing %q:\n%s", want, all)
			}
		}
		if strings.Contains(all, "reaches every port for 30 minutes") != (ip != "") {
			t.Fatalf("session address %q:\n%s", ip, all)
		}
	}
}
