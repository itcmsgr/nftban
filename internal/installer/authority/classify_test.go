// =============================================================================
// NFTBan v1.73 - Installer Authority Classification Tests
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-authority-classify-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-04"
// meta:description="Tests for authority decision tree"
// meta:inventory.files="internal/installer/authority/classify_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package authority

import (
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
)

func newTestLogger() *logging.Logger {
	return logging.New("/dev/null", false)
}

// authoritativeMock returns a MockExecutor pre-wired with table+chain+daemon
// all present. PR-22B tightened IsNftbanAuthoritative to require all three.
func authoritativeMock() *executor.MockExecutor {
	m := executor.NewMockExecutor()
	m.NftTables["ip:nftban"] = true
	m.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 0}
	m.Services[NftbanDaemonUnit] = true
	return m
}

func TestClassify_Update(t *testing.T) {
	decision := Classify(authoritativeMock(), nil, detect.PanelNone, newTestLogger())
	if decision != Update {
		t.Errorf("decision = %s, want UPDATE", decision)
	}
}

func TestClassify_Update_WithConflicts(t *testing.T) {
	// UPDATE takes priority even if conflicts exist
	mock := authoritativeMock()
	conflicts := []detect.Conflict{{Name: "firewalld", Active: true}}
	decision := Classify(mock, conflicts, detect.PanelNone, newTestLogger())
	if decision != Update {
		t.Errorf("decision = %s, want UPDATE (table+chain+daemon exist, ignoring conflicts)", decision)
	}
}

func TestClassify_Fresh(t *testing.T) {
	mock := executor.NewMockExecutor()
	// No NFTBan table, no daemon, no conflicts
	decision := Classify(mock, nil, detect.PanelNone, newTestLogger())
	if decision != Fresh {
		t.Errorf("decision = %s, want FRESH", decision)
	}
}

// v1.242 (owner 2026-12-28): another firewall always means ABORT on a new installation; neither the
// variables nor a control panel change that.
func TestClassify_OtherFirewallAlwaysAborts(t *testing.T) {
	for _, panel := range []detect.PanelType{detect.PanelNone, detect.PanelCPanel} {
		mock := executor.NewMockExecutor()
		mock.Env["NFTBAN_TAKEOVER"] = "1"
		mock.Env["NFTBAN_PANEL_AUTO_TAKEOVER"] = "1"
		for _, n := range []string{"UFW", "firewalld", "CSF", "iptables"} {
			if d := Classify(mock, []detect.Conflict{{Name: n, Active: true}}, panel, newTestLogger()); d != Abort {
				t.Errorf("%s, panel %s: decision = %s, want ABORT", n, panel, d)
			}
		}
	}
}

func TestClassify_Abort(t *testing.T) {
	mock := executor.NewMockExecutor()

	conflicts := []detect.Conflict{{Name: "CSF", Active: true}}
	decision := Classify(mock, conflicts, detect.PanelNone, newTestLogger())
	if decision != Abort {
		t.Errorf("decision = %s, want ABORT (conflicts, no approval)", decision)
	}
}

// PR-22B: orphan ip nftban table WITHOUT active daemon (crashed prior
// install) must NOT classify as Update. It used to slip through the
// legacy predicate and cause phaseSwitch to skip emergency SSH injection.
// The new predicate routes this case to Ambiguous.
func TestClassify_Ambiguous_OrphanTable(t *testing.T) {
	mock := executor.NewMockExecutor()
	mock.NftTables["ip:nftban"] = true
	mock.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 0}
	// Daemon NOT active.

	decision := Classify(mock, nil, detect.PanelNone, newTestLogger())
	if decision != Ambiguous {
		t.Errorf("decision = %s, want AMBIGUOUS (orphan table without active daemon) — PR-22B audit fix", decision)
	}
}

