// =============================================================================
// NFTBan - cmd_ban_enforcement (v1.228.0)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="cmd_ban_enforcement"
// meta:type="package"
// meta:version="1.228.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Ban outcome contract: ENFORCED / RECORDED_NOT_ENFORCED / VERIFICATION_FAILED. Only ENFORCED permits a success banner"
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================

package main

import (
	"fmt"
	"os"
	"strings"

	"github.com/itcmsgr/nftban/internal/banenforce"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

// banVerifyEUID reports the caller's effective uid (replaceable in tests).
var banVerifyEUID = os.Geteuid

// banChecker is the read-only daemon query used to verify a non-root operator's ban.
type banChecker interface {
	CheckEnforcement(ip string) (*ipc.Response, error)
}

// verifyBan confirms the address is in a blacklist set (membership, an error when not) and
// then classifies whether that set is in force (the v1.228.0 contract).
//
// Root reads the kernel directly: verifyBanInKernel, then evaluateBanEnforcement. A non-root
// operator (v1.241 row 1006: the NFTBan user bans through IPC) cannot run nft, so the daemon's
// read-only `check` method answers both, with the enforcement class computed in the daemon by
// the same shared decision (internal/banenforce). A failed or refused query is reported as NOT
// verified, never as absent; a reply without a class (a daemon older than v1.241) is
// VERIFICATION_FAILED, never enforced.
func verifyBan(c banChecker, ip, setName string, isIPv4 bool) (foundIn string, class banResultClass, detail string, err error) {
	if banVerifyEUID() == 0 {
		if err := verifyBanInKernel(ip, setName, isIPv4); err != nil {
			return "", banVerificationFailed, "", err
		}
		class, detail := evaluateBanEnforcement(setName, isIPv4)
		return setName, class, detail, nil
	}
	resp, qerr := c.CheckEnforcement(ip)
	if qerr != nil {
		return "", banVerificationFailed, "", fmt.Errorf("membership could not be verified: the nftband check query failed: %v", qerr)
	}
	if resp == nil || !resp.Success {
		msg := "no answer"
		if resp != nil {
			msg = resp.Error
		}
		return "", banVerificationFailed, "", fmt.Errorf("membership could not be verified: nftband refused the check query: %s", msg)
	}
	data, _ := resp.Data.(map[string]any)
	if banned, _ := data["banned"].(bool); !banned {
		return "", banVerificationFailed, "", fmt.Errorf("%s not found in any blacklist set (nftband check)", ip)
	}
	set, _ := data["set"].(string)
	enf, _ := data["enforcement"].(string)
	det, _ := data["enforcement_detail"].(string)
	if enf == "" {
		class, detail = banVerificationFailed, "the address is in "+set+" (verified by nftband), but nftband did not report whether that set is in force (a daemon older than v1.241?)"
	} else {
		class, detail = fromSharedClass(banenforce.Class(enf), det)
	}
	return set + " (verified by nftband)", class, detail, nil
}

// banResultClass is the outcome contract for `nftban ban`.
//
// Before this existed, the command verified set membership and then printed
// "The IP is now blocked by the firewall" unconditionally. On a host whose
// filter chains never loaded, both happened together: the address really was in
// the set, and it really was not blocked. Membership is not enforcement.
//
// Exactly one class permits a success banner.
type banResultClass int

const (
	// banEnforced: member of the set AND the set is enforced. rc=0.
	banEnforced banResultClass = iota
	// banRecordedNotEnforced: the record exists but no packet is filtered by it.
	banRecordedNotEnforced
	// banVerificationFailed: enforcement could not be established either way.
	banVerificationFailed
)

// evaluateBanEnforcement answers whether the ban is actually in force.
//
// It deliberately fails closed: any error reading or interpreting the ruleset
// yields banVerificationFailed, never an enforcement claim. Telling an operator
// "could not verify" is always safer than telling them "protected" and being
// wrong.
//
// v1.241: the decision lives in internal/banenforce, shared with nftband (the `check` reply
// for a non-root operator); this maps its class onto the local outcome type.
func evaluateBanEnforcement(setName string, isIPv4 bool) (banResultClass, string) {
	return fromSharedClass(banenforce.Evaluate(setName, isIPv4))
}

// fromSharedClass maps the shared class (also the daemon's wire value) onto banResultClass.
// Anything else, including an empty value from a daemon that does not report enforcement,
// is VERIFICATION_FAILED (fail closed).
func fromSharedClass(c banenforce.Class, detail string) (banResultClass, string) {
	switch c {
	case banenforce.Enforced:
		return banEnforced, detail
	case banenforce.RecordedNotEnforced:
		return banRecordedNotEnforced, detail
	default:
		if detail == "" {
			detail = fmt.Sprintf("enforcement class %q could not be interpreted", string(c))
		}
		return banVerificationFailed, detail
	}
}

// reportBanNotEnforced prints the honest outcome for a ban that was recorded but
// is not in force, and returns the error the caller must propagate.
//
// No success banner, and no "blocked"/"protected" wording, appears on this path.
// A warning followed by a success banner is exactly the defect this replaces.
func reportBanNotEnforced(ip, setName, detail string, class banResultClass) error {
	fmt.Println(strings.Repeat("=", 70))
	switch class {
	case banRecordedNotEnforced:
		fmt.Printf("⚠️  IP %s was RECORDED but is NOT ENFORCED\n", ip)
		fmt.Println()
		fmt.Printf("  The address is present in %s, but that set is not applied to traffic:\n", setName)
		fmt.Printf("  %s\n", detail)
		fmt.Println()
		fmt.Println("  The firewall chain is inactive or unhooked. Packets from this address")
		fmt.Println("  are NOT being filtered. Run 'nftban validate' and 'nftban health' to")
		fmt.Println("  see why the firewall is not active.")
		fmt.Println()
		return fmt.Errorf("ban recorded in %s but not enforced: %s", setName, detail)
	default:
		fmt.Printf("⚠️  IP %s: ENFORCEMENT COULD NOT BE VERIFIED\n", ip)
		fmt.Println()
		fmt.Printf("  %s\n", detail)
		fmt.Println()
		fmt.Println("  The ban may or may not be in force. Do not rely on it until")
		fmt.Println("  'nftban validate' reports the firewall as active.")
		fmt.Println()
		return fmt.Errorf("ban enforcement verification failed for %s: %s", ip, detail)
	}
}
