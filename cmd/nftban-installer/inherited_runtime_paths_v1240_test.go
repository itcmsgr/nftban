// =============================================================================
// NFTBan v1.240 - installer ignores runtime-path overrides inherited from an older CLI
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="inherited_runtime_paths_v1240_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-05"
// meta:description="OBS-UPDATE-PATH-CONVERGENCE-UNVERIFIED-SRV1-NFTBAN-UPDATE: a v1.238.x `nftban update` exports NFTBAN_PLAN_GENERATION_FILE=/run/nftban/convergence-generation and NFTBAN_PLAN_RECORD_DIR=/run/nftban; through dnf/apt and the scriptlet they reached the v1.239 installer, whose rebuild wrote the generation to the old path while the convergence leg read /run/nftban-writers/convergence-generation: UNKNOWN -> UNVERIFIED (reproduced on f2-u2204). Asserts scrubInheritedRuntimePaths unsets both (so children such as `nftban firewall rebuild` use the package default), reports what it removed, leaves unrelated NFTBAN_* variables alone, and the variable list covers the path switchop reads."
// meta:input="t.Setenv"
// meta:output="t.Errorf on a variable left set or an unrelated one removed"
// meta:depends="testing,os,os/exec,strings"
// meta:inventory.files="cmd/nftban-installer/main.go"
// meta:inventory.binaries="sh"
// meta:inventory.env_vars="NFTBAN_PLAN_GENERATION_FILE,NFTBAN_PLAN_RECORD_DIR,NFTBAN_TAKEOVER"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"os"
	"os/exec"
	"strings"
	"testing"
)

func TestScrubInheritedRuntimePaths(t *testing.T) {
	// The values a v1.238.4 CLI exports (lib/module_authority.sh at v1.238.4).
	t.Setenv("NFTBAN_PLAN_GENERATION_FILE", "/run/nftban/convergence-generation")
	t.Setenv("NFTBAN_PLAN_RECORD_DIR", "/run/nftban")
	t.Setenv("NFTBAN_TAKEOVER", "1")

	removed := scrubInheritedRuntimePaths()
	if strings.Join(removed, ",") != "NFTBAN_PLAN_GENERATION_FILE,NFTBAN_PLAN_RECORD_DIR" {
		t.Errorf("removed = %v, want both plan path variables", removed)
	}
	for _, k := range []string{"NFTBAN_PLAN_GENERATION_FILE", "NFTBAN_PLAN_RECORD_DIR"} {
		if v, ok := os.LookupEnv(k); ok {
			t.Errorf("%s still set (%q): the rebuild child would write under the old path", k, v)
		}
	}
	if os.Getenv("NFTBAN_TAKEOVER") != "1" {
		t.Error("an unrelated NFTBAN_* variable was removed")
	}
	// A child started by the installer (the executor inherits os.Environ) sees neither.
	out, err := exec.Command("sh", "-c", `printf '%s|%s' "${NFTBAN_PLAN_GENERATION_FILE-unset}" "${NFTBAN_PLAN_RECORD_DIR-unset}"`).Output()
	if err != nil {
		t.Fatalf("child: %v", err)
	}
	if string(out) != "unset|unset" {
		t.Errorf("child environment = %q, want unset|unset", out)
	}
	// Nothing set: nothing reported.
	if r := scrubInheritedRuntimePaths(); len(r) != 0 {
		t.Errorf("second call removed %v, want nothing", r)
	}
}
