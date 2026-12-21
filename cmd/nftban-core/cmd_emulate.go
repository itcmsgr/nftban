// =============================================================================
// NFTBan - Packet Emulation Command
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="cmd_emulate"
// meta:type="go"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2025-10-26"
// meta:description="Emulate the decision for a new inbound packet by walking the LIVE ruleset (nft -j): every base chain on the ingress, prerouting and input hooks for the packet's family, the chains they jump to, and the sets they reference. allow/block only when every rule that could decide the packet was evaluated; a rule whose outcome depends on state the engine does not model (rate meters, connection counts, interfaces, NAT) gives not_simulated with the rule and module named; an unreadable chain or set gives unknown with the nft error."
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
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os/exec"
	"sort"
	"strconv"
	"strings"
	"time"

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

// EmulateReason contains the reason for the decision. Detail is the specific reason
// (the rule and set that decided, the rule that is not modelled, or the nft error).
type EmulateReason struct {
	Module       string `json:"module"`
	Source       string `json:"source"`
	ListType     string `json:"list_type"`
	MatchingCIDR string `json:"matching_cidr,omitempty"`
	Detail       string `json:"detail"`
}

// EmulateNftables contains nftables-specific info
type EmulateNftables struct {
	Family     string `json:"family"`
	Table      string `json:"table"`
	Chain      string `json:"chain"`
	SetName    string `json:"set_name,omitempty"`
	RuleHandle int    `json:"rule_handle,omitempty"`
	Rule       string `json:"rule,omitempty"`
}

// EmulateResult represents the emulation result
type EmulateResult struct {
	Query  EmulateQuery    `json:"query"`
	Result EmulateDecision `json:"result"`
}

// EmulateDecision contains the decision details. Decision is one of:
//
//	allow          every rule that could decide the packet was evaluated; one accepts it
//	block          every rule before the dropping rule was evaluated; that rule drops it
//	not_simulated  a rule that can decide the packet depends on something the engine does not model
//	unknown        the data needed was unavailable (nft failed, a chain or set could not be read)
type EmulateDecision struct {
	Decision    string          `json:"decision"`
	Reason      EmulateReason   `json:"reason"`
	Nftables    EmulateNftables `json:"nftables"`
	Explanation string          `json:"explanation"`
	// v1.241 row 1294: the arrival-interface assumption a decision depends on, and the
	// internal-network scope of a ban match (see evalIfaceSet).
	ScopeNote string   `json:"scope_note,omitempty"`
	Trace     []string `json:"trace,omitempty"`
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

// emulateNftJSON runs `nft -j list <args...>` and returns stdout; on failure the error
// carries nft's own message. Read only: the verb is fixed to "list". A variable so unit
// tests can serve a recorded ruleset.
var emulateNftJSON = func(args ...string) ([]byte, error) {
	if len(args) == 0 || args[0] != "list" {
		return nil, fmt.Errorf("emulate reads the ruleset only (nft list), got %q", args)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "nft", "-j", "list")
	cmd.Args = append(cmd.Args, args[1:]...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		msg := strings.Join(strings.Fields(stderr.String()), " ")
		if msg == "" {
			msg = err.Error()
		}
		return nil, errors.New(msg)
	}
	return out, nil
}

// emulateRouteDev returns the interface of the route to addr (`ip -o route get`, the lookup
// the row 1294 scope used): the interface a packet from addr arrives on when the reverse path
// holds, which the anti-spoof rule enforces (fib saddr . iif oif missing drop). A variable so
// unit tests can serve a route.
var emulateRouteDev = func(addr string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "ip", "-o", "route", "get", addr).Output()
	if err != nil {
		return "", err
	}
	f := strings.Fields(string(out))
	for i := 0; i+1 < len(f); i++ {
		if f[i] == "dev" {
			return f[i+1], nil
		}
	}
	return "", errors.New("no interface in the route")
}

// emulatePacket decides a NEW inbound packet from the live ruleset.
func emulatePacket(ipStr, proto, port, direction string) (*EmulateResult, error) {
	parsedIP := net.ParseIP(ipStr)
	if parsedIP == nil {
		return nil, fmt.Errorf("invalid IP address: %s", ipStr)
	}
	family, familyDisplay := "ip", "ipv4"
	if parsedIP.To4() == nil {
		family, familyDisplay = "ip6", "ipv6"
	} else {
		parsedIP = parsedIP.To4()
	}

	chain := direction
	switch direction {
	case "in", "input":
		chain = "input"
	case "out", "output":
		chain = "output"
	case "fwd", "forward":
		chain = "forward"
	}

	result := &EmulateResult{
		Query: EmulateQuery{IP: ipStr, Protocol: proto, Port: port, Direction: direction, Family: familyDisplay},
		Result: EmulateDecision{
			Nftables: EmulateNftables{Family: family, Table: "nftban", Chain: chain},
		},
	}
	r := &result.Result

	if chain != "input" && chain != "forward" {
		setNotSimulated(r, chain+" chain",
			fmt.Sprintf("the %s chain is not modelled: the engine evaluates new inbound (direction in) and forwarded (direction fwd) packets only", chain))
		return result, nil
	}
	e := &emuEngine{fam: family, ip: parsedIP, port: -1, hook: chain}
	switch proto {
	case "", "tcp", "udp":
		e.l4 = proto
	default:
		setNotSimulated(r, "protocol "+proto,
			fmt.Sprintf("protocol %s is not modelled: tcp and udp only", proto))
		return result, nil
	}
	if port != "" {
		pn, err := strconv.Atoi(port)
		if err != nil || pn < 1 || pn > 65535 {
			return nil, fmt.Errorf("invalid port: %s", port)
		}
		e.port = pn
	}

	e.decide(r)
	return result, nil
}

func setNotSimulated(r *EmulateDecision, module, detail string) {
	r.Decision = "not_simulated"
	r.Reason = EmulateReason{Module: module, Source: "not_modelled", ListType: "none", Detail: detail}
	r.Explanation = "NOT SIMULATED: " + detail
}

