// =============================================================================
// NFTBan - Packet Emulation Command
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="cmd_emulate"
// meta:type="go"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2025-10-26"
// meta:description="Emulate packet decisions through nftables firewall rules"
// meta:input="IP address, protocol, port, direction"
// meta:output="JSON result with firewall decision"
// meta:depends="github.com/itcmsgr/nftban/internal/nftbanconf"
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"encoding/json"
	"fmt"
	"net"
	"os/exec"
	"strconv"
	"strings"

	"github.com/itcmsgr/nftban/internal/nftbanconf"
)

// EmulateQuery represents the query parameters
type EmulateQuery struct {
	IP        string `json:"ip"`
	Protocol  string `json:"protocol,omitempty"`
	Port      string `json:"port,omitempty"`
	Direction string `json:"direction"`
	Family    string `json:"family"`
}

// EmulateReason contains the reason for the decision
type EmulateReason struct {
	Module       string `json:"module"`
	Source       string `json:"source"`
	ListType     string `json:"list_type"`
	MatchingCIDR string `json:"matching_cidr,omitempty"`
}

// EmulateNftables contains nftables-specific info
type EmulateNftables struct {
	Family  string `json:"family"`
	Table   string `json:"table"`
	Chain   string `json:"chain"`
	SetName string `json:"set_name,omitempty"`
}

// EmulateResult represents the emulation result
type EmulateResult struct {
	Query  EmulateQuery    `json:"query"`
	Result EmulateDecision `json:"result"`
}

// EmulateDecision contains the decision details
type EmulateDecision struct {
	Decision    string          `json:"decision"`
	Reason      EmulateReason   `json:"reason"`
	Nftables    EmulateNftables `json:"nftables"`
	Explanation string          `json:"explanation"`
}

// cmdEmulate implements the emulate command
// Usage: nftban-core emulate <ip> [protocol] [port] [direction]
func cmdEmulate(args []string, cfg *nftbanconf.Config) error {
	if len(args) < 1 {
		return fmt.Errorf("emulate command requires an IP address")
	}

	ip := args[0]
	protocol := ""
	port := ""
	direction := "in"

	if len(args) > 1 {
		protocol = args[1]
	}
	if len(args) > 2 {
		port = args[2]
	}
	if len(args) > 3 {
		direction = args[3]
	}

	result, err := emulatePacket(ip, protocol, port, direction)
	if err != nil {
		return err
	}

	// Output JSON
	jsonBytes, err := json.MarshalIndent(result, "", "  ")
	if err != nil {
		return fmt.Errorf("failed to marshal JSON: %w", err)
	}

	fmt.Println(string(jsonBytes))
	return nil
}

