// =============================================================================
// NFTBan - NFT CLI Execution Layer
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nft_cli"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2025-10-26"
// meta:description="Centralized nft CLI command execution with timeout and error handling"
// meta:input="NFT commands"
// meta:output="Command results"
// meta:depends="os/exec"
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================

// Package sync provides nftables synchronization utilities
package setsync

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/procenv"
)

// =============================================================================
// Centralized NFT CLI Execution Layer
// =============================================================================
// Purpose: All nft CLI calls go through these helpers for:
// - Consistent timeout handling
// - Unified error handling with ignorable patterns
// - Logging and debugging
// - Future: metrics collection, rate limiting
// =============================================================================

// Default timeout for nft commands
const (
	nftTimeoutDefault = 30 * time.Second
	nftTimeoutFast    = 5 * time.Second
	nftTimeoutSlow    = 120 * time.Second
)

// Common ignorable error patterns
const (
	ErrFileExists       = "File exists"
	ErrIntervalOverlaps = "interval overlaps"
	ErrElementNotExist  = "element does not exist"
	ErrNoSuchFile       = "No such file or directory"
)

// runNft executes an nft command with default timeout
// Returns combined stdout+stderr output and error
func runNft(args ...string) ([]byte, error) {
	return runNftWithTimeout(nftTimeoutDefault, args...)
}

// runNftFast executes an nft command with fast timeout (5s)
// Use for simple queries like list, status checks
func runNftFast(args ...string) ([]byte, error) {
	return runNftWithTimeout(nftTimeoutFast, args...)
}

// runNftWithTimeout executes an nft command with specified timeout
func runNftWithTimeout(timeout time.Duration, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	cmd := procenv.CommandContext(ctx, "nft", args...)
	defer AttachSectionLock(cmd)()
	output, err := cmd.CombinedOutput()

	if err != nil {
		if ctx.Err() == context.DeadlineExceeded {
			return output, fmt.Errorf("nft command timed out after %v: %v", timeout, args)
		}
		return output, fmt.Errorf("nft %v failed: %w (output: %s)", args, err, string(output))
	}

	return output, nil
}

// runNftStream hands the output to read while nft runs, for listings that can be large.
func runNftStream(read func(io.Reader) error, args ...string) error {
	ctx, cancel := context.WithTimeout(context.Background(), nftTimeoutDefault)
	defer cancel()
	cmd := procenv.CommandContext(ctx, "nft", args...)
	defer AttachSectionLock(cmd)()
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("nft %v failed: %w", args, err)
	}
	rerr := read(out)
	if rerr != nil {
		cancel() // nft would wait for its reader
	} else {
		_, _ = io.Copy(io.Discard, out)
	}
	werr := cmd.Wait()
	if rerr != nil && stderr.Len() == 0 {
		return rerr
	}
	if werr != nil {
		return fmt.Errorf("nft %v failed: %w (output: %s)", args, werr, stderr.String())
	}
	return rerr
}

// runNftFile executes nft -f <file> with default timeout
func runNftFile(path string) ([]byte, error) {
	if WriteGate != nil {
		if err := WriteGate(); err != nil {
			return nil, err
		}
	}
	release, err := BeginWrite()
	if err != nil {
		return nil, err
	}
	defer release()
	return runNft("-f", path)
}

// isIgnorableNftError checks if an nft error output contains ignorable patterns
// Returns true if the error can be safely ignored
func isIgnorableNftError(output string, patterns ...string) bool {
	for _, pattern := range patterns {
		if strings.Contains(output, pattern) {
			return true
		}
	}
	return false
}

// runNftIgnoring executes nft and ignores specified error patterns
// Returns nil error if command succeeds OR if error matches any ignore pattern
func runNftIgnoring(ignorePatterns []string, args ...string) error {
	// Every caller adds or deletes elements: a write (v1.235 WriteGate).
	if WriteGate != nil {
		if err := WriteGate(); err != nil {
			return err
		}
	}
	release, err := BeginWrite()
	if err != nil {
		return err
	}
	defer release()
	output, err := runNft(args...)
	if err != nil {
		if isIgnorableNftError(string(output), ignorePatterns...) {
			return nil
		}
		return err
	}
	return nil
}