func setUnknown(r *EmulateDecision, detail string) {
	r.Decision = "unknown"
	r.Reason = EmulateReason{Module: "unknown", Source: "data_unavailable", ListType: "none", Detail: detail}
	r.Explanation = "UNKNOWN: " + detail
}

// ---------------------------------------------------------------------------
// Ruleset walker
// ---------------------------------------------------------------------------

type tri int

const (
	triF tri = iota
	triT
	triU
)

type emuVal struct {
	kind  string // addr | port | str | flags | iface | concat
	ip    net.IP
	port  int
	s     string
	parts []emuVal
}

// emuRuleRef identifies one rule and what it matched.
type emuRuleRef struct {
	fam, table, chain string
	handle            int
	comment           string
	policy            string // set for the chain-policy outcome
	sets              []string
	elem              string // matching element of the first matched set
	elemSet           string
	conds             []string // conditions the engine could not evaluate
	verdict           string
}

func (r emuRuleRef) desc() string {
	if r.policy != "" {
		return fmt.Sprintf("%s %s %s chain policy %s", r.fam, r.table, r.chain, r.policy)
	}
	s := fmt.Sprintf("%s %s %s handle %d", r.fam, r.table, r.chain, r.handle)
	if r.comment != "" {
		s += fmt.Sprintf(" %q", r.comment)
	}
	if len(r.sets) > 0 {
		s += " [@" + strings.Join(r.sets, " @") + "]"
	}
	return s
}

// module names the NFTBan module a rule belongs to, from its chain, sets and comment.
func (r emuRuleRef) module() string {
	keys := append([]string{r.chain}, r.sets...)
	for _, m := range emuModules {
		for _, k := range keys {
			if strings.HasPrefix(k, m.prefix) {
				return m.name
			}
		}
	}
	if r.table != "nftban" {
		return "table " + r.fam + " " + r.table
	}
	if r.policy != "" {
		return "chain policy"
	}
	if r.comment != "" {
		return r.comment
	}
	return "chain " + r.chain
}

var emuModules = []struct{ prefix, name string }{
	{"whitelist_", "whitelist"},
	{"blacklist_manual_", "manual ban"},
	{"blacklist_", "blacklist (feeds, GeoBan, bans)"},
	{"geoban", "GeoBan"},
	{"campaign_prefix_", "BotScan campaign prefix"},
	{"port_allow_", "per-IP port access"},
	{"http_bot", "BotGuard"},
	{"connlimit_", "concurrency limit"},
	{"syn_meter", "SYN rate limit"},
	{"syn_prefix_meter", "SYN prefix rate limit"},
	{"ddos", "DDoS"},
	{"portscan", "PortScan"},
	{"sanity", "packet sanity"},
	{"synproxy", "SYNPROXY"},
	{"tcp_ports_in", "service ports"},
	{"udp_ports_in", "service ports"},
	{"ssh_ports", "SSH ports"},
}

type emuPossible struct {
	rule emuRuleRef
	what string // accept | drop
}

type emuOutcome struct {
	kind string // accept | drop | fall
	rule emuRuleRef
}

type emuChain struct {
	policy string
	rules  []map[string]any
}

type emuBase struct {
	fam, table, name, hook string
	prio                   int
}

type emuEngine struct {
	hook string // input | forward: the hook whose base chains the packet traverses
	fam  string
	ip   net.IP
	l4   string // tcp | udp | "" (not given)
	port int    // -1 = not given

	chains map[string]*emuChain
	sets   map[string][]any

	unknown   string
	notSim    string
	notSimMod string
	notSimRef *emuRuleRef
	possible  []emuPossible
	evaluated int
	trace     []string
	depth     int

	// per rule, while evaluating it
	cur *emuRuleRef

	// arrival interface from the route to the source (looked up once, only when a rule's
	// outcome depends on a non-empty interface set), and the scope notes it produced
	routeDone  bool
	routeDev   string
	routeErr   error
	scopeNotes []string
}

// arrival returns the interface the packet is assumed to arrive on: the route to its source.
func (e *emuEngine) arrival() (string, error) {
	if !e.routeDone {
		e.routeDone = true
		e.routeDev, e.routeErr = emulateRouteDev(e.ip.String())
	}
	return e.routeDev, e.routeErr
}

// ifaceSetMatch reports whether a match expression is `iifname|iif [!=|==] @set`.
func ifaceSetMatch(v any) (set, op string, ok bool) {
	m, _ := v.(map[string]any)
	l, _ := m["left"].(map[string]any)
	mm, _ := l["meta"].(map[string]any)
	k := asStr(mm["key"])
	r := asStr(m["right"])
	if (k != "iifname" && k != "iif") || !strings.HasPrefix(r, "@") {
		return "", "", false
	}
	return r[1:], asStr(m["op"]), true
}

// emuBanKinds names every ban kind the template scopes off internal ingress (the manual and the
// unified ban sets both carry `iifname != @fwd_antispoof_ifaces`).
const emuBanKinds = "bans (manual, CIDR, feed, GeoBan) apply to WAN ingress only"

