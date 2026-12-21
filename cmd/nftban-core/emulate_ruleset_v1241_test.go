// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="emulate_ruleset_v1241_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="In-memory unit test, reserved documentation IPs, no traffic/firewall change. v1.241 emulate 'never a hypothetical ALLOW': the Go engine walks the live ruleset (nft -j, faked here with a recorded rendered input chain + http_bot_guard chain for ip and ip6) for a NEW inbound packet. allow/block only when every rule with a verdict on the path was evaluated, with the deciding rule and set named; a rule that depends on live state (rate meters, ct count), NAT, an unmodelled statement or a module chain inserted at an anchor gives not_simulated naming the rule and module; an unreadable set, an nft failure or a missing nftban table gives unknown with the nft error. Directions out/fwd and protocols other than tcp/udp are not_simulated. Row 1294 (TestEmulateBanScopeV1241, owner decision table): `iifname != @fwd_antispoof_ifaces` ban rules are exact when the set is empty; with a non-empty set the route to the source counts only where the loaded anti-spoof drop (fwd_hostzone) covers every internal interface (block), otherwise not_simulated naming the gap; a source routed via an internal interface is not_simulated with the scope note; an unreadable set or route is unknown."
// meta:inventory.files="cmd/nftban-core/testdata/emulate/*.json"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package main

import (
	"encoding/json"
	"errors"
	"os"
	"strings"
	"testing"
)

type fakeRuleset struct {
	chains map[string]string // "ip nftban input" -> nft -j JSON
	sets   map[string][]any  // "ip nftban whitelist_ipv4" -> elements
	errs   map[string]string // any nft args string -> error text
	extra  []map[string]any  // extra base chains for `list chains`
}