// =============================================================================
// Convenience Functions for Common Operations
// =============================================================================

// nftAddSet creates a set with the given definition
// Ignores "File exists" errors (set already exists)
func nftAddSet(family, table, setName, setDef string) error {
	args := []string{"add", "set", family, table, setName, setDef}
	return runNftIgnoring([]string{ErrFileExists}, args...)
}

// nftAddElement adds elements to a set
// Ignores "interval overlaps" errors (element already covered)
func nftAddElement(family, table, setName, elements string) error {
	args := []string{"add", "element", family, table, setName, elements}
	return runNftIgnoring([]string{ErrIntervalOverlaps, ErrFileExists}, args...)
}

// nftDeleteElement deletes elements from a set
// Ignores "element does not exist" and "No such file" errors
func nftDeleteElement(family, table, setName, elements string) error {
	args := []string{"delete", "element", family, table, setName, elements}
	return runNftIgnoring([]string{ErrElementNotExist, ErrNoSuchFile}, args...)
}

// nftDeleteElementExact deletes one element and reports an element that is not in the set
// as os.ErrNotExist (v1.236 F7). nftDeleteElement ignores "does not exist", which suits bulk
// deletes, but an unban must know whether it removed anything.
func nftDeleteElementExact(family, table, setName, element string) error {
	if WriteGate != nil {
		if err := WriteGate(); err != nil {
			return err
		}
	}
	release, err := BeginWrite()
	if err != nil {
		return err
	}
	defer release()
	output, err := runNft("delete", "element", family, table, setName, "{ "+element+" }")
	if err != nil {
		if isIgnorableNftError(string(output), ErrElementNotExist, ErrNoSuchFile) {
			return os.ErrNotExist
		}
		return err
	}
	return nil
}

// replaceSetElementsViaFile atomically replaces the full contents of a set by
// emitting `flush set` followed by batched `add element` into ONE `nft -f`
// transaction. The flush is the FIRST statement inside the loaded file — never a
// standalone `nft flush set` call — so the kernel commits flush+repopulate as a
// single transaction and readers never observe the set empty or partial.
//
// This closes the F-FEED / F-GEO fail-open window on the shared blacklist_*
// sets (a standalone `nft flush set` followed by a separate `nft -f` add left
// the set transiently EMPTY, admitting banned IPs during feed/geoban refresh),
// and the same-class window in the interval split/refresh paths
// (V-NFT-SET-REFRESH-ATOMICITY).
//
// On `nft -f` failure the whole transaction rolls back, so the set retains its
// prior (blocked) contents — fail-CLOSED, never fail-open. Elements must already
// be canonicalized / non-overlapping by the caller.
// scriptTempDir holds the nft scripts this package writes (v1.236). Not /tmp: nftband runs
// with PrivateTmp and, on SELinux hosts, as nftband_t, which may not create files in tmp_t —
// on Rocky 10 Enforcing every unified set replace failed ("open /tmp/nftban-setrepl-*.nft:
// permission denied", no AVC logged) and the sync still reported OK. nftband_t manages files
// in /run/nftban (nftban_var_run_t). A variable so hermetic tests can point it elsewhere.
//
// v1.241 (firewall integrity, RC1; design FS_SECURITY_RUN_ROOT_FILES §2.4a): NOT /run/nftban
// either. That directory is owned by the nftban service account, which can unlink and rename
// entries in it, so between Close and nft's open-by-name the script's NAME could be pointed at a
// file of its own and root's nft would load any nft syntax (flush ruleset, accept rules) from it.
// /run/nftban-writers is root-written (fhs-spec.yaml: 2710 root:nftban, tmpfiles), so only root
// can create, unlink or rename entries there; it has the same SELinux type (nftban_var_run_t,
// nftban.fc), so nftband_t and the nft it executes in nftband_t (no transition) keep their access.
// Gate: scripts/ci/check-nft-script-root-dir.sh.
var scriptTempDir = "/run/nftban-writers"