// evalIfaceSet decides `iifname [!=|==] @set` for a rule whose other matches can apply
// (v1.241 rows 1294/1298/1305, owner decision table). The arrival interface is not known; the
// route to the source counts only where the loaded anti-spoof rule enforces it:
//
//	set empty                               exact (!= true, == false), no lookup
//	`== @set`, set not empty                not modelled (arrival interface)
//	`!= @set ... drop`, source routed via an interface NOT in the set, and after this rule
//	  the loaded ruleset drops a packet from a set interface whose source is not routed there
//	  (`iifname @set fib saddr . iif oif missing drop`: in the same chain, as on forward, or in
//	  fwd_hostzone for the interfaces of @fwd_hostrow_ifaces, as on input) with no rule
//	  that can accept it in between -> exact: the packet is dropped on every interface
//	  otherwise                             not modelled, naming the uncovered interfaces
//	`!= @set ... drop`, source routed via an interface in the set -> not modelled, scope note
//	set or route unreadable                 unknown with the reason
func (e *emuEngine) evalIfaceSet(fam, table, name, op, verdict string) (tri, string) {
	e.cur.sets = appendUniq(e.cur.sets, name)
	elems, err := e.set(fam, table, name)
	if err != nil {
		e.unknown = fmt.Sprintf("set %s unreadable: %v", name, err)
		return triF, ""
	}
	if len(elems) == 0 {
		if op == "!=" {
			return triT, ""
		}
		return triF, ""
	}
	ifs := emuIfaces(elems)
	if op != "!=" || verdict != "drop" {
		return triU, fmt.Sprintf("arrival interface match (@%s: %s)", name, strings.Join(ifs, ", "))
	}
	dev, err := e.arrival()
	if err != nil {
		e.unknown = fmt.Sprintf("the route to %s could not be read, so it is not known whether %s applies (it skips @%s: %s): %v",
			e.ip, e.cur.desc(), name, strings.Join(ifs, ", "), err)
		return triF, ""
	}
	src, traffic := e.ip.String(), "traffic"
	if e.hook == "forward" {
		traffic = "forwarded traffic"
	}
	scope := fmt.Sprintf("%s; they do not apply to %s entering from internal interfaces (%s).", emuBanKinds, traffic, strings.Join(ifs, ", "))
	for _, i := range ifs {
		if i == dev {
			note := fmt.Sprintf("%s is reached via internal interface %s: %s Whether %s applies depends on the interface the packet arrives on, which the engine does not model.",
				src, dev, scope, e.cur.desc())
			e.scopeNotes = appendUniq(e.scopeNotes, note)
			return triU, fmt.Sprintf("arrival interface: %s is reached via internal interface %s; %s", src, dev, emuBanKinds)
		}
	}
	spoof, uncovered, why, err := e.antispoofGaps(fam, table, name, ifs)
	if err != nil {
		e.unknown = err.Error()
		return triF, ""
	}
	if why != "" || len(uncovered) > 0 {
		if why == "" {
			why = "not in @fwd_hostrow_ifaces, so the anti-spoof rule does not run for them"
		}
		gap := strings.Join(uncovered, ", ")
		if gap == "" {
			gap = strings.Join(ifs, ", ")
		}
		note := fmt.Sprintf("The route to %s leaves by %s; %s A packet from %s arriving on internal interface(s) %s skips %s and is not dropped by anti-spoof (%s).",
			src, dev, scope, src, gap, e.cur.desc(), why)
		e.scopeNotes = appendUniq(e.scopeNotes, note)
		return triU, fmt.Sprintf("arrival on internal interface(s) %s skips this rule; anti-spoof does not cover them (%s)", gap, why)
	}
	e.scopeNotes = appendUniq(e.scopeNotes, fmt.Sprintf(
		"The route to %s leaves by %s (not internal); %s A packet from %s arriving on an internal interface is dropped by the anti-spoof rule %s (fib saddr . iif oif missing), on any other interface by %s.",
		src, dev, scope, src, spoof, e.cur.desc()))
	return triT, ""
}

func emuIfaces(elems []any) []string {
	var ifs []string
	for _, el := range elems {
		ifs = append(ifs, strings.Trim(elemString(el), `"`))
	}
	return ifs
}

// isAntispoofDrop: `iifname @set ... fib ... drop`.
func isAntispoofDrop(r map[string]any, set string) bool {
	var hasFib, hasDrop, onSet bool
	for _, x := range asList(r["expr"]) {
		m, _ := x.(map[string]any)
		if _, ok := m["drop"]; ok {
			hasDrop = true
		}
		if mt, ok := m["match"]; ok {
			if s, op, ok := ifaceSetMatch(mt); ok && s == set && op == "==" {
				onSet = true
			}
			if l, _ := mt.(map[string]any)["left"].(map[string]any); l != nil {
				if _, ok := l["fib"]; ok {
					hasFib = true
				}
			}
		}
	}
	return hasFib && hasDrop && onSet
}

// antispoofGaps checks, in the LOADED ruleset, that a packet skipping the current rule because
// it arrives on an interface of @set reaches an anti-spoof drop before anything can accept it:
// after the current rule, either the same chain has `iifname @set fib ... drop` (forward), or it
// jumps to fwd_hostzone for `iifname @fwd_hostrow_ifaces` and fwd_hostzone has that drop
// (input). A rule in between that can accept the packet stops the proof. It returns the rule that
// drops, the set interfaces it does not cover, or why the ruleset does not enforce it.
func (e *emuEngine) antispoofGaps(fam, table, set string, ifs []string) (string, []string, string, error) {
	c, err := e.chain(fam, table, e.cur.chain)
	if err != nil {
		return "", nil, "", fmt.Errorf("chain %s %s %s unreadable: %v", fam, table, e.cur.chain, err)
	}
	after := false
	for _, r := range c.rules {
		ref := emuRuleRef{fam: fam, table: table, chain: e.cur.chain, handle: asInt(r["handle"]), comment: asStr(r["comment"])}
		if ref.handle == e.cur.handle {
			after = true
			continue
		}
		if !after {
			continue
		}
		if isAntispoofDrop(r, set) {
			return ref.desc(), nil, "", nil
		}
		toHostzone, hasAccept := false, false
		for _, x := range asList(r["expr"]) {
			m, _ := x.(map[string]any)
			if _, ok := m["accept"]; ok {
				hasAccept = true
			}
			if j, ok := m["jump"].(map[string]any); ok && asStr(j["target"]) == "fwd_hostzone" {
				if s, op, ok := ifaceSetMatch(asFirstMatch(r)); ok && s == "fwd_hostrow_ifaces" && op == "==" {
					toHostzone = true
				}
			}
		}
		if toHostzone {
			hz, err := e.chain(fam, table, "fwd_hostzone")
			if err != nil {
				return "", nil, "", fmt.Errorf("chain %s %s fwd_hostzone unreadable: %v", fam, table, err)
			}
			spoof := ""
			for _, hr := range hz.rules {
				if isAntispoofDrop(hr, set) {
					spoof = emuRuleRef{fam: fam, table: table, chain: "fwd_hostzone", handle: asInt(hr["handle"]), comment: asStr(hr["comment"])}.desc()
					break
				}
			}
			if spoof == "" {
				return "", nil, "no anti-spoof drop (iifname @" + set + " fib ... drop) in fwd_hostzone", nil
			}
			rowElems, err := e.set(fam, table, "fwd_hostrow_ifaces")
			if err != nil {
				return "", nil, "", fmt.Errorf("set fwd_hostrow_ifaces unreadable: %v", err)
			}
			have := map[string]bool{}
			for _, i := range emuIfaces(rowElems) {
				have[i] = true
			}
			var gaps []string
			for _, i := range ifs {
				if !have[i] {
					gaps = append(gaps, i)
				}
			}
			return spoof, gaps, "", nil
		}
		if hasAccept && e.canMatch(fam, table, r, ref) {
			return "", nil, "a rule that can accept the packet comes first: " + ref.desc(), nil
		}
	}
	return "", nil, "no anti-spoof drop (iifname @" + set + " fib ... drop) after this rule in the loaded ruleset", nil
}