// emulatePacket performs the packet emulation logic
func emulatePacket(ipStr, proto, port, direction string) (*EmulateResult, error) {
	// Validate and normalize IP
	parsedIP := net.ParseIP(ipStr)
	if parsedIP == nil {
		return nil, fmt.Errorf("invalid IP address: %s", ipStr)
	}

	// Determine IP family
	family := "ip"
	familyDisplay := "ipv4"
	if parsedIP.To4() == nil {
		family = "ip6"
		familyDisplay = "ipv6"
	}

	// Map direction to chain
	chain := "input"
	switch direction {
	case "in", "input":
		chain = "input"
	case "out", "output":
		chain = "output"
	case "fwd", "forward":
		chain = "forward"
	}

	result := &EmulateResult{
		Query: EmulateQuery{
			IP:        ipStr,
			Protocol:  proto,
			Port:      port,
			Direction: direction,
			Family:    familyDisplay,
		},
		Result: EmulateDecision{
			Decision: "allow",
			Reason: EmulateReason{
				Module:   "default_policy",
				Source:   "no_match",
				ListType: "none",
			},
			Nftables: EmulateNftables{
				Family: family,
				Table:  "nftban",
				Chain:  chain,
			},
			Explanation: "No blocking rules matched. Traffic allowed by default chain policy or established connection tracking.",
		},
	}

	// 1. Check whitelist first
	whitelistSet := "whitelist_ipv4"
	if family == "ip6" {
		whitelistSet = "whitelist_ipv6"
	}

	if match, matchedCIDR := checkIPInSet(family, "nftban", whitelistSet, ipStr); match {
		result.Result.Decision = "allow"
		result.Result.Reason.Module = "whitelist"
		result.Result.Reason.Source = "manual"
		result.Result.Reason.ListType = whitelistSet
		result.Result.Reason.MatchingCIDR = matchedCIDR
		result.Result.Nftables.SetName = whitelistSet
		result.Result.Explanation = fmt.Sprintf("The address %s is part of %s, which is in the whitelist (trusted IPs).", ipStr, matchedCIDR)
		return result, nil
	}

	// 2. Check the ban sets, in the input chain's order: manual bans (hash set), then the
	// unified blacklist (feeds, GeoBan, CIDR).
	fam := "ipv4"
	if family == "ip6" {
		fam = "ipv6"
	}
	for _, b := range []struct{ set, source, what string }{
		{"blacklist_manual_" + fam, "manual_blacklist", "the manual blacklist (CLI/auto-detect bans)"},
		{"blacklist_" + fam, "unified_blacklist", "the unified blacklist"},
	} {
		if match, matchedCIDR := checkIPInSet(family, "nftban", b.set, ipStr); match {
			result.Result.Decision = "block"
			result.Result.Reason.Module = "blacklist"
			result.Result.Reason.Source = b.source
			result.Result.Reason.ListType = b.set
			result.Result.Reason.MatchingCIDR = matchedCIDR
			result.Result.Nftables.SetName = b.set
			result.Result.Explanation = fmt.Sprintf("The address %s is part of %s, which is in %s.", ipStr, matchedCIDR, b.what)
			return result, nil
		}
	}

	// 3. No protocol/port: membership check only (unchanged).
	if proto == "" || port == "" {
		return result, nil
	}

	// v1.241 BUG-EMULATE-GO-ENGINE-ALLOWS-CLOSED-PORT-DEFAULT-POLICY: a new inbound connection
	// is decided by the rendered input chain, whose policy is DROP. A port check that cannot
	// be modelled is reported NOT SIMULATED, never allow.
	emulatePortDecision(result, family, fam, ipStr, proto, port, chain)
	return result, nil
}

// notSimulated marks a result the engine cannot predict.
func notSimulated(r *EmulateResult, why string) {
	r.Result.Decision = "not_simulated"
	r.Result.Reason.Module = "not_simulated"
	r.Result.Reason.Source = "unsupported"
	r.Result.Reason.ListType = "none"
	r.Result.Explanation = "NOT SIMULATED: " + why
}