func loadFixture(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile("testdata/emulate/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func newFake(t *testing.T) *fakeRuleset {
	f := &fakeRuleset{chains: map[string]string{}, sets: map[string][]any{}, errs: map[string]string{}}
	for _, fam := range []string{"ip", "ip6"} {
		f.chains[fam+" nftban input"] = loadFixture(t, fam+"_input.json")
		f.chains[fam+" nftban http_bot_guard"] = loadFixture(t, fam+"_http_bot_guard.json")
		f.chains[fam+" nftban forward"] = loadFixture(t, fam+"_forward.json")
		f.sets[fam+" nftban tcp_ports_in"] = []any{22.0, 80.0, 443.0, map[string]any{"range": []any{8000.0, 8100.0}}}
		f.sets[fam+" nftban udp_ports_in"] = []any{53.0}
		f.sets[fam+" nftban ssh_ports"] = []any{22.0}
	}
	old, oldRoute := emulateNftJSON, emulateRouteDev
	emulateNftJSON = f.nft
	emulateRouteDev = func(string) (string, error) { return "", errors.New("route lookup not stubbed") }
	t.Cleanup(func() { emulateNftJSON, emulateRouteDev = old, oldRoute })
	return f
}

func (f *fakeRuleset) nft(args ...string) ([]byte, error) {
	key := strings.Join(args, " ")
	if msg, ok := f.errs[key]; ok {
		return nil, errors.New(msg)
	}
	switch {
	case key == "list chains":
		var objs []map[string]any
		for k := range f.chains {
			p := strings.Fields(k)
			if p[2] == "input" || p[2] == "forward" {
				objs = append(objs, map[string]any{"chain": map[string]any{"family": p[0], "table": p[1], "name": p[2], "hook": p[2], "prio": 0.0, "policy": "drop"}})
			}
		}
		objs = append(objs, f.extra...)
		return json.Marshal(map[string]any{"nftables": objs})
	case strings.HasPrefix(key, "list chain "):
		if c, ok := f.chains[strings.TrimPrefix(key, "list chain ")]; ok {
			return []byte(c), nil
		}
	case strings.HasPrefix(key, "list set "):
		k := strings.TrimPrefix(key, "list set ")
		p := strings.Fields(k)
		set := map[string]any{"family": p[0], "table": p[1], "name": p[2]}
		if el, ok := f.sets[k]; ok && len(el) > 0 {
			set["elem"] = el
		}
		return json.Marshal(map[string]any{"nftables": []any{map[string]any{"set": set}}})
	}
	return nil, errors.New("Error: No such file or directory")
}

// insertAfterAnchor puts rule into the recorded input chain right after an NFTBAN_ANCHOR.
func (f *fakeRuleset) insertAfterAnchor(t *testing.T, fam, anchor string, rule map[string]any) {
	t.Helper()
	var doc struct {
		Nftables []map[string]any `json:"nftables"`
	}
	if err := json.Unmarshal([]byte(f.chains[fam+" nftban input"]), &doc); err != nil {
		t.Fatal(err)
	}
	var out []map[string]any
	found := false
	for _, o := range doc.Nftables {
		out = append(out, o)
		if r, ok := o["rule"].(map[string]any); ok && r["comment"] == "NFTBAN_ANCHOR:"+anchor {
			out = append(out, map[string]any{"rule": rule})
			found = true
		}
	}
	if !found {
		t.Fatalf("anchor %s not in fixture", anchor)
	}
	b, _ := json.Marshal(map[string]any{"nftables": out})
	f.chains[fam+" nftban input"] = string(b)
}

func run(t *testing.T, ip, proto, port, dir string) EmulateDecision {
	t.Helper()
	r, err := emulatePacket(ip, proto, port, dir)
	if err != nil {
		t.Fatalf("emulatePacket(%s %s %s %s): %v", ip, proto, port, dir, err)
	}
	if r.Result.Reason.Detail == "" {
		t.Errorf("%s %s %s %s: decision %s without a detail", ip, proto, port, dir, r.Result.Decision)
	}
	return r.Result
}

func expect(t *testing.T, name string, got EmulateDecision, decision string, detailHas ...string) {
	t.Helper()
	if got.Decision != decision {
		t.Errorf("%s: decision %q, want %q (detail: %s)", name, got.Decision, decision, got.Reason.Detail)
		return
	}
	for _, s := range detailHas {
		if !strings.Contains(got.Reason.Detail+" | module="+got.Reason.Module, s) {
			t.Errorf("%s: detail/module lacks %q: %s | module=%s", name, s, got.Reason.Detail, got.Reason.Module)
		}
	}
}

func elemTimeout(v any) any {
	return map[string]any{"elem": map[string]any{"val": v, "timeout": 3600.0, "expires": 3500.0}}
}

func prefix(a string, l int) any {
	return map[string]any{"prefix": map[string]any{"addr": a, "len": float64(l)}}
}

func TestEmulateRulesetV1241(t *testing.T) {
	for _, tc := range []struct {
		fam, sfx, unlisted, banned, cidrNet string
		cidrLen                             int
		cidrHost, white, timed, peer        string
	}{
		{"ip", "ipv4", "192.0.2.10", "192.0.2.66", "198.51.100.0", 24, "198.51.100.7", "203.0.113.5", "192.0.2.77", "192.0.2.88"},
		{"ip6", "ipv6", "2001:db8::10", "2001:db8::66", "2001:db8:51::", 48, "2001:db8:51::7", "2001:db8:113::5", "2001:db8::77", "2001:db8::88"},
	} {
		t.Run(tc.fam, func(t *testing.T) {
			f := newFake(t)
			f.sets[tc.fam+" nftban whitelist_"+tc.sfx] = []any{tc.white}
			f.sets[tc.fam+" nftban blacklist_manual_"+tc.sfx] = []any{tc.banned, elemTimeout(tc.timed)}
			f.sets[tc.fam+" nftban blacklist_"+tc.sfx] = []any{prefix(tc.cidrNet, tc.cidrLen)}
			f.sets[tc.fam+" nftban port_allow_tcp_"+tc.sfx] = []any{map[string]any{"concat": []any{tc.peer, 9.0}}}
			bg := "http_bot_ban"
			if tc.fam == "ip6" {
				bg = "http_bot_ban6"
			}

			expect(t, "closed tcp port", run(t, tc.unlisted, "tcp", "9", "in"), "block", "SYN rate exceeded", "rules with a verdict")
			expect(t, "closed udp port", run(t, tc.unlisted, "udp", "9", "in"), "block", "chain policy drop")
			expect(t, "open udp port", run(t, tc.unlisted, "udp", "53", "in"), "allow", "@udp_ports_in")
			expect(t, "open tcp port (limits)", run(t, tc.unlisted, "tcp", "22", "in"), "not_simulated", "connlimit_ssh", "syn_meter", "module=concurrency limit")
			expect(t, "https (BotGuard + limits)", run(t, tc.unlisted, "tcp", "443", "in"), "not_simulated", "connlimit_http")
			expect(t, "whitelisted closed port", run(t, tc.white, "tcp", "9", "in"), "allow", "@whitelist_"+tc.sfx, "module=whitelist")
			expect(t, "manual ban", run(t, tc.banned, "tcp", "22", "in"), "block", "blacklist_manual_"+tc.sfx, "module=manual ban")
			expect(t, "timed ban (before expiry)", run(t, tc.timed, "tcp", "22", "in"), "block", "element "+tc.timed)
			expect(t, "CIDR ban", run(t, tc.cidrHost, "udp", "53", "in"), "block", tc.cidrNet, "module=blacklist")
			expect(t, "per-IP port access", run(t, tc.peer, "tcp", "9", "in"), "allow", "port_allow_tcp_"+tc.sfx, "module=per-IP port access")
			expect(t, "per-IP access, other port", run(t, tc.peer, "tcp", "10", "in"), "block", "SYN rate exceeded")
			expect(t, "ip only, whitelisted", run(t, tc.white, "", "", "in"), "allow", "whitelist")
			expect(t, "ip only, banned", run(t, tc.banned, "", "", "in"), "block", "blacklist_manual")
			expect(t, "ip only, unlisted", run(t, tc.unlisted, "", "", "in"), "not_simulated", "not given", "module=protocol/port not given")
			// forward (rows 1298/1305): whitelisted = exempt from the forward bans only; with no
			// forward rows the forward policy drop decides
			expect(t, "forward, whitelisted", run(t, tc.white, "tcp", "22", "fwd"), "block", "nftban forward chain policy drop")
			expect(t, "forward, banned", run(t, tc.banned, "tcp", "22", "fwd"), "block", "blacklist_manual_"+tc.sfx, `"nftban:fwd:ban-manual"`)
			expect(t, "output", run(t, tc.unlisted, "tcp", "22", "out"), "not_simulated", "output chain is not modelled")
			expect(t, "icmp", run(t, tc.unlisted, "icmp", "", "in"), "not_simulated", "protocol icmp")

			f.sets[tc.fam+" nftban "+bg] = []any{tc.unlisted}
			expect(t, "BotGuard ban on 443", run(t, tc.unlisted, "tcp", "443", "in"), "block", bg, "module=BotGuard")
			expect(t, "BotGuard ban, other port", run(t, tc.unlisted, "tcp", "9", "in"), "block", "SYN rate exceeded")
			delete(f.sets, tc.fam+" nftban "+bg)

			// unreadable set -> unknown with the nft error
			f.errs["list set "+tc.fam+" nftban blacklist_"+tc.sfx] = "Error: Could not process rule: Operation not permitted"
			expect(t, "unreadable set", run(t, tc.unlisted, "tcp", "9", "in"), "unknown", "set blacklist_"+tc.sfx+" unreadable", "Operation not permitted")
			expect(t, "unreadable set, whitelisted first", run(t, tc.white, "tcp", "9", "in"), "allow", "whitelist")
			delete(f.errs, "list set "+tc.fam+" nftban blacklist_"+tc.sfx)
		})
	}
}

func TestEmulateModulesAndOtherTablesV1241(t *testing.T) {
	// GeoBan-style module chain jumped at ANCHOR_BAN: a plain set drop is modelled.
	f := newFake(t)
	f.insertAfterAnchor(t, "ip", "ANCHOR_BAN", map[string]any{"family": "ip", "table": "nftban", "chain": "input", "handle": 900.0,
		"expr": []any{map[string]any{"jump": map[string]any{"target": "geoban_input"}}}})
	f.chains["ip nftban geoban_input"] = `{"nftables":[{"rule":{"family":"ip","table":"nftban","chain":"geoban_input","handle":901,"comment":"GeoBan",
	  "expr":[{"match":{"op":"==","left":{"payload":{"protocol":"ip","field":"saddr"}},"right":"@geoban_ipv4"}},{"drop":null}]}},
	  {"rule":{"family":"ip","table":"nftban","chain":"geoban_input","handle":902,"expr":[{"return":null}]}}]}`
	f.sets["ip nftban geoban_ipv4"] = []any{prefix("203.0.113.0", 24)}
	expect(t, "GeoBan blocked country", run(t, "203.0.113.9", "udp", "53", "in"), "block", "geoban_ipv4", "module=GeoBan")
	expect(t, "GeoBan allowed country", run(t, "192.0.2.10", "udp", "53", "in"), "allow", "udp_ports_in")
	f.errs["list chain ip nftban geoban_input"] = "Error: No such file or directory"
	expect(t, "module chain unreadable", run(t, "192.0.2.10", "udp", "53", "in"), "unknown", "chain ip nftban geoban_input unreadable")
	delete(f.errs, "list chain ip nftban geoban_input")

	// DDoS-style module with a rate meter at ANCHOR_SERVICE: allow becomes not_simulated, named.
	f.insertAfterAnchor(t, "ip", "ANCHOR_SERVICE", map[string]any{"family": "ip", "table": "nftban", "chain": "input", "handle": 910.0,
		"comment": "DDoS protection", "expr": []any{map[string]any{"jump": map[string]any{"target": "ddos_protection"}}}})
	f.chains["ip nftban ddos_protection"] = `{"nftables":[{"rule":{"family":"ip","table":"nftban","chain":"ddos_protection","handle":911,
	  "expr":[{"match":{"op":"==","left":{"meta":{"key":"l4proto"}},"right":"udp"}},{"set":{"op":"update","elem":{"payload":{"protocol":"ip","field":"saddr"}},"set":"@ddos_udp_meter","stmt":[{"limit":{"rate":500,"per":"second","inv":true}}]}},{"drop":null}]}}]}`
	expect(t, "DDoS meter before udp accept", run(t, "192.0.2.10", "udp", "53", "in"), "not_simulated", "ddos_udp_meter", "module=DDoS")

	// Docker-style DNAT in another table: the published port is not_simulated; others unchanged.
	g := newFake(t)
	g.extra = append(g.extra, map[string]any{"chain": map[string]any{"family": "ip", "table": "nat", "name": "PREROUTING", "hook": "prerouting", "prio": -100.0, "policy": "accept"}})
	g.chains["ip nat PREROUTING"] = `{"nftables":[{"rule":{"family":"ip","table":"nat","chain":"PREROUTING","handle":1,
	  "expr":[{"match":{"op":"==","left":{"fib":{"result":"type","flags":["daddr"]}},"right":"local"}},{"jump":{"target":"DOCKER"}}]}}]}`
	g.chains["ip nat DOCKER"] = `{"nftables":[{"rule":{"family":"ip","table":"nat","chain":"DOCKER","handle":2,
	  "expr":[{"match":{"op":"!=","left":{"meta":{"key":"iifname"}},"right":"docker0"}},{"match":{"op":"==","left":{"payload":{"protocol":"tcp","field":"dport"}},"right":8080}},{"dnat":{"addr":"172.17.0.2","port":80}}]}}]}`
	expect(t, "Docker published port", run(t, "192.0.2.10", "tcp", "8080", "in"), "not_simulated", "dnat", "table ip nat")
	expect(t, "Docker host, closed port", run(t, "192.0.2.10", "tcp", "9", "in"), "block", "SYN rate exceeded")

	// nft failures and a missing table -> unknown
	h := newFake(t)
	h.errs["list chains"] = "Error: Operation not permitted"
	expect(t, "nft fails", run(t, "192.0.2.10", "tcp", "9", "in"), "unknown", "Operation not permitted")
	k := newFake(t)
	delete(k.chains, "ip6 nftban input")
	expect(t, "table not loaded", run(t, "2001:db8::10", "tcp", "9", "in"), "unknown", "not loaded")
	expect(t, "other family still decided", run(t, "192.0.2.10", "tcp", "9", "in"), "block", "SYN rate exceeded")
}

func traceHas(t *testing.T, name string, got EmulateDecision, want ...string) {
	t.Helper()
	all := strings.Join(got.Trace, "\n")
	for _, w := range want {
		if !strings.Contains(all, w) {
			t.Errorf("%s: trace lacks %q:\n%s", name, w, all)
		}
	}
}

func traceLacks(t *testing.T, name string, got EmulateDecision, bad ...string) {
	t.Helper()
	all := strings.Join(got.Trace, "\n") + "\n" + got.Reason.Detail
	for _, b := range bad {
		if strings.Contains(all, b) {
			t.Errorf("%s: trace/detail names %q (a rule without a verdict must not decide):\n%s", name, b, all)
		}
	}
}

// v1.241 (owner 2026-12-21): a rule with limit/log but NO verdict (the input chain's
// "SYN exceeded log (rate-limited)" and the final drop log, handle 113, in the recorded
// fixtures) never makes a packet not_simulated; only verdict rules with live state do (SYN
// per-source meter accept, connlimit ct count drop, the IPv6 /64 prefix meter drop, module
// chains). The per-group trace lines name the live rules with the values of the loaded ruleset.
// IPv4 and IPv6 have the same semantics.
func TestEmulateLimitWithoutVerdictV1241(t *testing.T) {
	for _, tc := range []struct{ fam, v, sfx, src, white, banned string }{
		{"ip", "v4", "ipv4", "192.0.2.10", "203.0.113.5", "192.0.2.66"},
		{"ip6", "v6", "ipv6", "2001:db8::10", "2001:db8:113::5", "2001:db8::66"},
	} {
		t.Run(tc.fam, func(t *testing.T) {
			newFake(t)
			noVerdict := []string{"SYN exceeded log", "handle 113", "NFTBAN_PORTSCAN"}
			in := tc.fam + " nftban input handle "

			closed := run(t, tc.src, "tcp", "9", "in")
			expect(t, "closed tcp port", closed, "block", "SYN rate exceeded")
			traceLacks(t, "closed tcp port", closed, noVerdict...)
			traceHas(t, "closed tcp port", closed, "port policy: drop by "+in, `"SYN rate exceeded"`, "ban evaluation: pass", "rate limit: none on the path")

			ssh := run(t, tc.src, "tcp", "22", "in")
			expect(t, "open tcp port", ssh, "not_simulated", "connlimit_ssh_"+tc.v, "syn_meter_"+tc.v)
			traceLacks(t, "open tcp port", ssh, noVerdict...)
			traceHas(t, "open tcp port", ssh,
				"port policy: accept by "+in,
				`"SYN rate OK — service ports only" [@tcp_ports_in @syn_meter_`+tc.v+`]`,
				"ban evaluation: pass",
				`"SSH: max 15 concurrent PER SOURCE" [@ssh_ports @connlimit_ssh_`+tc.v+`]: per-source meter @connlimit_ssh_`+tc.v+`: ct count over 15 (live traffic state) -> drop`,
				`per-source meter @syn_meter_`+tc.v+`: limit rate 25/second burst 50 (live traffic state) -> accept; when exceeded the packet continues to `+in,
				`"SYN rate exceeded" (drop)`)
			if tc.fam == "ip6" {
				traceHas(t, "open tcp port, /64 meter", ssh, `"/64 prefix SYN rate exceeded" [@tcp_ports_in @syn_prefix_meter_v6]: per-source meter @syn_prefix_meter_v6: limit rate over 100/second burst 200 (live traffic state) -> drop`)
			}

			udp := run(t, tc.src, "udp", "53", "in")
			expect(t, "open udp port", udp, "allow", "@udp_ports_in")
			traceLacks(t, "open udp port", udp, noVerdict...)
			traceHas(t, "open udp port", udp, "port policy: accept by "+in, "@udp_ports_in", "ban evaluation: pass", "rate limit: none on the path")

			wl := newFake(t)
			wl.sets[tc.fam+" nftban whitelist_"+tc.sfx] = []any{tc.white}
			traceHas(t, "whitelisted", run(t, tc.white, "tcp", "22", "in"), "ban evaluation: whitelisted by", "@whitelist_"+tc.sfx)
			wl.sets[tc.fam+" nftban blacklist_manual_"+tc.sfx] = []any{tc.banned}
			traceHas(t, "banned", run(t, tc.banned, "tcp", "22", "in"), "ban evaluation: match (manual ban)", "@blacklist_manual_"+tc.sfx)

			// Isolated: one limited rule before the udp accept. Without a verdict -> still allow;
			// the same limit with drop -> not_simulated naming it (non-vacuity).
			g := newFake(t)
			g.insertAfterAnchor(t, tc.fam, "ANCHOR_SERVICE", map[string]any{"family": tc.fam, "table": "nftban", "chain": "input", "handle": 920.0,
				"comment": "test limited log", "expr": []any{
					map[string]any{"limit": map[string]any{"rate": 1.0, "per": "second", "burst": 2.0}},
					map[string]any{"log": map[string]any{"prefix": "TEST "}}}})
			lim := run(t, tc.src, "udp", "53", "in")
			expect(t, "limit+log without verdict", lim, "allow", "@udp_ports_in")
			traceLacks(t, "limit+log without verdict", lim, "handle 920")
			h := newFake(t)
			h.insertAfterAnchor(t, tc.fam, "ANCHOR_SERVICE", map[string]any{"family": tc.fam, "table": "nftban", "chain": "input", "handle": 921.0,
				"comment": "test limited drop", "expr": []any{
					map[string]any{"limit": map[string]any{"rate": 1.0, "per": "second", "burst": 2.0, "inv": true}},
					map[string]any{"drop": nil}}})
			ld := run(t, tc.src, "udp", "53", "in")
			expect(t, "limit with drop", ld, "not_simulated", "handle 921", "limit rate over 1/second burst 2")
			traceHas(t, "limit with drop", ld, "rate limit: "+in+`921 "test limited drop": limit rate over 1/second burst 2 (live traffic state) -> drop`)
		})
	}
}

// guardBans renders the v1.241 row 1294 ban rules into the recorded input chain, as the
// template does: `iifname != @fwd_antispoof_ifaces` before each ban rule, then (hostzone)
// `iifname @fwd_hostrow_ifaces jump fwd_hostzone` right after them and the fwd_hostzone chain
// with its anti-spoof drop `iifname @fwd_antispoof_ifaces fib saddr . iif oif missing drop`.
func (f *fakeRuleset) guardBans(t *testing.T, fam string, hostzone bool) {
	t.Helper()
	var doc struct {
		Nftables []map[string]any `json:"nftables"`
	}
	if err := json.Unmarshal([]byte(f.chains[fam+" nftban input"]), &doc); err != nil {
		t.Fatal(err)
	}
	iif := func(op, set string) any {
		return map[string]any{"match": map[string]any{"op": op, "left": map[string]any{"meta": map[string]any{"key": "iifname"}}, "right": "@" + set}}
	}
	var out []map[string]any
	n := 0
	for _, o := range doc.Nftables {
		out = append(out, o)
		r, ok := o["rule"].(map[string]any)
		if !ok {
			continue
		}
		ex, _ := r["expr"].([]any)
		if len(ex) == 0 {
			continue
		}
		m, _ := ex[0].(map[string]any)["match"].(map[string]any)
		if rv := asStr(m["right"]); strings.HasPrefix(rv, "@blacklist_") {
			r["expr"] = append([]any{iif("!=", "fwd_antispoof_ifaces")}, ex...)
			n++
			if n == 2 && hostzone {
				out = append(out, map[string]any{"rule": map[string]any{"family": fam, "table": "nftban", "chain": "input", "handle": 930.0,
					"comment": "nftban:fwd:hostzone-jump", "expr": []any{iif("==", "fwd_hostrow_ifaces"),
						map[string]any{"counter": nil}, map[string]any{"jump": map[string]any{"target": "fwd_hostzone"}}}}})
			}
		}
	}
	if n != 2 {
		t.Fatalf("%s: %d ban rules guarded, want 2", fam, n)
	}
	b, _ := json.Marshal(map[string]any{"nftables": out})
	f.chains[fam+" nftban input"] = string(b)
	if hostzone {
		hz, _ := json.Marshal(map[string]any{"nftables": []any{
			map[string]any{"chain": map[string]any{"family": fam, "table": "nftban", "name": "fwd_hostzone"}},
			map[string]any{"rule": map[string]any{"family": fam, "table": "nftban", "chain": "fwd_hostzone", "handle": 931.0,
				"comment": "nftban:fwd:hostzone-antispoof", "expr": []any{iif("==", "fwd_antispoof_ifaces"),
					map[string]any{"match": map[string]any{"op": "==", "left": map[string]any{"fib": map[string]any{"result": "oif", "flags": []any{"saddr", "iif"}}}, "right": false}},
					map[string]any{"counter": nil}, map[string]any{"drop": nil}}}},
		}})
		f.chains[fam+" nftban fwd_hostzone"] = string(hz)
	}
}

// TestEmulateBanScopeV1241 (row 1294, owner decision table; ex WN3/WN3a/WN5/WN6 of
// forward_route_store_v1241): the ban rules skip traffic arriving on an fwd_antispoof_ifaces
// interface. The route to the source counts only where the loaded anti-spoof rule enforces it.
func TestEmulateBanScopeV1241(t *testing.T) {
	for _, tc := range []struct {
		fam, sfx, wan, wanNet, ctr, other string
	}{
		{"ip", "ipv4", "198.51.100.7", "198.51.100.0/24", "192.0.2.67", "203.0.113.9"},
		{"ip6", "ipv6", "2001:db8:ff::7", "2001:db8:ff::/48", "2001:db8:64::67", "2001:db8:aa::9"},
	} {
		t.Run(tc.fam, func(t *testing.T) {
			setup := func(antispoof, hostrow []any, hostzone bool) (*fakeRuleset, *int) {
				f := newFake(t)
				f.guardBans(t, tc.fam, hostzone)
				addr, l, _ := strings.Cut(tc.wanNet, "/")
				ln := 24
				if l == "48" {
					ln = 48
				}
				f.sets[tc.fam+" nftban blacklist_"+tc.sfx] = []any{prefix(addr, ln)}
				f.sets[tc.fam+" nftban blacklist_manual_"+tc.sfx] = []any{tc.ctr}
				f.sets[tc.fam+" nftban fwd_antispoof_ifaces"] = antispoof
				f.sets[tc.fam+" nftban fwd_hostrow_ifaces"] = hostrow
				calls := 0
				emulateRouteDev = func(a string) (string, error) {
					calls++
					if a == tc.ctr {
						return "br-app0", nil
					}
					return "wan9", nil
				}
				return f, &calls
			}
			internal := []any{"br-app0", "docker0"}
			bl := "@blacklist_" + tc.sfx

			// 1. set empty: exact, no route lookup, no note -> BLOCKED
			_, calls := setup(nil, nil, true)
			r := run(t, tc.wan, "udp", "53", "in")
			expect(t, "1 empty set", r, "block", bl)
			if *calls != 0 || r.ScopeNote != "" {
				t.Errorf("1 empty set: %d route lookups, scope_note %q; want 0 and none", *calls, r.ScopeNote)
			}

			// 2. (WN3) WAN-routed source, every internal interface in fwd_hostrow_ifaces and the
			// anti-spoof drop loaded -> BLOCKED, the reason says anti-spoof covers them
			setup(internal, internal, true)
			r = run(t, tc.wan, "udp", "53", "in")
			want := "The route to " + tc.wan + " leaves by wan9 (not internal); bans (manual, CIDR, feed, GeoBan) apply to WAN ingress only; they do not apply to traffic entering from internal interfaces (br-app0, docker0). A packet from " + tc.wan +
				" arriving on an internal interface is dropped by the anti-spoof rule " + tc.fam + ` nftban fwd_hostzone handle 931 "nftban:fwd:hostzone-antispoof" (fib saddr . iif oif missing)`
			expect(t, "2 WAN ban, anti-spoof enforced", r, "block", bl, want)
			if !strings.HasPrefix(r.ScopeNote, want) {
				t.Errorf("2 scope_note %q, want prefix %q", r.ScopeNote, want)
			}

			// 3. WAN-routed source, docker0 not in fwd_hostrow_ifaces -> NOT SIMULATED naming it
			setup(internal, []any{"br-app0"}, true)
			expect(t, "3 anti-spoof gap", run(t, tc.wan, "udp", "53", "in"), "not_simulated",
				"internal interface(s) docker0 skips this rule", "not in @fwd_hostrow_ifaces")
			// ... and with no fwd_hostzone jump loaded (the next rule with a verdict accepts)
			setup(internal, internal, false)
			expect(t, "3 no hostzone jump", run(t, tc.wan, "udp", "53", "in"), "not_simulated",
				"a rule that can accept the packet comes first: "+tc.fam+" nftban input handle")

			// 4. (WN3a, was allow-with-note in the bash path) source routed via an internal
			// interface -> NOT SIMULATED with the scope note; never allow
			setup(internal, internal, true)
			r = run(t, tc.ctr, "udp", "53", "in")
			want = tc.ctr + " is reached via internal interface br-app0: bans (manual, CIDR, feed, GeoBan) apply to WAN ingress only; they do not apply to traffic entering from internal interfaces (br-app0, docker0)."
			expect(t, "4 internal-routed ban", r, "not_simulated", "arrival interface: "+tc.ctr+" is reached via internal interface br-app0", want)
			if !strings.HasPrefix(r.ScopeNote, want) {
				t.Errorf("4 scope_note %q, want prefix %q", r.ScopeNote, want)
			}

			// not banned, host zones configured: whether fwd_hostzone runs depends on the arrival
			// interface (`iifname @fwd_hostrow_ifaces`) -> NOT SIMULATED naming its drop, never allow
			setup(internal, internal, true)
			expect(t, "not banned, host zones", run(t, tc.other, "udp", "53", "in"), "not_simulated",
				"nftban:fwd:hostzone-antispoof", "arrival interface match (@fwd_antispoof_ifaces: br-app0, docker0)")

			// not banned, no host zone: the route is never needed (a failing lookup changes nothing)
			_, calls = setup(internal, nil, true)
			emulateRouteDev = func(string) (string, error) {
				*calls++
				return "", errors.New("RTNETLINK answers: Network is unreachable")
			}
			r = run(t, tc.other, "udp", "53", "in")
			expect(t, "not banned, route failing", r, "allow", "@udp_ports_in")
			if *calls != 0 || r.ScopeNote != "" {
				t.Errorf("not banned: %d route lookups, scope_note %q; want 0 and none", *calls, r.ScopeNote)
			}

			// 5. (WN6) banned, route unreadable -> UNKNOWN with the reason
			expect(t, "5 route unreadable", run(t, tc.ctr, "udp", "53", "in"), "unknown",
				"the route to "+tc.ctr+" could not be read", "RTNETLINK answers: Network is unreachable")

			// 5. (WN5) banned, interface set unreadable -> UNKNOWN with the nft error
			f, _ := setup(internal, internal, true)
			f.errs["list set "+tc.fam+" nftban fwd_antispoof_ifaces"] = "Error: Could not process rule: Operation not permitted"
			expect(t, "5 set unreadable", run(t, tc.wan, "udp", "53", "in"), "unknown",
				"set fwd_antispoof_ifaces unreadable", "Operation not permitted")
		})
	}
}