// canMatch evaluates a rule's matches without recording anything (the state is restored).
func (e *emuEngine) canMatch(fam, table string, r map[string]any, ref emuRuleRef) bool {
	cur, notes, unk, ns := e.cur, e.scopeNotes, e.unknown, e.notSim
	e.cur = &ref
	st, _, _ := e.evalRule(fam, table, r)
	failed := e.unknown != ""
	e.cur, e.scopeNotes, e.unknown, e.notSim = cur, notes, unk, ns
	return failed || st != triF
}

func asList(v any) []any {
	l, _ := v.([]any)
	return l
}

// asFirstMatch returns the first match expression of a rule.
func asFirstMatch(r map[string]any) any {
	for _, x := range asList(r["expr"]) {
		if m, ok := x.(map[string]any)["match"]; ok {
			return m
		}
	}
	return nil
}

func (e *emuEngine) list(args ...string) ([]map[string]any, error) {
	out, err := emulateNftJSON(args...)
	if err != nil {
		return nil, err
	}
	var doc struct {
		Nftables []map[string]any `json:"nftables"`
	}
	if err := json.Unmarshal(out, &doc); err != nil {
		return nil, fmt.Errorf("unparseable nft JSON: %v", err)
	}
	return doc.Nftables, nil
}

func asInt(v any) int {
	if f, ok := v.(float64); ok {
		return int(f)
	}
	return 0
}

func asStr(v any) string {
	s, _ := v.(string)
	return s
}

// baseChains lists the base chains a new inbound packet of this family traverses.
func (e *emuEngine) baseChains() ([]emuBase, error) {
	objs, err := e.list("list", "chains")
	if err != nil {
		return nil, err
	}
	hookOrder := map[string]int{"ingress": 0, "prerouting": 1, e.hook: 2}
	var out []emuBase
	for _, o := range objs {
		c, ok := o["chain"].(map[string]any)
		if !ok {
			continue
		}
		hook := asStr(c["hook"])
		fam := asStr(c["family"])
		if _, ok := hookOrder[hook]; !ok {
			continue
		}
		if !(fam == e.fam || fam == "inet" || (fam == "netdev" && hook == "ingress")) {
			continue
		}
		out = append(out, emuBase{fam: fam, table: asStr(c["table"]), name: asStr(c["name"]), hook: hook, prio: asInt(c["prio"])})
	}
	sort.SliceStable(out, func(i, j int) bool {
		if hookOrder[out[i].hook] != hookOrder[out[j].hook] {
			return hookOrder[out[i].hook] < hookOrder[out[j].hook]
		}
		return out[i].prio < out[j].prio
	})
	return out, nil
}

func (e *emuEngine) chain(fam, table, name string) (*emuChain, error) {
	key := fam + " " + table + " " + name
	if c, ok := e.chains[key]; ok {
		return c, nil
	}
	objs, err := e.list("list", "chain", fam, table, name)
	if err != nil {
		return nil, err
	}
	c := &emuChain{}
	for _, o := range objs {
		if ch, ok := o["chain"].(map[string]any); ok {
			c.policy = asStr(ch["policy"])
		}
		if r, ok := o["rule"].(map[string]any); ok {
			c.rules = append(c.rules, r)
		}
	}
	e.chains[key] = c
	return c, nil
}

func (e *emuEngine) set(fam, table, name string) ([]any, error) {
	key := fam + " " + table + " " + name
	if s, ok := e.sets[key]; ok {
		return s, nil
	}
	objs, err := e.list("list", "set", fam, table, name)
	if err != nil {
		return nil, err
	}
	var elems []any
	for _, o := range objs {
		if s, ok := o["set"].(map[string]any); ok {
			if el, ok := s["elem"].([]any); ok {
				elems = el
			}
		}
	}
	e.sets[key] = elems
	return elems, nil
}

