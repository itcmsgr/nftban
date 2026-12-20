// =============================================================================
// NFTBan - banenforce (v1.241)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="banenforce"
// meta:type="package"
// meta:version="1.241.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="The ONE ban-enforcement decision (v1.228.0 contract) shared by nftban-core (root) and nftband (the check reply for a non-root operator): reads nft -j list ruleset and classifies it with nftenforce. enforced / recorded_not_enforced / verification_failed; fails closed"
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================

// Package banenforce answers "is this ban in force?" for both callers that need it.
//
// v1.228.0 put the decision in nftban-core (cmd_ban_enforcement.go): it reads the ruleset
// with nft, which needs root. v1.241 (row 1006) lets a member of the nftban group ban
// without root; the daemon (root) now answers the same question in its `check` reply. The
// decision moved here so that both use this one implementation, never a second copy.
package banenforce

import (
	"fmt"

	"github.com/itcmsgr/nftban/internal/nftenforce"
	"github.com/itcmsgr/nftban/internal/procenv"
)

// Class is the enforcement outcome. Exactly one class (Enforced) permits a success banner.
// The string values are the wire values of the daemon's `check` reply ("enforcement").
type Class string

const (
	// Enforced: a rule references the exact set, from a chain reachable from an active hook,
	// with an enforcing verdict.
	Enforced Class = "enforced"
	// RecordedNotEnforced: the set exists but no packet is filtered by it.
	RecordedNotEnforced Class = "recorded_not_enforced"
	// VerificationFailed: enforcement could not be established either way.
	VerificationFailed Class = "verification_failed"
)

// Table is the product table name in both the ip and ip6 families.
const Table = "nftban"

// readRuleset returns `nft -j list ruleset` (replaceable in tests).
var readRuleset = func() ([]byte, error) {
	return procenv.Command("nft", "-j", "list", "ruleset").Output() // #nosec G204 -- fixed args
}

// Evaluate reads the live ruleset and classifies setName. Needs root (nft list).
func Evaluate(setName string, isIPv4 bool) (Class, string) {
	out, err := readRuleset()
	return Classify(out, err, setName, isIPv4)
}

// Classify is the pure decision: the ruleset JSON (or the error reading it) and the set.
// It fails closed: a read error, a parse failure, an ambiguous ruleset or any outcome added
// to nftenforce later is VerificationFailed, never an enforcement claim.
func Classify(rulesetJSON []byte, readErr error, setName string, isIPv4 bool) (Class, string) {
	if readErr != nil {
		return VerificationFailed, fmt.Sprintf("cannot read the nftables ruleset: %v", readErr)
	}
	family := "ip"
	if !isIPv4 {
		family = "ip6"
	}
	res := nftenforce.Evaluate(rulesetJSON, family, Table, setName)
	switch res.Outcome {
	case nftenforce.ReachableEnforcingPath:
		return Enforced, res.Detail
	case nftenforce.NoSetReference, nftenforce.SetReferenceUnreachable, nftenforce.ReachableNonEnforcingPath:
		return RecordedNotEnforced, res.Detail
	default: // AmbiguousRuleset, ParserFailure, and anything added later
		return VerificationFailed, res.Detail
	}
}
