// =============================================================================
// NFTBan v1.240 - installer drops bash functions exported by an older CLI
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="inherited_exported_functions_v1240_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-06"
// meta:description="OBS-UPDATE-PATH-CONVERGENCE-UNVERIFIED-SRV1-NFTBAN-UPDATE, second channel: a v1.238.x `nftban update` exports nftban_plan_txn_commit and the other module_authority.sh functions (BASH_FUNC_<name>%%). v1.239 cmd_firewall.sh then skipped loading its own module_authority.sh and the rebuild ran the old function, whose default is /run/nftban/convergence-generation: UNVERIFIED with the path variables already unset (f2-u2204 2026-12-06). Asserts scrubInheritedExportedFunctions removes every BASH_FUNC_*%% entry, reports it, leaves other variables alone, and that a bash child no longer has the function."
// meta:input="t.Setenv"
// meta:output="t.Errorf on an exported function left in the environment or an unrelated variable removed"
// meta:depends="testing,os,os/exec,strings"
// meta:inventory.files="cmd/nftban-installer/main.go"
// meta:inventory.binaries="bash"
// meta:inventory.env_vars="BASH_FUNC_nftban_plan_txn_commit%%,BASH_FUNC_nftban_module_effective_enabled%%,NFTBAN_TAKEOVER"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/logging"
)

// v1.242 UPDATE-05: one console line with the count, every name in the log file.
func TestIgnoredInheritedIsOneConsoleLine(t *testing.T) {
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	old := os.Stdout
	os.Stdout = w
	path := filepath.Join(t.TempDir(), "installer.log")
	log := logging.New(path, false)
	logIgnoredInherited(log, "shell function(s)", []string{"BASH_FUNC_a%%", "BASH_FUNC_b%%", "BASH_FUNC_c%%"})
	logIgnoredInherited(log, "runtime path(s)", nil)
	log.Close()
	os.Stdout = old
	_ = w.Close()
	con, _ := io.ReadAll(r)
	if n := strings.Count(string(con), "\n"); n != 1 || !strings.Contains(string(con), "ignored 3 shell function(s)") {
		t.Errorf("console = %q, want one line with the count 3", con)
	}
	if strings.Contains(string(con), "BASH_FUNC_") {
		t.Errorf("console names functions: %q", con)
	}
	file, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"BASH_FUNC_a%%", "BASH_FUNC_b%%", "BASH_FUNC_c%%"} {
		if !strings.Contains(string(file), k) {
			t.Errorf("log file lacks %s", k)
		}
	}
}

func TestScrubInheritedExportedFunctions(t *testing.T) {
	if _, err := exec.LookPath("bash"); err != nil {
		t.Skip("bash not available")
	}
	// The shape bash gives `export -f nftban_plan_txn_commit` in v1.238.4 (default path baked in).
	t.Setenv("BASH_FUNC_nftban_plan_txn_commit%%",
		`() {  local gf="${NFTBAN_PLAN_GENERATION_FILE:-/run/nftban/convergence-generation}"; echo "OLD:$gf"
}`)
	t.Setenv("BASH_FUNC_nftban_module_effective_enabled%%", `() {  return 0
}`)
	t.Setenv("NFTBAN_TAKEOVER", "1")

	// Before the scrub the child really sees the old function (the test exercises the channel).
	pre, err := exec.Command("bash", "-c", `declare -F nftban_plan_txn_commit >/dev/null && nftban_plan_txn_commit || echo ABSENT`).Output()
	if err != nil {
		t.Fatalf("child before scrub: %v", err)
	}
	if strings.TrimSpace(string(pre)) != "OLD:/run/nftban/convergence-generation" {
		t.Fatalf("precondition: child before scrub printed %q, want the old function's output", pre)
	}

	removed := scrubInheritedExportedFunctions()
	got := strings.Join(removed, ",")
	for _, want := range []string{"BASH_FUNC_nftban_plan_txn_commit%%", "BASH_FUNC_nftban_module_effective_enabled%%"} {
		if !strings.Contains(got, want) {
			t.Errorf("removed = %v, missing %s", removed, want)
		}
	}
	for _, kv := range os.Environ() {
		if strings.HasPrefix(kv, "BASH_FUNC_") {
			t.Errorf("exported function still in the environment: %.60s", kv)
		}
	}
	if os.Getenv("NFTBAN_TAKEOVER") != "1" {
		t.Error("an unrelated NFTBAN_* variable was removed")
	}

	// A child started by the installer (the executor inherits os.Environ) has no such function.
	out, err := exec.Command("bash", "-c", `declare -F nftban_plan_txn_commit nftban_module_effective_enabled >/dev/null && echo PRESENT || echo ABSENT`).Output()
	if err != nil {
		t.Fatalf("child after scrub: %v", err)
	}
	if strings.TrimSpace(string(out)) != "ABSENT" {
		t.Errorf("child after scrub = %q, want ABSENT", out)
	}
	if r := scrubInheritedExportedFunctions(); len(r) != 0 {
		t.Errorf("second call removed %v, want nothing", r)
	}
}