// decide evaluates every relevant base chain and fills r.
func (e *emuEngine) decide(r *EmulateDecision) {
	e.chains = map[string]*emuChain{}
	e.sets = map[string][]any{}
	bases, err := e.baseChains()
	if err != nil {
		setUnknown(r, "cannot list the ruleset chains: "+err.Error())
		return
	}
	haveNftban := false
	for _, b := range bases {
		if b.table == "nftban" && b.hook == e.hook && b.fam == e.fam {
			haveNftban = true
		}
	}
	if !haveNftban {
		setUnknown(r, fmt.Sprintf("no %s chain in table %s nftban: the NFTBan ruleset is not loaded", e.hook, e.fam))
		return
	}

	type baseResult struct {
		b       emuBase
		verdict string // allow | block | not_simulated | unknown
		ref     emuRuleRef
		detail  string
		module  string
	}
	var results []baseResult
	for _, b := range bases {
		e.possible = nil
		e.evaluated = 0
		o := e.walk(b.fam, b.table, b.name, false)
		br := baseResult{b: b}
		switch {
		case e.unknown != "":
			setUnknown(r, e.unknown)
			r.Trace = e.trace
			return
		case e.notSim != "":
			br.verdict, br.detail, br.module = "not_simulated", e.notSim, e.notSimMod
			if e.notSimRef != nil {
				br.ref = *e.notSimRef
			}
		default:
			if o.kind == "fall" {
				pol := "accept"
				if c := e.chains[b.fam+" "+b.table+" "+b.name]; c != nil && c.policy != "" {
					pol = c.policy
				}
				o = emuOutcome{kind: pol, rule: emuRuleRef{fam: b.fam, table: b.table, chain: b.name, policy: pol}}
			}
			if b.table == "nftban" && b.hook == "input" && e.hook == "input" && b.fam == e.fam {
				e.trace = append(e.trace, emuSummary(o, e.possible)...)
			}
			var all []string
			nAcc, nDrop := 0, 0
			for _, p := range e.possible {
				all = append(all, fmt.Sprintf("%s may %s (%s)", p.rule.desc(), p.what, strings.Join(p.rule.conds, "; ")))
				if p.what == "accept" {
					nAcc++
				} else {
					nDrop++
				}
			}
			br.ref = o.rule
			switch {
			case o.kind == "accept" && nDrop > 0:
				br.verdict, br.module = "not_simulated", e.possible[0].rule.module()
				br.detail = fmt.Sprintf("%s accepts the packet only if no earlier rule drops it; that depends on what the engine does not model: %s",
					o.rule.desc(), emuJoin(all))
			case o.kind == "accept":
				br.verdict = "allow"
				br.detail = fmt.Sprintf("accepted by %s%s; all %d rules with a verdict on the path were evaluated", o.rule.desc(), elemNote(o.rule), e.evaluated)
			case nAcc > 0:
				br.verdict, br.module = "not_simulated", e.possible[0].rule.module()
				br.detail = fmt.Sprintf("%s drops the packet unless an earlier rule accepts it; that depends on what the engine does not model: %s",
					o.rule.desc(), emuJoin(all))
			default:
				br.verdict = "block"
				br.detail = fmt.Sprintf("dropped by %s%s; all %d rules with a verdict on the path were evaluated", o.rule.desc(), elemNote(o.rule), e.evaluated)
			}
		}
		if br.verdict == "not_simulated" && len(e.possible) > 0 && (e.l4 == "" || e.port < 0) {
			br.module = "protocol/port not given"
			br.detail = "protocol and port not given, so rules that match on them cannot be decided: " + br.detail
		}
		if br.module == "" {
			br.module = br.ref.module()
		}
		e.trace = append(e.trace, fmt.Sprintf("%s %s %s (%s): %s", b.fam, b.table, b.name, b.hook, br.verdict))
		results = append(results, br)
	}

	// Every base chain must accept the packet. not_simulated outranks block (a NAT or a
	// state-dependent rule may change the path), block outranks allow.
	rank := map[string]int{"allow": 0, "block": 1, "not_simulated": 2}
	best := -1
	for i, br := range results {
		if best < 0 || rank[br.verdict] > rank[results[best].verdict] ||
			(br.verdict == "allow" && results[best].verdict == "allow" && br.b.table == "nftban" && br.b.hook == e.hook) {
			best = i
		}
	}
	br := results[best]
	r.Trace = e.trace
	r.Nftables = EmulateNftables{Family: br.b.fam, Table: br.b.table, Chain: br.b.name,
		RuleHandle: br.ref.handle, Rule: br.ref.desc(), SetName: br.ref.elemSet}
	switch br.verdict {
	case "not_simulated":
		setNotSimulated(r, br.module, br.detail)
	default:
		r.Decision = br.verdict
		list := "none"
		if br.ref.elemSet != "" {
			list = br.ref.elemSet
		}
		r.Reason = EmulateReason{Module: br.module, Source: "rule", ListType: list, MatchingCIDR: br.ref.elem, Detail: br.detail}
		if br.verdict == "allow" {
			r.Explanation = "ALLOW: " + br.detail
		} else {
			r.Explanation = "BLOCK: " + br.detail
		}
	}
	if len(e.scopeNotes) > 0 {
		r.ScopeNote = strings.Join(e.scopeNotes, " ")
		r.Reason.Detail += " " + r.ScopeNote
		r.Explanation += " " + r.ScopeNote
	}
}

func emuJoin(items []string) string {
	if len(items) > 4 {
		return strings.Join(items[:4], "; ") + fmt.Sprintf("; and %d more", len(items)-4)
	}
	return strings.Join(items, "; ")
}

func elemNote(r emuRuleRef) string {
	if r.elem == "" {
		return ""
	}
	return fmt.Sprintf(", element %s of @%s", r.elem, r.elemSet)
}

// walk evaluates one chain. uncertain = the path into this chain depends on a condition
// the engine could not evaluate, so any verdict here is only possible.
func (e *emuEngine) walk(fam, table, name string, uncertain bool) emuOutcome {
	e.depth++
	defer func() { e.depth-- }()
	if e.depth > 16 {
		e.notSim, e.notSimMod = "chain nesting deeper than 16 at "+name, "chain "+name
		return emuOutcome{kind: "fall"}
	}
	c, err := e.chain(fam, table, name)
	if err != nil {
		e.unknown = fmt.Sprintf("chain %s %s %s unreadable: %v", fam, table, name, err)
		return emuOutcome{kind: "fall"}
	}
	for _, rule := range c.rules {
		ref := emuRuleRef{fam: fam, table: table, chain: name, handle: asInt(rule["handle"]), comment: asStr(rule["comment"])}
		e.cur = &ref
		st, verdict, target := e.evalRule(fam, table, rule)
		if e.unknown != "" || e.notSim != "" {
			return emuOutcome{kind: "fall"}
		}
		if verdict != "" {
			e.evaluated++
		}
		if st == triF || verdict == "" || verdict == "continue" {
			continue
		}
		unc := uncertain || st == triU
		if unc && len(ref.conds) == 0 {
			ref.conds = []string{"reached only through an earlier jump or return that depends on state not modelled"}
		}
		if st == triU {
			e.trace = append(e.trace, ref.desc()+": "+verdict+" depends on "+strings.Join(ref.conds, "; "))
		}
		switch verdict {
		case "accept", "drop":
			if unc {
				e.possible = append(e.possible, emuPossible{rule: ref, what: verdict})
				if st == triT {
					return emuOutcome{kind: "fall"}
				}
				continue
			}
			return emuOutcome{kind: verdict, rule: ref}
		case "return":
			if st == triT {
				return emuOutcome{kind: "fall"}
			}
			uncertain = true
		case "jump", "goto":
			sub := e.walk(fam, table, target, unc)
			if e.unknown != "" || e.notSim != "" {
				return emuOutcome{kind: "fall"}
			}
			if !unc && (sub.kind != "fall" || verdict == "goto") {
				return sub
			}
		default:
			if len(ref.conds) == 0 {
				ref.conds = []string{verdict}
			}
			e.notSim = fmt.Sprintf("%s can decide the packet (%s), which the engine does not model", ref.desc(), strings.Join(ref.conds, "; "))
			e.notSimMod = ref.module()
			e.notSimRef = &ref
			return emuOutcome{kind: "fall"}
		}
	}
	return emuOutcome{kind: "fall"}
}

