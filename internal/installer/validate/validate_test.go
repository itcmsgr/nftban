// =============================================================================
// NFTBan v1.73 - Installer Validate Tests
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-validate-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-04"
// meta:description="Tests for post-install assertions and authority file write"
// meta:inventory.files="internal/installer/validate/validate_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package validate

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/authority"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
)

func newTestLogger() *logging.Logger {
	return logging.New("/dev/null", false)
}

// seedReadyLogretention makes the logretention_policy_ready assertion PASS in a
// mock-executor test: it points NFTBAN_LR_MAIN at a valid non-empty 0644 policy
// with a matching generated-state record (=> READY_GENERATED, no suricata key so
// suricata is not applicable) and stubs the logrotate validator so the check does
// not require logrotate. Restored on cleanup.
func seedReadyLogretention(t *testing.T) {
	t.Helper()
	d := t.TempDir()
	p := filepath.Join(d, "nftban")
	body := "/var/log/nftban/bans.log {\n    daily\n    rotate 7\n    size 10M\n}\n"
	if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
	_ = os.Chmod(p, 0o644) // defeat umask so the mode==0644 readiness check holds
	sum := sha256.Sum256([]byte(body))
	st := fmt.Sprintf(`{"active_policy_hashes":{"nftban":%q}}`, hex.EncodeToString(sum[:]))
	s := filepath.Join(d, "state.json")
	if err := os.WriteFile(s, []byte(st), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("NFTBAN_LR_MAIN", p)
	t.Setenv("NFTBAN_LR_STATE", s)
	t.Setenv("NFTBAN_LR_SURICATA", filepath.Join(d, "absent-suricata")) // not applicable
	t.Setenv("NFTBAN_LR_TEMPLATE", filepath.Join(d, "absent-template"))
	old := readinessValidator
	readinessValidator = func([]string) (string, error) { return "ok", nil }
	t.Cleanup(func() { readinessValidator = old })
}

// seedNftbanConfContent returns a byte slice that satisfies PR-P2-6
// config_integrity_ok checks for nftban.conf: >= 256 bytes AND contains
// REUSE-IgnoreStart
// the SPDX-License-Identifier token.
// REUSE-IgnoreEnd
func seedNftbanConfContent() []byte {
// REUSE-IgnoreStart
	body := "# SPDX-License-Identifier: MPL-2.0\n# NFTBan operator config\n"
// REUSE-IgnoreEnd
	for len(body) < 400 {
		body += "# filler line\n"
	}
	return []byte(body)
}

// seedNftablesConfContent returns a byte slice that satisfies PR-P2-6
// config_integrity_ok checks for nftables.conf: >= 512 bytes AND
// contains both "#!/usr/sbin/nft" and "table ip nftban".
func seedNftablesConfContent() []byte {
// REUSE-IgnoreStart
	body := "#!/usr/sbin/nft -f\n# SPDX-License-Identifier: MPL-2.0\ntable ip nftban { }\n"
// REUSE-IgnoreEnd
	for len(body) < 700 {
		body += "# filler line\n"
	}
	return []byte(body)
}

// seedCompletePayloadInventory populates the mock with every destination
// required by payload.VerifyInventory so assertPayloadInventory passes.
// Tests that want to exercise the inventory failure path can simply omit
// this helper or delete specific entries after calling it.
func seedCompletePayloadInventory(mock *executor.MockExecutor) {
	mock.Files["/usr/sbin/nftban"] = []byte("x")
	mock.Files["/usr/lib/nftban/bin/nftban-core"] = []byte("x")
	mock.Files["/usr/lib/nftban/bin/nftband"] = []byte("x")
	mock.Files["/usr/lib/nftban/bin/nftban-validate"] = []byte("x")
	mock.Files["/usr/lib/nftban/bin/nftban-installer"] = []byte("x")
	mock.Files["/usr/lib/nftban/VERSION"] = []byte("1.98.2\n")
	// PR-P2-6: content must also satisfy config_integrity_ok — minimum
	// size + required-header tokens. Build fixtures above the floor.
	mock.Files["/etc/nftban/nftban.conf"] = seedNftbanConfContent()
	mock.Files["/etc/nftban/nftables.conf"] = seedNftablesConfContent()
	mock.Files["/etc/logrotate.d/nftban"] = []byte("x")
	// Shell dirs must exist AND contain at least one file — mock.FileExists
	// checks Files+Dirs; dirIsEmpty in payload.VerifyInventory opens the
	// real FS, so we use a tmpdir-backed approach in tests that care about
	// emptiness. For happy-path tests the Dirs marker is sufficient.
	for _, d := range []string{
		"/usr/lib/nftban/cli",
		"/usr/lib/nftban/core",
		"/usr/lib/nftban/lib",
		"/usr/lib/nftban/helpers",
		"/usr/lib/nftban/data",
		"/usr/lib/nftban/health",
	} {
		mock.Dirs[d] = true
	}
	// PR26.1: gatherer requires systemctl for FAILED-UNIT-POSTINSTALL-001
	// enumeration. Default exit-0 + empty stdout from MockExecutor means
	// "no failed nftban units" — happy path. Without this seeding the
	// gatherer fails closed (correct production behavior, but not the
	// scenario these existing happy-path tests exercise).
	mock.ExistingCommands["systemctl"] = true
	// v1.135: RunAssertions now includes core_timers_active_or_scheduled_ok —
	// mark the critical maintenance timer enabled+active so the happy-path mock
	// stays "all passing" (mirrors the payload_inventory_ok seeding pattern).
	mock.Services["nftban-maintenance.timer"] = true
	mock.ServicesEnabled["nftban-maintenance.timer"] = true
}

func TestRunAssertions_AllPass(t *testing.T) {
	seedReadyLogretention(t)
	mock := executor.NewMockExecutor()
	mock.Services["nftables"] = true
	mock.Services["nftband.service"] = true
	mock.NftTables["ip:nftban"] = true
	mock.NftTables["ip6:nftban"] = true
	mock.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 0}
	mock.NftSets["ip:nftban:tcp_ports_in"] = "elements = { 22, 80, 443 }"
	mock.NftSets["ip6:nftban:tcp_ports_in"] = "elements = { 22, 80, 443 }"
	mock.Files["/var/lib/nftban/state/install_state"] = []byte("COMMITTED")
	seedCompletePayloadInventory(mock)

	results := RunAssertions(mock, 22, newTestLogger())

	if !AllPassed(results) {
		failed := FailedNames(results)
		t.Errorf("expected all assertions to pass, failed: %v", failed)
	}
}

