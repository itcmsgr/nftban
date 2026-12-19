// =============================================================================
// NFTBan v1.78 - Kernel Validator Command
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftban-validate"
// meta:type="cmd"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-05"
// meta:description="Production kernel validator binary for CLI integration"
// meta:inventory.files="cmd/nftban-validate/main.go"
// meta:inventory.binaries="nftban-validate"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
//
// Usage:
//   nftban-validate          # Human-readable output
//   nftban-validate --json   # Machine-readable JSON output
//   nftban-validate --infrastructure   # v1.241: READY / INFRASTRUCTURE_MISSING / EMERGENCY_RULESET_ACTIVE / INFRASTRUCTURE_UNINSPECTABLE (exit 0/10/11/12)
//
// Exit Codes:
//   0 = PROTECTED   - All validation checks passed
//   1 = DEGRADED    - Partial protection, some checks failed
//   2 = DOWN        - No viable protection detected
//   3 = ERROR       - Validation failed (nft unavailable, etc.)
//
// This binary is called by `nftban status` for authoritative kernel state.
// CRITICAL: This binary is ZERO-SIDE-EFFECT. Never writes files or modifies nft.
//
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"time"

	"github.com/itcmsgr/nftban/internal/ruleset"
	"github.com/itcmsgr/nftban/internal/validator"
	"github.com/itcmsgr/nftban/pkg/version"
)

func main() {
	jsonOutput := flag.Bool("json", false, "Output JSON instead of summary")
	showVersion := flag.Bool("version", false, "Print version and exit")
	infra := flag.Bool("infrastructure", false, "Print the base-infrastructure state (READY, INFRASTRUCTURE_MISSING, EMERGENCY_RULESET_ACTIVE, INFRASTRUCTURE_UNINSPECTABLE) and exit 0/10/11/12")
	flag.Parse()

	// PR v1.100.4 H1.1 — --version short-circuits before we touch the
	// kernel. Zero side-effects (the binary's invariant per file
	// header). Output is the canonical `pkg/version.Line` shape so
	// release/audit tooling can grep a stable format.
	if *showVersion {
		fmt.Println(version.Line("nftban-validate"))
		os.Exit(0)
	}

	// Create context with timeout
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	// v1.241 (BOOT-RULESET-LOAD-FAILURE): the decision nftban-boot-content makes before
	// loading set contents: are the NFTBan tables there with enforcing input/forward base
	// chains in both families? One line on stdout, the state in the exit code (read-only).
	if *infra {
		state, detail := validator.SyncInfrastructure(ctx)
		fmt.Printf("%s\t%s\n", state, detail)
		os.Exit(infraExitCode(state))
	}

	// v1.237: restoration check after a failed boot-content load (validator cannot import it).
	ruleset.RegisterBootContentVerifier()

	// Run validation
	result, err := validator.ValidateKernel(ctx)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Validation error: %v\n", err)
		os.Exit(3)
	}

	if *jsonOutput {
		data, err := result.ToJSON()
		if err != nil {
			fmt.Fprintf(os.Stderr, "JSON error: %v\n", err)
			os.Exit(3)
		}
		fmt.Println(string(data))
	} else {
		result.PrintSummary()
	}

	os.Exit(result.ExitCode())
}

// infraExitCode maps the infrastructure state to the --infrastructure exit code (kept apart
// from the validation exit codes 0-3).
func infraExitCode(s validator.InfraState) int {
	switch s {
	case validator.InfraReady:
		return 0
	case validator.InfraMissing:
		return 10
	case validator.InfraEmergency:
		return 11
	default:
		return 12
	}
}
