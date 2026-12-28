// =============================================================================
// NFTBan v1.240 — takeover gate: container stop, UFW plan-only default, explicit confirmation
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer_takeover_choice_v1240_test"
// meta:type="test"
// meta:description="FEAT-TAKEOVER-EXPLICIT-CHOICE-AND-ACCESS-PREVIEW (owner 2026-12-07): the REAL takeoverGate on a mock host. Container runtime active -> stop with the exact forwarding sentence, backup written, no unit touched. UFW-only + NFTBAN_TAKEOVER=1 -> stop: backup, preview with TCP/80, plan id and the apply command; UFW not stopped. NFTBAN_TAKEOVER=apply + the printed plan id -> proceed; a wrong id -> stop with the mismatch. A non-UFW conflict keeps the old behaviour (proceed)."
// =============================================================================
package main

import (
	"strconv"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/switchop"
)

func gateMock() *executor.MockExecutor {
	m := executor.NewMockExecutor()
	m.Dirs[switchop.ConflictsBackupBase] = true
	m.Services["ufw.service"] = true
	m.Files["/etc/default/ufw"] = []byte("IPV6=yes\nDEFAULT_INPUT_POLICY=\"DROP\"\n")
	m.Files["/etc/ufw/user.rules"] = []byte("### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in\n### tuple ### deny tcp 80 0.0.0.0/0 any 0.0.0.0/0 in\n")
	m.Files["/etc/ufw/user6.rules"] = []byte("### tuple ### allow tcp 22 ::/0 any ::/0 in\n### tuple ### deny tcp 80 ::/0 any ::/0 in\n")
	m.RunHook = func(name string, args []string) (executor.Result, bool) {
		switch {
		case name == "iptables-save":
			return executor.Result{Stdout: "*filter\n:INPUT DROP [0:0]\n-A ufw-user-input -p tcp --dport 22 -j ACCEPT\nCOMMIT\n"}, true
		case name == "env" && len(args) > 2 && args[len(args)-1] == "render-effective":
			return executor.Result{Stdout: "NFTBAN_SVC_TCP_IN=22,80,443\nNFTBAN_SVC_TCP_OUT=53,80,443\nNFTBAN_SVC_UDP_IN=\nNFTBAN_SVC_UDP_OUT=53,123\n"}, true
		case name == "find" && len(args) > 1 && args[len(args)-2] == "{}":
			return executor.Result{Stdout: "x  " + args[0] + "/MANIFEST\n"}, true
		case name == "find":
			var b strings.Builder
			b.WriteString("root root 700 d 4096 " + args[0] + "\n")
			for p, d := range m.WrittenFiles {
				if strings.HasPrefix(p, args[0]+"/") {
					b.WriteString("root root 600 f " + itoa(len(d)) + " " + p + "\n")
				}
			}
			return executor.Result{Stdout: b.String()}, true
		}
		return executor.Result{}, false
	}
	return m
}

func itoa(n int) string { return strconv.Itoa(n) }

func touchedUnits(m *executor.MockExecutor) bool {
	for _, c := range m.Commands {
		if c.Name == "systemctl" {
			return true
		}
	}
	return false
}

func TestTakeoverGateContainerRuntimeStops(t *testing.T) {
	m := gateMock()
	m.Services["docker.service"] = true
	m.Env["NFTBAN_TAKEOVER"] = "1"
	pd := &phaseData{conflicts: []detect.Conflict{{Name: "UFW", Service: "ufw.service"}, {Name: "iptables"}}, sshPorts: []int{22}}
	stop, reason, rep := takeoverGate(m, pd, newTestLogger(t))
	all := strings.Join(rep, "\n")
	if !stop || !strings.Contains(reason, "container runtime docker.service") {
		t.Fatalf("container host must stop: %v %q", stop, reason)
	}
	if !strings.Contains(all, "With the current forwarding policy, containers may lose their published ports and outbound connectivity.") ||
		!strings.Contains(all, "Backup of the current firewall state: "+switchop.ConflictsBackupBase+"/conflicts_fix_") {
		t.Fatalf("report:\n%s", all)
	}
	if touchedUnits(m) {
		t.Fatalf("a unit was touched: %+v", m.Commands)
	}
}

func TestTakeoverGateUFWPlanOnlyByDefault(t *testing.T) {
	m := gateMock()
	m.Env["NFTBAN_TAKEOVER"] = "1"
	// an active ufw writes its rules through iptables-nft: those observations come with it (VM 2026-12-07)
	pd := &phaseData{conflicts: []detect.Conflict{{Name: "UFW", Service: "ufw.service"}, {Name: "iptables-nft"}, {Name: "iptables"}}, sshPorts: []int{22}}
	stop, _, rep := takeoverGate(m, pd, newTestLogger(t))
	all := strings.Join(rep, "\n")
	if !stop || touchedUnits(m) {
		t.Fatalf("UFW-only default must stop without touching units: stop=%v %+v", stop, m.Commands)
	}
	for _, want := range []string{"UFW stays active", "TCP/80 — access change on IPv4 and IPv6. UFW drops today; with the NFTBan policy the port will accept.", "Plan id: ", "NFTBAN_TAKEOVER=apply NFTBAN_TAKEOVER_CONFIRM="} {
		if !strings.Contains(all, want) {
			t.Fatalf("missing %q:\n%s", want, all)
		}
	}
	id := ""
	for _, l := range rep {
		if v, ok := strings.CutPrefix(l, "Plan id: "); ok {
			id = v
		}
	}
	// wrong id -> stop with the mismatch
	m2 := gateMock()
	m2.Env["NFTBAN_TAKEOVER"] = "apply"
	m2.Env["NFTBAN_TAKEOVER_CONFIRM"] = "000000000000"
	stop, _, rep = takeoverGate(m2, &phaseData{conflicts: pd.conflicts, sshPorts: []int{22}}, newTestLogger(t))
	if !stop || !strings.Contains(strings.Join(rep, "\n"), "does not match the current plan id "+id) {
		t.Fatalf("wrong id: stop=%v\n%s", stop, strings.Join(rep, "\n"))
	}
	// the printed id -> proceed
	m3 := gateMock()
	m3.Env["NFTBAN_TAKEOVER"] = "apply"
	m3.Env["NFTBAN_TAKEOVER_CONFIRM"] = id
	pd3 := &phaseData{conflicts: pd.conflicts, sshPorts: []int{22}}
	if stop, reason, _ := takeoverGate(m3, pd3, newTestLogger(t)); stop || pd3.takeoverPlanID != id {
		t.Fatalf("confirmed plan must proceed: stop=%v %q id=%q", stop, reason, pd3.takeoverPlanID)
	}
}

func TestTakeoverGateOtherFirewallUnchanged(t *testing.T) {
	for _, cs := range [][]detect.Conflict{
		{{Name: "firewalld", Service: "firewalld.service"}},
		{{Name: "CSF", Service: "csf.service"}},
	} {
		m := gateMock()
		m.Services["ufw.service"] = false
		m.Files["/etc/ufw/ufw.conf"] = []byte("ENABLED=no\n") // installed and off
		m.RunHook = func(name string, _ []string) (executor.Result, bool) {
			return executor.Result{}, name == "iptables-save"
		}
		m.Env["NFTBAN_TAKEOVER"] = "1"
		if stop, _, _ := takeoverGate(m, &phaseData{conflicts: cs, sshPorts: []int{22}}, newTestLogger(t)); stop {
			t.Fatalf("UFW off, another firewall (%+v), no container runtime: must proceed as before", cs)
		}
	}
}