func replaceSetElementsViaFile(family, table, setName string, elements []string) error {
	tmpfile, err := os.CreateTemp(scriptTempDir, "nftban-setrepl-*.nft")
	if err != nil {
		return fmt.Errorf("failed to create temp file: %w", err)
	}
	defer os.Remove(tmpfile.Name())
	defer tmpfile.Close()

	if _, err := tmpfile.WriteString(renderSetReplaceScript(family, table, setName, elements)); err != nil {
		return fmt.Errorf("failed to write set-replace script: %w", err)
	}

	if err := tmpfile.Close(); err != nil {
		return fmt.Errorf("failed to close temp file: %w", err)
	}

	if _, err := runNftFile(tmpfile.Name()); err != nil {
		return err
	}

	return nil
}

// renderSetReplaceScript builds the `nft -f` script that atomically replaces a
// set's contents: a SINGLE `flush set` first, then batched `add element` lines.
// Kept pure (no I/O) so the flush-before-add ordering — the core of the
// atomicity guarantee — is unit-testable without nft or root. The adds are
// batched (10k per `add element`) to bound line length on large feed sets.
func renderSetReplaceScript(family, table, setName string, elements []string) string {
	var script strings.Builder

	// Flush FIRST, inside the same script → one atomic transaction with the adds.
	script.WriteString(fmt.Sprintf("flush set %s %s %s\n", family, table, setName))

	const batchSize = 10000
	for batchStart := 0; batchStart < len(elements); batchStart += batchSize {
		batchEnd := batchStart + batchSize
		if batchEnd > len(elements) {
			batchEnd = len(elements)
		}

		var builder strings.Builder
		for i, e := range elements[batchStart:batchEnd] {
			if i > 0 {
				builder.WriteString(", ")
			}
			builder.WriteString(e)
		}

		script.WriteString(fmt.Sprintf("add element %s %s %s { %s }\n", family, table, setName, builder.String()))
	}

	return script.String()
}

// NftListSet lists elements of a set (exported for emulate command)
func NftListSet(family, table, setName string) (string, error) {
	output, err := runNftFast("list", "set", family, table, setName)
	return string(output), err
}

// nftListSetWithHandles lists elements of a set with handles (-a flag)
func nftListSetWithHandles(family, table, setName string) (string, error) {
	output, err := runNftFast("-a", "list", "set", family, table, setName)
	return string(output), err
}

// =============================================================================
// Batch Operations
// =============================================================================

// nftAddElementsBatch adds elements in batches to avoid argument list limits
// batchSize controls how many elements per nft command
func nftAddElementsBatch(family, table, setName string, elements []string, batchSize int) error {
	if len(elements) == 0 {
		return nil
	}

	if batchSize <= 0 {
		batchSize = 1000 // default
	}

	for i := 0; i < len(elements); i += batchSize {
		end := i + batchSize
		if end > len(elements) {
			end = len(elements)
		}

		batch := elements[i:end]
		elemStr := "{ " + strings.Join(batch, ", ") + " }"

		if err := nftAddElement(family, table, setName, elemStr); err != nil {
			return fmt.Errorf("batch %d-%d failed: %w", i, end, err)
		}
	}

	return nil
}

// nftDeleteElementsBatch deletes elements in batches
func nftDeleteElementsBatch(family, table, setName string, elements []string, batchSize int) error {
	if len(elements) == 0 {
		return nil
	}

	if batchSize <= 0 {
		batchSize = 1000 // default
	}

	for i := 0; i < len(elements); i += batchSize {
		end := i + batchSize
		if end > len(elements) {
			end = len(elements)
		}

		batch := elements[i:end]
		elemStr := "{ " + strings.Join(batch, ", ") + " }"

		if err := nftDeleteElement(family, table, setName, elemStr); err != nil {
			return fmt.Errorf("batch %d-%d failed: %w", i, end, err)
		}
	}

	return nil
}

// =============================================================================
// Family Helper
// =============================================================================

// nftFamily returns "ip" or "ip6" based on IPv4 flag
func nftFamily(ipv4 bool) string {
	if ipv4 {
		return "ip"
	}
	return "ip6"
}