// PR-22B: daemon-up without the ip nftban table also triggers Ambiguous.
// Symmetric case to the orphan-table one.
func TestClassify_Ambiguous_DaemonWithoutTable(t *testing.T) {
	mock := executor.NewMockExecutor()
	mock.Services[NftbanDaemonUnit] = true
	// No table.

	decision := Classify(mock, nil, detect.PanelNone, newTestLogger())
	if decision != Ambiguous {
		t.Errorf("decision = %s, want AMBIGUOUS (daemon active without kernel table)", decision)
	}
}

// Table without chain → not authoritative, but no daemon either; table
// presence alone is still an orphan artifact → Ambiguous (PR-22B). Prior
// behaviour was Fresh, which hid the orphan from the operator.
func TestClassify_Ambiguous_TableWithoutChain(t *testing.T) {
	mock := executor.NewMockExecutor()
	mock.NftTables["ip:nftban"] = true
	mock.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 1, Stderr: "no such chain"}

	decision := Classify(mock, nil, detect.PanelNone, newTestLogger())
	if decision != Ambiguous {
		t.Errorf("decision = %s, want AMBIGUOUS (table without chain is orphan) — PR-22B audit fix", decision)
	}
}

// v1.235 (owner 2026-10-10): a leftover NFTBan table is not consent to take over an active
// firewall. Measured on f2-p8-u2604: orphan `table ip nftban` + active unapproved UFW was
// AMBIGUOUS and COMMITTED the NFTBan ruleset next to UFW. Conflicts are decided first.
func TestClassify_OrphanArtifactsDoNotOverrideUnapprovedConflict(t *testing.T) {
	for name, setup := range map[string]func(m *executor.MockExecutor){
		"orphan table":         func(m *executor.MockExecutor) { m.NftTables["ip:nftban"] = true },
		"daemon without table": func(m *executor.MockExecutor) { m.Services[NftbanDaemonUnit] = true },
	} {
		mock := executor.NewMockExecutor()
		setup(mock)
		conflicts := []detect.Conflict{{Name: "UFW", Active: true}}
		if d := Classify(mock, conflicts, detect.PanelNone, newTestLogger()); d != Abort {
			t.Errorf("%s + unapproved UFW: decision = %s, want ABORT", name, d)
		}
		// The repair of a previously authorized installation (f2-p8-u2604: upgrade interrupted
		// after a takeover; UFW's iptables-nft tables still loaded) proceeds; approval still wins.
		if d := ClassifyWithPriorGrant(mock, conflicts, detect.PanelNone, true, newTestLogger()); d != Ambiguous {
			t.Errorf("%s + conflict + prior grant: decision = %s, want AMBIGUOUS (repair)", name, d)
		}
	}
	// No orphan artifact: a prior grant alone never bypasses the refusal.
	if d := ClassifyWithPriorGrant(executor.NewMockExecutor(), []detect.Conflict{{Name: "UFW", Active: true}},
		detect.PanelNone, true, newTestLogger()); d != Abort {
		t.Errorf("conflict + prior grant, no artifact: decision = %s, want ABORT", d)
	}
}

// PR-22B regression guard: IsNftbanAuthoritative must require ALL THREE
// (table + chain + daemon). Drop any one and the predicate must return
// false.
func TestIsNftbanAuthoritative_RequiresAllThree(t *testing.T) {
	// Baseline — all three present.
	if !IsNftbanAuthoritative(authoritativeMock()) {
		t.Fatal("baseline authoritativeMock must satisfy the predicate")
	}

	// Drop table.
	m1 := authoritativeMock()
	m1.NftTables["ip:nftban"] = false
	if IsNftbanAuthoritative(m1) {
		t.Error("predicate must return false when table is missing")
	}

	// Drop chain (exit code non-zero).
	m2 := authoritativeMock()
	m2.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 1}
	if IsNftbanAuthoritative(m2) {
		t.Error("predicate must return false when chain probe fails")
	}

	// Drop daemon.
	m3 := authoritativeMock()
	m3.Services[NftbanDaemonUnit] = false
	if IsNftbanAuthoritative(m3) {
		t.Error("predicate must return false when daemon is inactive (PR-22B tightening)")
	}
}
