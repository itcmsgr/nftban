// =============================================================================
// NFTBan - Ruleset fingerprint baseline + verify (SEC-RULEFP, v1.138 PR-A)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="rulefp_baseline"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-05-27"
// meta:description="Capture/verify the canonical nftban ruleset fingerprint baseline. CaptureBaseline writes the expected digest (atomic temp+rename, 0640) after a successful apply/rebuild; Verify recomputes the live digest and reports OK / MISMATCH / BASELINE_MISSING / BASELINE_OUTDATED / NFT_UNAVAILABLE without mutating any rules. LiveRuleset fetches the nftban ip/ip6 table text via nft."
// meta:input="baseline file path; live nftban ruleset text"
// meta:output="VerifyStatus + expected/actual digests"
// meta:depends="context,encoding/json,os,os/exec,path/filepath,time"
// meta:inventory.files="/var/lib/nftban/state/ruleset_fingerprint.json"
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="CAP_NET_ADMIN (nft read)"
// =============================================================================

package rulefp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/procenv"
)

// VerifyStatus is the outcome of a verify-rules check.
type VerifyStatus string

const (
	// StatusOK — live digest matches the baseline.
	StatusOK VerifyStatus = "OK"
	// StatusMismatch — live digest differs (possible rule injection / chain-policy flip).
	StatusMismatch VerifyStatus = "MISMATCH"
	// StatusBaselineMissing — no baseline captured yet.
	StatusBaselineMissing VerifyStatus = "BASELINE_MISSING"
	// StatusBaselineOutdated — the baseline was written with another normalization
	// (baselineSchemaTag). Its digest cannot be compared: neither OK nor MISMATCH.
	StatusBaselineOutdated VerifyStatus = "BASELINE_OUTDATED"
	// StatusNFTUnavailable — nft / kernel ruleset not readable.
	StatusNFTUnavailable VerifyStatus = "NFT_UNAVAILABLE"
)

// baselineSchema is the on-disk baseline format (extensible).
// Fields: Schema=baselineSchemaTag, Digest=hex sha256 of normalized ruleset,
// CapturedAt=RFC3339, Ruleset=the normalized text (names the first changed line of a mismatch;
// the digest alone decides).
type baselineSchema struct {
	Schema     string `json:"schema"`
	Digest     string `json:"digest"`
	CapturedAt string `json:"captured_at"`
	Ruleset    string `json:"ruleset,omitempty"`
}

// baselineSchemaTag names the normalization of Normalize.
//
//	rulefp-1  v1.138 - v1.241: an element count ("# count 3") and "has entries" were part of it
//	rulefp-2  v1.242
const baselineSchemaTag = "rulefp-2"

// BaselineFile is the canonical baseline location under the FHS state dir
// (/var/lib/nftban/state, 0750 nftban:nftban — see internal/installer/fhs/paths.go
// StateDir). Both the daemon apply hook and the verify-rules CLI use this one path
// so there is a single baseline format/location.
const BaselineFile = "/var/lib/nftban/state/ruleset_fingerprint.json"

// CaptureLive fetches the live nftban ruleset and writes its fingerprint baseline
// to path. Call this ONLY after a trusted, successful apply/rebuild — never from
// a verify path (otherwise an injected rule could become the new "truth").
func CaptureLive(ctx context.Context, path string) error {
	text, err := LiveRuleset(ctx)
	if err != nil {
		return err
	}
	return CaptureBaseline(path, text)
}

// ErrBaselineOutdated: CaptureAfterApply kept a baseline of another normalization.
var ErrBaselineOutdated = errors.New("the baseline was written by another NFTBan version; only 'nftban firewall rebuild' captures a new one")

// CaptureAfterApply is CaptureLive for the apply of ONE ruleset file. Such an apply does not
// replace the rest of the tables, so it says nothing about the other rules. While the stored
// baseline is outdated nothing vouches for them either: capturing here would silently accept a
// change made before or during an update. It keeps the file and returns ErrBaselineOutdated.
func CaptureAfterApply(ctx context.Context, path string) error {
	if b, ok := readBaseline(path); ok && b.Schema != baselineSchemaTag {
		return ErrBaselineOutdated
	}
	return CaptureLive(ctx, path)
}

// CaptureBaseline writes the fingerprint of rulesetText to path atomically
// (temp + rename), mode 0640. Called after a successful apply/rebuild.
func CaptureBaseline(path, rulesetText string) error {
	b := baselineSchema{
		Schema:     baselineSchemaTag,
		Digest:     Digest(rulesetText),
		CapturedAt: time.Now().UTC().Format(time.RFC3339),
		Ruleset:    Normalize(rulesetText),
	}
	data, err := json.MarshalIndent(b, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal baseline: %w", err)
	}
	data = append(data, '\n')

	// The baseline file is daemon-owned (nftband writes, nftban-core verify-rules
	// + health read — all root). 0600 is sufficient; no group-read consumer.
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return fmt.Errorf("write baseline tmp: %w", err)
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return fmt.Errorf("rename baseline: %w", err)
	}
	return nil
}

