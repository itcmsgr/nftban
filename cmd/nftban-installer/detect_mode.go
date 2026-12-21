// =============================================================================
// NFTBan - installer detect-external mode (v1.241 C2)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="detect_mode"
// meta:type="package"
// meta:version="1.241.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="--detect-external: read-only terminal mode that prints the extfw.Detect result (the one external-firewall classifier the installer uses) as JSON, with a verdict and the per-table classes, so that `nftban enable` and `nftban health` read the same facts. No logger, no lock, no state, no directory."
// meta:inventory.files=""
// meta:inventory.binaries="nft,iptables-save,systemctl"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================

package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"sort"
	"strings"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/extfw"
)

// Detect-external verdicts. Enable refuses on conflict and unknown; health reports them.
const (
	detectVerdictConflict    = "conflict"    // iptables rules that are not a container runtime's own
	detectVerdictUnknown     = "unknown"     // a runtime-candidate table could not be read
	detectVerdictCoexistence = "coexistence" // every rule-carrying table belongs to a container runtime
	detectVerdictEmpty       = "empty"       // no iptables rules (or no iptables / nft binary)
)

// detectAllowedFlags is the strict allowlist for --detect-external.
var detectAllowedFlags = map[string]bool{"detect-external": true, "json": true}

type detectReport struct {
	Verdict string `json:"verdict"`
	// ConflictTables names the tables classified foreign or unknown (the cause of a refusal).
	ConflictTables []string               `json:"conflict_tables,omitempty"`
	Result         *extfw.DetectionResult `json:"result"`
}

// detectVerdict derives the verdict from one Detect result. UNKNOWN wins over a conflict so an
// unreadable table is never reported as anything decided.
func detectVerdict(res *extfw.DetectionResult) string {
	switch {
	case res.Unknown:
		return detectVerdictUnknown
	case res.RulesConflict():
		return detectVerdictConflict
	case len(res.Coexistence) > 0:
		return detectVerdictCoexistence
	}
	return detectVerdictEmpty
}

// buildDetectReport runs the classifier once and assembles the report. Read-only.
func buildDetectReport(exec executor.Executor) detectReport {
	res := extfw.Detect(exec, nil)
	rep := detectReport{Verdict: detectVerdict(res), Result: res}
	for _, t := range res.Tables {
		if t.Class == "foreign" || t.Class == "unknown" {
			rep.ConflictTables = append(rep.ConflictTables, t.Table+" ("+t.Class+")")
		}
	}
	sort.Strings(rep.ConflictTables)
	return rep
}

// validateDetectInvocation refuses any flag beyond the allowlist.
func validateDetectInvocation() {
	var offenders []string
	flag.Visit(func(f *flag.Flag) {
		if !detectAllowedFlags[f.Name] {
			offenders = append(offenders, "--"+f.Name)
		}
	})
	if len(offenders) > 0 {
		sort.Strings(offenders)
		fmt.Fprintf(os.Stderr, "ERROR: --detect-external is incompatible with: %s\n", strings.Join(offenders, " "))
		os.Exit(2)
	}
}

// runDetectExternal is a TERMINAL, READ-ONLY mode, dispatched before logging.New() and before
// the installer lock: it constructs no logger, takes no lock, creates no directory and writes no
// state. It prints one JSON document and exits 0; the verdict is in the document.
func runDetectExternal(exec executor.Executor, w io.Writer) int {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	if err := enc.Encode(buildDetectReport(exec)); err != nil {
		fmt.Fprintf(os.Stderr, "ERROR: --detect-external: %v\n", err)
		return 1
	}
	return 0
}
