// =============================================================================
// NFTBan - Ruleset fingerprint (SEC-RULEFP, v1.138 PR-A)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="rulefp"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-05-27"
// meta:description="Canonical nftban ruleset fingerprint: normalize the nftban table ruleset text (strip volatile counters/handles/timestamps/element counts and set contents; preserve structural rule text, chains, policies, hooks, priorities) and digest it, so an injected rule or chain-policy flip is detectable while normal counter/ban churn is not. Used by the apply-time baseline capture and the verify-rules mechanism."
// meta:input="nft list table ip/ip6 nftban ruleset text"
// meta:output="normalized text + sha256 digest"
// meta:depends="crypto/sha256,encoding/hex,regexp,strings"
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package rulefp

import (
	"crypto/sha256"
	"encoding/hex"
	"regexp"
	"strings"
)

// Volatile text: it changes in normal operation without any change of a rule. Each form was
// read from a real kernel with nft 1.0.2, 1.0.9, 1.1.3, 1.1.5 and 1.1.7
// (testdata/volatile_*.txt). internal/installer/structure uses the same functions.
var (
	// nftDuration is nft's time text: "30s", "4m58s265ms", "1d2h".
	nftDuration = `(?:\d+(?:ms|[wdhms]))+`

	// "counter packets 12 bytes 340", and the value line of a named counter.
	reCounter = regexp.MustCompile(`packets \d+ bytes \d+`)
	// "last used never" until the first match, then "last used 1s29ms".
	reLastUsed = regexp.MustCompile(`\blast used (?:never|` + nftDuration + `)`)
	reExpires  = regexp.MustCompile(`\bexpires ` + nftDuration)
	// "quota over 25 mbytes used 1192 bytes"; nft omits the used part while it is 0.
	reQuotaUsed = regexp.MustCompile(` used \d+ [kmg]?bytes`)
	// "# handle 17", only with nft -a.
	reHandle = regexp.MustCompile(`\s*# handle \d+$`)
	// "size 65535\t# count 3": the number of elements, printed by nft 1.1.4 and later when
	// the kernel reports it, and omitted while the set is empty.
	reSetCount = regexp.MustCompile(`^(\s*size \d+)\s+# count \d+$`)
	// The table comment with the number of the load ("nftban-gen=<time>-<pid>"): every reload and
	// rebuild writes a new one. One tab: a table comment, never a rule or a chain comment.
	reGeneration = regexp.MustCompile(`^\tcomment "nftban-gen=\d+-\d+"$`)
	// First line of a set or map content. Anchored: the same words in a rule comment are not one.
	reElements = regexp.MustCompile(`^\s*elements = \{`)
)

// Normalize canonicalizes nftban-table ruleset text for fingerprinting.
//
// It drops volatile content (counters, handles, element counts, last-used, expires and quota
// usage), the load number in the table comment and the whole content of sets and maps (ban/unban
// and limiter churn), and keeps the structure: table, set and chain declarations, set type/flags/size/timeout, chain
// type/hook/priority/policy, and every rule.
//
// Consequences (the SEC-RULEFP detection contract):
//   - an injected or removed rule, a chain-policy flip or a changed set declaration changes the
//     digest -> DETECTED.
//   - counter ticks, set churn, a set that becomes empty or gets its first entry, timers, and a
//     reload that loads the same rules leave the digest unchanged (no false positive).
//
// A change of what is kept or dropped here needs a new baselineSchemaTag (baseline.go) and a
// new structure.Schema.
func Normalize(rulesetText string) string {
	lines := strings.Split(rulesetText, "\n")
	out := make([]string, 0, len(lines))
	depth := 0

	for _, ln := range lines {
		// nft prints no elements line at all for an empty set, so a filled set leaves no line
		// either: a placeholder would make "has entries" part of the structure.
		if depth > 0 || IsElementsStart(ln) {
			ln, depth = SkipElements(ln, depth)
		}
		t := strings.TrimRight(StripVolatile(ln), " \t")
		if strings.TrimSpace(t) == "" || reGeneration.MatchString(t) {
			continue
		}
		out = append(out, t)
	}

	return strings.Join(out, "\n")
}

// StripVolatile removes the volatile values from one line of nft output and keeps the words
// that belong to the rule. Text inside quotes (comments, log prefixes) is not touched.
func StripVolatile(line string) string {
	line = reHandle.ReplaceAllString(strings.TrimRight(line, " \t"), "")
	line = reSetCount.ReplaceAllString(line, "$1")
	// nft has no escape for a quote, so every second part is outside quotes.
	parts := strings.Split(line, `"`)
	for i := 0; i < len(parts); i += 2 {
		p := reCounter.ReplaceAllString(parts[i], "packets <v> bytes <v>")
		p = reLastUsed.ReplaceAllString(p, "last used <v>")
		p = reExpires.ReplaceAllString(p, "expires <v>")
		parts[i] = reQuotaUsed.ReplaceAllString(p, "")
	}
	return strings.Join(parts, `"`)
}

// IsElementsStart reports whether the line opens the content of a set or map.
func IsElementsStart(line string) bool { return reElements.MatchString(line) }

// SkipElements consumes the part of line that belongs to a set or map content. depth is the
// number of open braces before the line (0 on the opening line). It returns the text after the
// closing brace ("" while the block is open) and the new depth. Braces inside quotes (element
// comments) are text.
func SkipElements(line string, depth int) (rest string, newDepth int) {
	quoted := false
	for i, r := range line {
		switch {
		case r == '"':
			quoted = !quoted
		case quoted:
		case r == '{':
			depth++
		case r == '}':
			depth--
			if depth <= 0 {
				return line[i+1:], 0
			}
		}
	}
	return "", depth
}

// Digest returns the hex sha256 of the normalized ruleset.
func Digest(rulesetText string) string {
	return digestOf(Normalize(rulesetText))
}

func digestOf(normalized string) string {
	sum := sha256.Sum256([]byte(normalized))
	return hex.EncodeToString(sum[:])
}