// Verify recomputes the live fingerprint and compares it to the baseline at
// path. It NEVER mutates rules. Returns the status plus the expected (baseline)
// and actual (live) digests for diagnostics.
func Verify(path, currentRulesetText string) (status VerifyStatus, expected, actual string) {
	actual = Digest(currentRulesetText)

	b, ok := readBaseline(path)
	if !ok {
		return StatusBaselineMissing, "", actual
	}
	expected = b.Digest
	if b.Schema != baselineSchemaTag {
		return StatusBaselineOutdated, expected, actual
	}
	if expected == actual {
		return StatusOK, expected, actual
	}
	return StatusMismatch, expected, actual
}

// readBaseline returns ok=false when there is no usable baseline: absent, unreadable, not
// JSON, or without a digest.
func readBaseline(path string) (b baselineSchema, ok bool) {
	data, err := os.ReadFile(filepath.Clean(path))
	if err != nil {
		return b, false
	}
	if err := json.Unmarshal(data, &b); err != nil || b.Digest == "" {
		return b, false
	}
	return b, true
}

// Difference is the first line where the live ruleset differs from the baseline.
type Difference struct {
	Where    string // enclosing table and chain/set in the live ruleset
	Baseline string // "" = the baseline ends here
	Live     string // "" = the live ruleset ends here
}

// FirstDifference compares the baseline text at path with the live ruleset, line by line.
// ok=false when the baseline has no text that belongs to its digest, or nothing differs.
func FirstDifference(path, currentRulesetText string) (d Difference, ok bool) {
	b, usable := readBaseline(path)
	if !usable || b.Schema != baselineSchemaTag || b.Ruleset == "" || digestOf(b.Ruleset) != b.Digest {
		return d, false
	}
	old, cur := strings.Split(b.Ruleset, "\n"), strings.Split(Normalize(currentRulesetText), "\n")
	at := func(l []string, i int) string {
		if i < len(l) {
			return l[i]
		}
		return ""
	}
	table, block := "", ""
	for i := 0; i < len(old) || i < len(cur); i++ {
		o, c := at(old, i), at(cur, i)
		if o != c {
			d.Where = strings.Trim(table+", "+block, ", ")
			d.Baseline, d.Live = strings.TrimSpace(o), strings.TrimSpace(c)
			return d, true
		}
		// A declaration line ends with "{": "table ip nftban {" at column 0, sets and chains
		// one tab in. "}" at the same place closes it.
		switch {
		case strings.HasPrefix(c, "table "):
			table, block = strings.TrimSuffix(c, " {"), ""
		case strings.HasPrefix(c, "\t") && !strings.HasPrefix(c, "\t\t"):
			block = strings.Trim(strings.TrimSuffix(c, " {"), "\t}")
		}
	}
	return d, false
}

// LiveRuleset returns the concatenated nftban table text for the ip and ip6
// families (whichever exist). It is the canonical input for Digest/Verify.
// Returns ("", error) only when neither family table can be read (→ caller maps
// to NFT_UNAVAILABLE). A missing ip6 table alone is not fatal.
func LiveRuleset(ctx context.Context) (string, error) {
	// Unrolled per family so every exec.CommandContext argument is a string
	// literal (no variable subprocess arg — gosec G204-clean under `gosec -nosec`).
	// Semantics preserved: both families attempted, ip6 absence is soft, and
	// NFT_UNAVAILABLE is mapped only when BOTH families are unreadable.
	var combined string
	var firstErr error
	got := false

	if out, err := procenv.CommandContext(ctx, "nft", "list", "table", "ip", "nftban").Output(); err == nil {
		combined += "# family ip\n" + string(out) + "\n"
		got = true
	} else {
		firstErr = err
	}

	if out, err := procenv.CommandContext(ctx, "nft", "list", "table", "ip6", "nftban").Output(); err == nil {
		combined += "# family ip6\n" + string(out) + "\n"
		got = true
	} else if firstErr == nil {
		firstErr = err
	}

	if !got {
		return "", fmt.Errorf("nft list table failed for all families: %w", firstErr)
	}
	return combined, nil
}

// VerifyLive fetches the live ruleset and verifies it against the baseline at
// path, mapping an nft failure to NFT_UNAVAILABLE. On a MISMATCH diff is the first changed
// line of the same reading (nil when the baseline cannot name it).
func VerifyLive(ctx context.Context, path string) (status VerifyStatus, expected, actual string, diff *Difference, err error) {
	text, lerr := LiveRuleset(ctx)
	if lerr != nil {
		return StatusNFTUnavailable, "", "", nil, lerr
	}
	status, expected, actual = Verify(path, text)
	if status == StatusMismatch {
		if d, ok := FirstDifference(path, text); ok {
			diff = &d
		}
	}
	return status, expected, actual, diff, nil
}