// evalRule returns whether the rule matches the packet (F/T/U), its verdict
// (accept|drop|return|jump|goto|continue|"" or the name of an unmodelled verdict) and
// the jump target.
func (e *emuEngine) evalRule(fam, table string, rule map[string]any) (tri, string, string) {
	exprs, _ := rule["expr"].([]any)
	st := triT
	verdict, target := "", ""
	ref := e.cur
	var ifaceSets [][2]string // `iifname [!=|==] @set`, decided after the other matches
	for _, x := range exprs {
		m, ok := x.(map[string]any)
		if !ok {
			continue
		}
		for k, v := range m {
			switch k {
			case "match":
				if set, op, ok := ifaceSetMatch(v); ok && (op == "==" || op == "!=") {
					ifaceSets = append(ifaceSets, [2]string{set, op})
					continue
				}
				mt, why := e.evalMatch(fam, table, v)
				if e.unknown != "" {
					return triF, "", ""
				}
				if mt == triF {
					st = triF
				} else if mt == triU && st != triF {
					st = triU
					ref.conds = append(ref.conds, why)
				}
			case "counter", "log", "notrack", "mangle", "meta", "ct":
				// no effect on the verdict
			case "set":
				sm, _ := v.(map[string]any)
				if name := strings.TrimPrefix(asStr(sm["set"]), "@"); name != "" {
					ref.sets = appendUniq(ref.sets, name)
				}
				if stm, ok := sm["stmt"].([]any); ok && len(stm) > 0 && st != triF {
					st = triU
					var lim []string
					for _, s := range stm {
						if sx, ok := s.(map[string]any); ok {
							for sk, sv := range sx {
								lim = append(lim, emuLimitDesc(sk, sv))
							}
						}
					}
					ref.conds = append(ref.conds, fmt.Sprintf("per-source meter %s: %s (live traffic state)", asStr(sm["set"]), strings.Join(lim, ", ")))
				}
			case "limit", "quota", "ct count":
				// Live state. It changes the outcome only of a rule that has a verdict: walk skips
				// a rule without one (a limited log rule), so this never reaches the decision.
				if st != triF {
					st = triU
					ref.conds = append(ref.conds, emuLimitDesc(k, v)+" (live traffic state)")
				}
			case "accept", "drop", "return", "continue":
				verdict = k
			case "reject":
				verdict = "drop"
			case "jump", "goto":
				verdict = k
				if jm, ok := v.(map[string]any); ok {
					target = asStr(jm["target"])
				}
			case "dnat", "redirect", "tproxy":
				verdict = k
				ref.conds = append(ref.conds, k+": the packet may leave the input path (NAT)")
			case "queue", "vmap", "synproxy", "fwd", "dup", "flow":
				// verdict-bearing statements the engine does not model
				verdict = k
				ref.conds = append(ref.conds, k+" statement not modelled")
			default:
				// xt (iptables compat), fib, or anything newer: an unmodelled condition
				if st != triF {
					st = triU
					ref.conds = append(ref.conds, k+" not modelled")
				}
			}
		}
	}
	// Interface-set matches last: the route lookup they may need runs only when the rest of
	// the rule can match, so it never decides (or fails) a rule that does not apply.
	for _, is := range ifaceSets {
		if st == triF || verdict == "" || verdict == "continue" {
			break
		}
		switch mt, why := e.evalIfaceSet(fam, table, is[0], is[1], verdict); mt {
		case triF:
			if e.unknown != "" {
				return triF, "", ""
			}
			st = triF
		case triU:
			st = triU
			ref.conds = append(ref.conds, why)
		}
	}
	return st, verdict, target
}

// emuLimitDesc renders a live-state statement with the values of the loaded rule:
// limit {rate, per, burst, inv} -> "limit rate [over ]25/second burst 50"; ct count {val, inv}
// -> "ct count [over ]15"; anything else -> its name.
func emuLimitDesc(k string, v any) string {
	m, _ := v.(map[string]any)
	over := ""
	if inv, _ := m["inv"].(bool); inv {
		over = "over "
	}
	switch k {
	case "limit":
		s := fmt.Sprintf("limit rate %s%v/%s", over, m["rate"], asStr(m["per"]))
		if u := asStr(m["rate_unit"]); u != "" && u != "packets" {
			s = fmt.Sprintf("limit rate %s%v %s/%s", over, m["rate"], u, asStr(m["per"]))
		}
		if b, ok := m["burst"]; ok && asInt(b) > 0 {
			s += fmt.Sprintf(" burst %v", b)
		}
		return s
	case "ct count":
		return fmt.Sprintf("ct count %s%v", over, m["val"])
	}
	return k
}

// emuBanModules: modules whose match is a ban (used for the "ban evaluation" line).
var emuBanModules = map[string]bool{"manual ban": true, "blacklist (feeds, GeoBan, bans)": true, "GeoBan": true,
	"BotScan campaign prefix": true, "BotGuard": true}