// emulatePortDecision applies the service-port part of the rendered input chain
// (install/nftables/nftables.conf.tpl, input chain, per family) to a NEW connection:
//
//	campaign prefix drop (tcp 80/443) -> per-IP port access accept (port_allow_<proto>_<fam>)
//	-> tcp: SYN to a port outside tcp_ports_in dropped ("SYN rate exceeded" rule), else accept
//	-> udp: udp_ports_in accept -> policy drop.
//
// Rate and concurrency limits depend on live traffic and are not simulated.
func emulatePortDecision(r *EmulateResult, family, fam, ipStr, proto, port, chain string) {
	if chain != "input" {
		notSimulated(r, fmt.Sprintf("port checks are modelled for inbound traffic only (direction %s)", chain))
		return
	}
	if proto != "tcp" && proto != "udp" {
		notSimulated(r, fmt.Sprintf("protocol %s with a port is not modelled (tcp and udp only)", proto))
		return
	}
	pn, err := strconv.Atoi(port)
	if err != nil || pn < 1 || pn > 65535 {
		notSimulated(r, fmt.Sprintf("port %q is not a number in 1-65535", port))
		return
	}
	if proto == "tcp" && (pn == 80 || pn == 443) {
		if match, cidr := checkIPInSet(family, "nftban", "campaign_prefix_"+fam, ipStr); match {
			r.Result.Decision = "block"
			r.Result.Reason = EmulateReason{Module: "botscan", Source: "campaign_prefix", ListType: "campaign_prefix_" + fam, MatchingCIDR: cidr}
			r.Result.Nftables.SetName = "campaign_prefix_" + fam
			r.Result.Explanation = fmt.Sprintf("The address %s is part of %s, an HTTP campaign prefix (BotScan); tcp 80/443 from it is dropped.", ipStr, cidr)
			return
		}
	}
	paSet := "port_allow_" + proto + "_" + fam
	out, err := emulateListSet(family, "nftban", paSet)
	if err != nil {
		notSimulated(r, fmt.Sprintf("the per-IP port access set %s could not be read", paSet))
		return
	}
	switch m, ok := matchAddrPort(parseSetElements(out), ipStr, pn); {
	case !ok:
		notSimulated(r, fmt.Sprintf("the per-IP port access set %s holds an element the engine cannot model", paSet))
		return
	case m != "":
		r.Result.Decision = "allow"
		r.Result.Reason = EmulateReason{Module: "port_filter", Source: "per_ip_port_access", ListType: paSet, MatchingCIDR: m}
		r.Result.Nftables.SetName = paSet
		r.Result.Explanation = fmt.Sprintf("%s has per-IP access to %s/%d (%s).", ipStr, proto, pn, paSet)
		return
	}
	svc := proto + "_ports_in"
	out, err = emulateListSet(family, "nftban", svc)
	if err != nil {
		notSimulated(r, fmt.Sprintf("the service port set %s could not be read", svc))
		return
	}
	in, ok := portInSet(parseSetElements(out), pn)
	if !ok {
		notSimulated(r, fmt.Sprintf("the service port set %s holds an element the engine cannot model", svc))
		return
	}
	r.Result.Nftables.SetName = svc
	if in {
		r.Result.Decision = "allow"
		r.Result.Reason = EmulateReason{Module: "port_filter", Source: "in_allowed_ports", ListType: svc}
		r.Result.Explanation = fmt.Sprintf("Port %d/%s is in the allowed inbound ports set (%s). Rate and concurrency limits are not simulated.", pn, proto, svc)
		return
	}
	r.Result.Decision = "block"
	r.Result.Reason = EmulateReason{Module: "port_filter", Source: "not_in_allowed_ports", ListType: svc}
	r.Result.Explanation = fmt.Sprintf("Port %d/%s is not in the allowed inbound ports set (%s). Chain policy is drop.", pn, proto, svc)
}

// portInSet reports whether port is an element (or inside a range a-b) of an inet_service
// set. ok=false when an element is neither.
func portInSet(elems []string, port int) (in, ok bool) {
	for _, e := range elems {
		e = cleanElement(e)
		if e == "" {
			continue
		}
		lo, hi, good := portRange(e)
		if !good {
			return false, false
		}
		if port >= lo && port <= hi {
			in = true
		}
	}
	return in, true
}

func portRange(e string) (int, int, bool) {
	a, b, isRange := strings.Cut(e, "-")
	lo, err := strconv.Atoi(a)
	if err != nil {
		return 0, 0, false
	}
	if !isRange {
		return lo, lo, true
	}
	hi, err := strconv.Atoi(b)
	if err != nil || hi < lo {
		return 0, 0, false
	}
	return lo, hi, true
}

// matchAddrPort finds ip . port in an "addr . inet_service" set. ok=false when an element
// cannot be modelled.
func matchAddrPort(elems []string, ipStr string, port int) (match string, ok bool) {
	q := net.ParseIP(ipStr)
	for _, raw := range elems {
		raw = strings.TrimSpace(raw)
		if i := strings.Index(raw, " timeout"); i != -1 {
			raw = raw[:i]
		}
		if i := strings.Index(raw, " expires"); i != -1 {
			raw = raw[:i]
		}
		if raw == "" {
			continue
		}
		a, p, found := strings.Cut(raw, " . ")
		if !found {
			return "", false
		}
		lo, hi, good := portRange(strings.TrimSpace(p))
		if !good {
			return "", false
		}
		a = strings.TrimSpace(a)
		var hit bool
		if strings.Contains(a, "/") {
			_, n, err := net.ParseCIDR(a)
			if err != nil {
				return "", false
			}
			hit = n.Contains(q)
		} else {
			ip := net.ParseIP(a)
			if ip == nil {
				return "", false
			}
			hit = ip.Equal(q)
		}
		if hit && port >= lo && port <= hi && match == "" {
			match = raw
		}
	}
	return match, true
}