// TestRunAssertions_LogretentionPolicyNotReady_Fails (v1.222.0 DELTA-L1):
// a clean install where generation AND the template fallback both failed leaves
// no active policy. Everything else passes, but logretention_policy_ready must
// FAIL so the verdict is DEGRADED, never a false-clean COMMITTED.
func TestRunAssertions_LogretentionPolicyNotReady_Fails(t *testing.T) {
	d := t.TempDir()
	t.Setenv("NFTBAN_LR_MAIN", filepath.Join(d, "no-such-policy")) // absent -> NOT_READY
	t.Setenv("NFTBAN_LR_STATE", filepath.Join(d, "no-state"))
	old := readinessValidator
	readinessValidator = func([]string) (string, error) { return "ok", nil }
	t.Cleanup(func() { readinessValidator = old })

	mock := executor.NewMockExecutor()
	mock.Services["nftables"] = true
	mock.Services["nftband.service"] = true
	mock.NftTables["ip:nftban"] = true
	mock.NftTables["ip6:nftban"] = true
	mock.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 0}
	mock.NftSets["ip:nftban:tcp_ports_in"] = "elements = { 22, 80, 443 }"
	mock.NftSets["ip6:nftban:tcp_ports_in"] = "elements = { 22, 80, 443 }"
	mock.Files["/var/lib/nftban/state/install_state"] = []byte("COMMITTED")
	seedCompletePayloadInventory(mock)

	results := RunAssertions(mock, 22, newTestLogger())

	if AllPassed(results) {
		t.Fatal("expected DEGRADED: logretention_policy_ready must fail when no active policy exists")
	}
	var found bool
	for _, r := range results {
		if r.Name == "logretention_policy_ready" {
			found = true
			if r.Passed {
				t.Error("logretention_policy_ready should NOT pass with a missing policy")
			}
		}
	}
	if !found {
		t.Error("logretention_policy_ready assertion not present in the suite")
	}
}

// TestRunAssertions_PayloadInventoryMissing (R-3, issue #463): when a
// required canonical destination is absent (e.g. VERSION file missed by
// payload staging), the assertion suite must surface a FAIL — this is
// the pattern that would have caught the v1.98.1 P0.
func TestRunAssertions_PayloadInventoryMissing(t *testing.T) {
	mock := executor.NewMockExecutor()
	mock.Services["nftables"] = true
	mock.Services["nftband.service"] = true
	mock.NftTables["ip:nftban"] = true
	mock.NftTables["ip6:nftban"] = true
	mock.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 0}
	mock.NftSets["ip:nftban:tcp_ports_in"] = "elements = { 22 }"
	mock.NftSets["ip6:nftban:tcp_ports_in"] = "elements = { 22 }"
	mock.Files["/var/lib/nftban/state/install_state"] = []byte("COMMITTED")
	seedCompletePayloadInventory(mock)
	// Simulate the v1.98.1 bug: VERSION file is missing from staged payload.
	delete(mock.Files, "/usr/lib/nftban/VERSION")

	results := RunAssertions(mock, 22, newTestLogger())

	if AllPassed(results) {
		t.Fatal("expected payload_inventory_ok to fail when VERSION is missing")
	}
	var inventoryFailed bool
	for _, r := range results {
		if r.Name == "payload_inventory_ok" && !r.Passed {
			inventoryFailed = true
			if r.Detail == "" {
				t.Error("expected Detail to describe missing paths")
			}
		}
	}
	if !inventoryFailed {
		t.Errorf("payload_inventory_ok assertion was not present or not failed, got: %v", FailedNames(results))
	}
}