// emuSummary returns the per-group lines `nftban emulate` prints, as trace lines with a fixed
// prefix (port policy:, ban evaluation:, rate limit:, not modelled:). o is the outcome of the
// NFTBan input chain walk, possible the verdict rules whose match depends on state not modelled.
func emuSummary(o emuOutcome, possible []emuPossible) []string {
	// The port policy is the outcome when every live-state rule lets the packet through: the
	// first such rule that accepts it, else the walk's own outcome.
	pass := o
	for _, p := range possible {
		if p.what == "accept" {
			pass = emuOutcome{kind: "accept", rule: p.rule}
			break
		}
	}
	out := []string{fmt.Sprintf("port policy: %s by %s%s", pass.kind, pass.rule.desc(), elemNote(pass.rule))}
	m := pass.rule.module()
	switch {
	case pass.kind == "drop" && emuBanModules[m]:
		out = append(out, fmt.Sprintf("ban evaluation: match (%s) by %s%s", m, pass.rule.desc(), elemNote(pass.rule)))
	case pass.kind == "accept" && m == "whitelist":
		out = append(out, fmt.Sprintf("ban evaluation: whitelisted by %s%s", pass.rule.desc(), elemNote(pass.rule)))
	default:
		out = append(out, "ban evaluation: pass")
	}
	if len(possible) == 0 {
		out = append(out, "rate limit: none on the path")
	}
	for _, p := range possible {
		group := "not modelled"
		for _, c := range p.rule.conds {
			if strings.Contains(c, "live traffic state") {
				group = "rate limit"
			}
		}
		then := "drop"
		if p.what == "accept" {
			then = fmt.Sprintf("accept; when exceeded the packet continues to %s (%s)", o.rule.desc(), o.kind)
		}
		out = append(out, fmt.Sprintf("%s: %s: %s -> %s", group, p.rule.desc(), strings.Join(p.rule.conds, "; "), then))
	}
	return out
}

func appendUniq(s []string, v string) []string {
	for _, x := range s {
		if x == v {
			return s
		}
	}
	return append(s, v)
}

// evalMatch evaluates one match expression.
func (e *emuEngine) evalMatch(fam, table string, v any) (tri, string) {
	m, _ := v.(map[string]any)
	op := asStr(m["op"])
	left, dep, why := e.left(m["left"])
	if dep == triF {
		return triF, ""
	}
	if dep == triU {
		// An empty named set decides the match whatever the value: nothing is in it.
		if rv := asStr(m["right"]); strings.HasPrefix(rv, "@") && (op == "==" || op == "in" || op == "!=") {
			e.cur.sets = appendUniq(e.cur.sets, rv[1:])
			elems, err := e.set(fam, table, rv[1:])
			if err != nil {
				e.unknown = fmt.Sprintf("set %s unreadable: %v", rv[1:], err)
				return triF, ""
			}
			if len(elems) == 0 {
				if op == "!=" {
					return triT, ""
				}
				return triF, ""
			}
		}
		return triU, why
	}
	if left.kind == "iface" {
		if s, ok := m["right"].(string); ok && s == "lo" && (op == "==" || op == "!=") {
			if op == "==" {
				return triF, ""
			}
			return triT, ""
		}
		return triU, fmt.Sprintf("arrival interface match (%v)", m["right"])
	}
	var res tri
	switch op {
	case "==", "in", "!=":
		res = e.contains(fam, table, m["right"], left, op)
		if op == "!=" {
			switch res {
			case triT:
				res = triF
			case triF:
				res = triT
			}
		}
	case "<", ">", "<=", ">=":
		n, ok := m["right"].(float64)
		if left.kind != "port" || !ok {
			return triU, "comparison " + op + " not modelled"
		}
		p, rn := left.port, int(n)
		cmp := map[string]bool{"<": p < rn, ">": p > rn, "<=": p <= rn, ">=": p >= rn}[op]
		res = triF
		if cmp {
			res = triT
		}
	default:
		return triU, "operator " + op + " not modelled"
	}
	if e.unknown != "" {
		return triF, ""
	}
	if res == triU {
		return triU, fmt.Sprintf("match on %v not modelled", m["right"])
	}
	return res, ""
}

// left resolves the packet value a match tests. dep F = the expression implies a
// protocol the packet does not have (the rule cannot match).
func (e *emuEngine) left(l any) (emuVal, tri, string) {
	m, _ := l.(map[string]any)
	for k, v := range m {
		switch k {
		case "payload":
			p, _ := v.(map[string]any)
			proto, field := asStr(p["protocol"]), asStr(p["field"])
			switch proto {
			case "ip", "ip6":
				if proto != e.fam {
					return emuVal{}, triF, ""
				}
				switch field {
				case "saddr":
					return emuVal{kind: "addr", ip: e.ip}, triT, ""
				case "protocol", "nexthdr":
					if e.l4 == "" {
						return emuVal{}, triU, "protocol not given"
					}
					return emuVal{kind: "str", s: e.l4}, triT, ""
				}
				return emuVal{}, triU, proto + " " + field + " not modelled"
			case "tcp", "udp", "th":
				if e.l4 == "" {
					return emuVal{}, triU, "protocol not given"
				}
				if proto != "th" && proto != e.l4 {
					return emuVal{}, triF, ""
				}
				switch field {
				case "dport":
					if e.port < 0 {
						return emuVal{}, triU, "port not given"
					}
					return emuVal{kind: "port", port: e.port}, triT, ""
				case "flags":
					return emuVal{kind: "flags"}, triT, ""
				}
				return emuVal{}, triU, proto + " " + field + " not modelled"
			case "icmp", "icmpv6":
				if e.l4 != "" {
					return emuVal{}, triF, ""
				}
				return emuVal{}, triU, "protocol not given"
			}
			return emuVal{}, triU, proto + " " + field + " not modelled"
		case "meta":
			mm, _ := v.(map[string]any)
			switch asStr(mm["key"]) {
			case "iif", "iifname":
				return emuVal{kind: "iface"}, triT, ""
			case "l4proto":
				if e.l4 == "" {
					return emuVal{}, triU, "protocol not given"
				}
				return emuVal{kind: "str", s: e.l4}, triT, ""
			case "nfproto":
				return emuVal{kind: "str", s: map[string]string{"ip": "ipv4", "ip6": "ipv6"}[e.fam]}, triT, ""
			}
			return emuVal{}, triU, "meta " + asStr(mm["key"]) + " not modelled"
		case "ct":
			cm, _ := v.(map[string]any)
			if asStr(cm["key"]) == "state" {
				return emuVal{kind: "str", s: "new"}, triT, ""
			}
			return emuVal{}, triU, "ct " + asStr(cm["key"]) + " not modelled"
		case "concat":
			parts, _ := v.([]any)
			out := emuVal{kind: "concat"}
			for _, p := range parts {
				pv, dep, why := e.left(p)
				if dep != triT {
					return emuVal{}, dep, why
				}
				out.parts = append(out.parts, pv)
			}
			return out, triT, ""
		default:
			return emuVal{}, triU, k + " expression not modelled"
		}
	}
	return emuVal{}, triU, "empty expression"
}