// nftListSet runs nft list set and returns the output
func nftListSet(family, table, setName string) (string, error) {
	tableSpec := family + " " + table
	cmd := exec.Command("nft", "list", "set", tableSpec, setName)
	output, err := cmd.CombinedOutput()
	if err != nil {
		return "", err
	}
	return string(output), nil
}

// emulateListSet is the set reader the engine uses (nftListSet; a test fake in unit tests).
var emulateListSet = nftListSet

// checkIPInSet checks if an IP is in a specific nft set
// Returns (match bool, matching_cidr string)
func checkIPInSet(family, table, setName, ipStr string) (bool, string) {
	// Query nftables set (READ operation via nft CLI)
	output, err := emulateListSet(family, table, setName)
	if err != nil {
		// Set doesn't exist or error querying
		return false, ""
	}

	// Parse set elements
	elements := parseSetElements(output)

	// Parse the query IP
	queryIP := net.ParseIP(ipStr)
	if queryIP == nil {
		return false, ""
	}

	// Check each element for match
	// Track best (most specific) match
	var bestMatch string
	bestPrefix := -1

	for _, elem := range elements {
		// Clean element (remove timeout info, whitespace)
		elem = cleanElement(elem)
		if elem == "" {
			continue
		}

		// Check for exact IP match
		if elem == ipStr {
			return true, elem
		}

		// Check for CIDR match
		if strings.Contains(elem, "/") {
			_, cidrNet, err := net.ParseCIDR(elem)
			if err != nil {
				continue
			}

			if cidrNet.Contains(queryIP) {
				// Get prefix length
				prefixLen, _ := cidrNet.Mask.Size()

				// Keep most specific (largest prefix) match
				if prefixLen > bestPrefix {
					bestPrefix = prefixLen
					bestMatch = elem
				}
			}
		} else {
			// Single IP (no CIDR notation)
			elemIP := net.ParseIP(elem)
			if elemIP != nil && elemIP.Equal(queryIP) {
				return true, elem
			}
		}
	}

	if bestMatch != "" {
		return true, bestMatch
	}

	return false, ""
}

// parseSetElements extracts elements from nft list set output
// Example input:
//
//	table ip nftban {
//	  set blacklist_ipv4 {
//	    type ipv4_addr
//	    flags interval
//	    elements = { 1.2.3.4, 10.0.0.0/8, 192.168.1.100 timeout 3600s }
//	  }
//	}
func parseSetElements(nftOutput string) []string {
	var elements []string

	// Find elements section
	lines := strings.Split(nftOutput, "\n")
	inElements := false

	for _, line := range lines {
		trimmed := strings.TrimSpace(line)

		// Start of elements section
		if strings.HasPrefix(trimmed, "elements = {") {
			inElements = true
			// Extract any elements on the same line
			content := strings.TrimPrefix(trimmed, "elements = {")
			content = strings.TrimSuffix(content, "}")
			if content != "" {
				parseElementsLine(content, &elements)
			}
			continue
		}

		// Inside elements section
		if inElements {
			// End of elements section
			if strings.Contains(trimmed, "}") {
				// Get content before closing brace
				content := strings.Split(trimmed, "}")[0]
				if content != "" {
					parseElementsLine(content, &elements)
				}
				break
			}

			// Parse this line's elements
			parseElementsLine(trimmed, &elements)
		}
	}

	return elements
}

// parseElementsLine parses a single line of elements (comma-separated)
func parseElementsLine(line string, elements *[]string) {
	// Split by comma
	parts := strings.Split(line, ",")
	for _, part := range parts {
		part = strings.TrimSpace(part)
		if part != "" {
			*elements = append(*elements, part)
		}
	}
}

// cleanElement removes timeout info and whitespace from an element
// Example: "192.168.1.1 timeout 3600s" -> "192.168.1.1"
func cleanElement(elem string) string {
	// Remove timeout suffix
	if idx := strings.Index(elem, " timeout"); idx != -1 {
		elem = elem[:idx]
	}

	// Remove all whitespace
	elem = strings.TrimSpace(elem)
	elem = strings.ReplaceAll(elem, " ", "")
	elem = strings.ReplaceAll(elem, "\t", "")

	return elem
}
