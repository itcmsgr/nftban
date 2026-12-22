// =============================================================================
// NFTBan - Metrics Export Command
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="cmd_metrics"
// meta:type="go"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2025-10-26"
// meta:description="One-off Prometheus text export to an explicit file (as of v1.241 never nftban.prom: the unified exporter is its only writer); evidence snapshots"
// meta:input="Subcommand (export -o <file>, evidence, evidence-json)"
// meta:output="Prometheus metrics file named by --output"
// meta:depends="github.com/itcmsgr/nftban/internal/metrics,github.com/itcmsgr/nftban/internal/nftbanconf"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars="NFTBAN_METRICS_FILE,NFTBAN_DATA_DIR,NFTBAN_LOG_DIR"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/itcmsgr/nftban/internal/metrics"
	"github.com/itcmsgr/nftban/internal/nftbanconf"
)

// cmdMetrics handles the metrics command family
func cmdMetrics(action string, cfg *nftbanconf.Config) error {
	switch action {
	case "evidence", "snapshot":
		return cmdMetricsEvidence()
	case "evidence-json", "snapshot-json":
		return cmdMetricsEvidenceJSON()
	case "export":
		// existing Prometheus textfile export — falls through below
	default:
		return fmt.Errorf("unknown metrics action: %s (use 'export', 'evidence', or 'evidence-json')", action)
	}

	// v1.241 G1 (metrics reconciliation): the published nftban.prom has ONE writer, the
	// unified exporter (nftban-unified-exporter.timer: flock + mktemp + mv). This command
	// replaced that file whole, without the lock, and erased the shell's series. It now
	// writes only an explicit one-off file (--output/-o or NFTBAN_METRICS_FILE), never a
	// file named nftban.prom, and (D18) only a new .prom file in <data>/exports.
	outputFile := os.Getenv("NFTBAN_METRICS_FILE")

	// Get state and log dirs from config
	stateDir := cfg.DataDir
	logDir := cfg.LogDir

	// Allow environment override
	if envState := os.Getenv("NFTBAN_DATA_DIR"); envState != "" {
		stateDir = envState
	}
	exportsDir := filepath.Join(stateDir, "exports") // before --state-dir, which names an input
	if envLog := os.Getenv("NFTBAN_LOG_DIR"); envLog != "" {
		logDir = envLog
	}

	// Parse flags for output file override
	for i := 0; i < len(os.Args); i++ {
		arg := os.Args[i]
		if (arg == "--output" || arg == "-o") && i+1 < len(os.Args) {
			outputFile = os.Args[i+1]
			i++
		} else if arg == "--state-dir" && i+1 < len(os.Args) {
			stateDir = os.Args[i+1]
			i++
		} else if arg == "--log-dir" && i+1 < len(os.Args) {
			logDir = os.Args[i+1]
			i++
		}
	}

	outputFile, err := checkExportTarget(outputFile, exportsDir)
	if err != nil {
		return err
	}

	// Create collector
	collector := metrics.NewCollector(outputFile, stateDir, logDir)

	// Collect metrics
	if err := collector.Collect(); err != nil {
		return fmt.Errorf("failed to collect metrics: %w", err)
	}

	fmt.Printf("Metrics exported successfully to %s\n", outputFile)
	return nil
}

// publishedPromName is the file the unified exporter publishes for the node_exporter
// textfile collector (NFTBAN_PROMETHEUS_OUTPUT_FILE default).
const publishedPromName = "nftban.prom"

// exportName is the name rule of a user-named export (D18), the same as the shell's
// nftban_path_get_safe_output; the length limit is checked beside it.
var exportName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]*\.prom$`)

// checkExportTarget returns the file to write. It refuses an empty target and any file named
// nftban.prom (v1.241 G1): that file has one writer, the unified exporter. As of v1.241 (D18) the
// target is a new .prom file directly in exportsDir (root-owned), given as a file name or as the
// full path; a name that breaks a rule is refused, never changed, and nothing is overwritten.
func checkExportTarget(outputFile, exportsDir string) (string, error) {
	if outputFile == "" {
		return "", fmt.Errorf("metrics export needs an output file (--output <file>): as of v1.241 it no longer writes %s; nftban-unified-exporter.timer is the only writer of that file", publishedPromName)
	}
	if filepath.Base(filepath.Clean(outputFile)) == publishedPromName {
		return "", fmt.Errorf("refused: %s is written only by nftban-unified-exporter.timer (as of v1.241); give another file name for a one-off export", outputFile)
	}
	name := outputFile
	if strings.Contains(outputFile, "/") {
		if filepath.Dir(outputFile) != filepath.Clean(exportsDir) {
			return "", fmt.Errorf("refused: %q: an export is written only directly in %s; give a file name, for example --output oneoff.prom", outputFile, exportsDir)
		}
		name = filepath.Base(outputFile)
	}
	if len(name) > 128 || !exportName.MatchString(name) {
		return "", fmt.Errorf("refused: %q: a file name has at most 128 letters, digits, dots, hyphens or underscores, starts with a letter or digit and ends in .prom", outputFile)
	}
	target := filepath.Join(exportsDir, name)
	if _, err := os.Lstat(target); err == nil {
		return "", fmt.Errorf("refused: %s already exists; it is not overwritten", target)
	} else if !os.IsNotExist(err) {
		return "", fmt.Errorf("refused: cannot check %s: %w", target, err)
	}
	return target, nil
}

// v1.87 M87-9: Evidence snapshot commands
func cmdMetricsEvidence() error {
	ctx := context.Background()
	snap, err := metrics.CollectEvidenceSnapshot(ctx)
	if err != nil {
		return fmt.Errorf("failed to collect evidence: %w", err)
	}
	metrics.RenderHuman(snap, os.Stdout)
	return nil
}

func cmdMetricsEvidenceJSON() error {
	ctx := context.Background()
	snap, err := metrics.CollectEvidenceSnapshot(ctx)
	if err != nil {
		return fmt.Errorf("failed to collect evidence: %w", err)
	}
	data, err := metrics.RenderJSON(snap)
	if err != nil {
		return fmt.Errorf("failed to render JSON: %w", err)
	}
	fmt.Println(string(data))
	return nil
}