// contains tests v against the right-hand side: a named set (@name), an anonymous
// set, a list, or a single value.
func (e *emuEngine) contains(fam, table string, right any, v emuVal, op string) tri {
	switch rv := right.(type) {
	case string:
		if strings.HasPrefix(rv, "@") {
			name := rv[1:]
			e.cur.sets = appendUniq(e.cur.sets, name)
			elems, err := e.set(fam, table, name)
			if err != nil {
				e.unknown = fmt.Sprintf("set %s unreadable: %v", name, err)
				return triF
			}
			res, hit := anyElem(elems, v, op)
			if res == triT && e.cur.elem == "" {
				e.cur.elem, e.cur.elemSet = hit, name
			}
			return res
		}
		return elemMatch(rv, v, op)
	case []any:
		res, _ := anyElem(rv, v, op)
		return res
	case map[string]any:
		if s, ok := rv["set"].([]any); ok {
			res, _ := anyElem(s, v, op)
			return res
		}
		return elemMatch(rv, v, op)
	}
	return elemMatch(right, v, op)
}

func anyElem(elems []any, v emuVal, op string) (tri, string) {
	res := triF
	for _, el := range elems {
		switch elemMatch(el, v, op) {
		case triT:
			return triT, elemString(el)
		case triU:
			res = triU
		}
	}
	return res, ""
}

func unwrapElem(el any) any {
	if m, ok := el.(map[string]any); ok {
		if w, ok := m["elem"].(map[string]any); ok {
			return w["val"]
		}
	}
	return el
}

func elemString(el any) string {
	el = unwrapElem(el)
	switch x := el.(type) {
	case string:
		return x
	case float64:
		return strconv.Itoa(int(x))
	case map[string]any:
		if p, ok := x["prefix"].(map[string]any); ok {
			return fmt.Sprintf("%s/%d", asStr(p["addr"]), asInt(p["len"]))
		}
		if r, ok := x["range"].([]any); ok && len(r) == 2 {
			return elemString(r[0]) + "-" + elemString(r[1])
		}
		if c, ok := x["concat"].([]any); ok {
			var s []string
			for _, p := range c {
				s = append(s, elemString(p))
			}
			return strings.Join(s, " . ")
		}
	}
	return fmt.Sprintf("%v", el)
}

var l4Numbers = map[int]string{1: "icmp", 6: "tcp", 17: "udp", 58: "ipv6-icmp"}

// elemMatch tests one set element (or literal) against the packet value.
func elemMatch(el any, v emuVal, op string) tri {
	el = unwrapElem(el)
	switch v.kind {
	case "addr":
		switch x := el.(type) {
		case string:
			ip := net.ParseIP(x)
			if ip == nil {
				return triU
			}
			if ip.Equal(v.ip) {
				return triT
			}
			return triF
		case map[string]any:
			if p, ok := x["prefix"].(map[string]any); ok {
				_, n, err := net.ParseCIDR(fmt.Sprintf("%s/%d", asStr(p["addr"]), asInt(p["len"])))
				if err != nil {
					return triU
				}
				if n.Contains(v.ip) {
					return triT
				}
				return triF
			}
			if r, ok := x["range"].([]any); ok && len(r) == 2 {
				lo, hi := net.ParseIP(asStr(r[0])), net.ParseIP(asStr(r[1]))
				if lo == nil || hi == nil {
					return triU
				}
				ip16 := v.ip.To16()
				if bytes.Compare(ip16, lo.To16()) >= 0 && bytes.Compare(ip16, hi.To16()) <= 0 {
					return triT
				}
				return triF
			}
		}
		return triU
	case "port":
		switch x := el.(type) {
		case float64:
			if int(x) == v.port {
				return triT
			}
			return triF
		case map[string]any:
			if r, ok := x["range"].([]any); ok && len(r) == 2 {
				lo, ok1 := r[0].(float64)
				hi, ok2 := r[1].(float64)
				if !ok1 || !ok2 {
					return triU
				}
				if v.port >= int(lo) && v.port <= int(hi) {
					return triT
				}
				return triF
			}
		}
		return triU
	case "str":
		switch x := el.(type) {
		case string:
			if strings.EqualFold(x, v.s) {
				return triT
			}
			return triF
		case float64:
			if l4Numbers[int(x)] == v.s {
				return triT
			}
			return triF
		}
		return triU
	case "flags":
		// a new TCP connection's first packet: SYN only
		if x, ok := el.(string); ok {
			if x == "syn" {
				return triT
			}
			if op == "in" || op == "==" {
				return triF
			}
		}
		return triU
	case "concat":
		m, ok := el.(map[string]any)
		if !ok {
			return triU
		}
		c, ok := m["concat"].([]any)
		if !ok || len(c) != len(v.parts) {
			return triU
		}
		res := triT
		for i, p := range c {
			switch elemMatch(p, v.parts[i], "==") {
			case triF:
				return triF
			case triU:
				res = triU
			}
		}
		return res
	}
	return triU
}