func TestRunAssertions_DaemonDown(t *testing.T) {
	mock := executor.NewMockExecutor()
	mock.Services["nftables"] = true
	mock.Services["nftband.service"] = false
	mock.NftTables["ip:nftban"] = true
	mock.NftTables["ip6:nftban"] = true
	mock.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 0}
	mock.NftSets["ip:nftban:tcp_ports_in"] = "elements = { 22 }"
	mock.NftSets["ip6:nftban:tcp_ports_in"] = "elements = { 22 }"
	mock.Files["/var/lib/nftban/state/install_state"] = []byte("COMMITTED")

	results := RunAssertions(mock, 22, newTestLogger())

	if AllPassed(results) {
		t.Error("expected some assertions to fail")
	}

	failed := FailedNames(results)
	found := false
	for _, name := range failed {
		if name == "daemon_active" {
			found = true
		}
	}
	if !found {
		t.Errorf("expected daemon_active to fail, got: %v", failed)
	}
}

func TestRunAssertions_EmergencyTable(t *testing.T) {
	mock := executor.NewMockExecutor()
	mock.Services["nftables"] = true
	mock.Services["nftband.service"] = true
	mock.NftTables["ip:nftban"] = true
	mock.NftTables["ip6:nftban"] = true
	mock.NftTables["inet:nftban_install_emergency"] = true // should fail
	mock.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 0}
	mock.NftSets["ip:nftban:tcp_ports_in"] = "elements = { 22 }"
	mock.NftSets["ip6:nftban:tcp_ports_in"] = "elements = { 22 }"
	mock.Files["/var/lib/nftban/state/install_state"] = []byte("COMMITTED")

	results := RunAssertions(mock, 22, newTestLogger())

	found := false
	for _, r := range results {
		if r.Name == "no_emergency_table" && !r.Passed {
			found = true
		}
	}
	if !found {
		t.Error("expected no_emergency_table assertion to fail")
	}
}

func TestRunAssertions_NoSSHPort(t *testing.T) {
	mock := executor.NewMockExecutor()
	mock.Services["nftables"] = true
	mock.Services["nftband.service"] = true
	mock.NftTables["ip:nftban"] = true
	mock.NftTables["ip6:nftban"] = true
	mock.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 0}
	mock.Files["/var/lib/nftban/state/install_state"] = []byte("COMMITTED")

	// sshPort=0 → skip SSH set check
	results := RunAssertions(mock, 0, newTestLogger())

	for _, r := range results {
		if r.Name == "ssh_in_set" && !r.Passed {
			t.Error("ssh_in_set should pass when sshPort=0")
		}
	}
}

func TestWriteAuthorityFiles(t *testing.T) {
	mock := executor.NewMockExecutor()

	WriteAuthorityFiles(mock, authority.Update, newTestLogger())

	data, err := mock.ReadFile("/var/lib/nftban/state/authority")
	if err != nil {
		t.Fatalf("expected authority file, got: %v", err)
	}
	if string(data) != "UPDATE\n" {
		t.Errorf("expected 'UPDATE\\n', got %q", string(data))
	}

	data, err = mock.ReadFile("/etc/nftban/.firewall_authority")
	if err != nil {
		t.Fatalf("expected legacy authority file, got: %v", err)
	}
	if string(data) != "nftban\n" {
		t.Errorf("expected 'nftban\\n', got %q", string(data))
	}
}

func TestWriteAuthorityFiles_Fresh(t *testing.T) {
	mock := executor.NewMockExecutor()

	WriteAuthorityFiles(mock, authority.Fresh, newTestLogger())

	data, err := mock.ReadFile("/var/lib/nftban/state/authority")
	if err != nil {
		t.Fatalf("expected authority file, got: %v", err)
	}
	if string(data) != "FRESH\n" {
		t.Errorf("expected 'FRESH\\n', got %q", string(data))
	}
}
