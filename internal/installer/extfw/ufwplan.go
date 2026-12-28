// =============================================================================
// NFTBan v1.240 - UFW takeover plan: access-change preview + plan id
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-extfw-ufwplan"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-07"
// meta:description="FEAT-TAKEOVER-EXPLICIT-CHOICE-AND-ACCESS-PREVIEW (owner 2026-12-07): compares UFW's own rules (/etc/ufw/user.rules, user6.rules, /etc/default/ufw) with NFTBan's effective inbound service ports and lists, per port and family, where access changes. Rules it cannot map exactly are listed as Requires review. The plan id is a hash of every input, so it changes when the rules change."
// meta:inventory.files="internal/installer/extfw/ufwplan.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/ufw/user.rules,/etc/ufw/user6.rules,/etc/default/ufw"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package extfw

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"sort"
	"strconv"
	"strings"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

// NftbanInbound is NFTBan's effective inbound policy for the preview: the TCP and UDP ports its
// input chain accepts (family-identical, ports.ComputeEffective); every other port is dropped.
type NftbanInbound struct {
	TCP []int
	UDP []int
}

// UFWPlan is the access-change preview of a UFW takeover.
type UFWPlan struct {
	ID      string   // plan id: changes when any input changes
	Changes []string // one line per port/protocol whose access changes
	Review  []string // UFW rules the preview cannot map exactly
	Same    []string // ports whose access stays the same (for completeness)
}

type ufwRule struct {
	action string // allow, deny, reject, limit
	proto  string // tcp, udp
	port   int
	raw    string
}

const (
	ufwUserRules  = "/etc/ufw/user.rules"
	ufwUser6Rules = "/etc/ufw/user6.rules"
	ufwDefaults   = "/etc/default/ufw"
)

// parseUFWTuples reads the "### tuple ###" lines ufw writes for every user rule. A rule is mapped
// only when it is exact: action allow/deny/reject/limit (with or without _log), protocol tcp, udp
// or any, ONE destination port, any destination, any source port, any source, direction "in" (no
// interface). Everything else (interfaces, sources, port ranges or lists, application profiles,
// outgoing/routed rules) is returned as review text — never guessed.
func parseUFWTuples(content, family string) (rules []ufwRule, review []string) {
	anyAddr := map[string]bool{"0.0.0.0/0": true, "::/0": true, "any": true}
	for _, line := range strings.Split(content, "\n") {
		rest, ok := strings.CutPrefix(strings.TrimSpace(line), "### tuple ###")
		if !ok {
			continue
		}
		f := strings.Fields(rest)
		raw := strings.Join(f, " ")
		if len(f) != 7 {
			review = append(review, fmt.Sprintf("%s: %s (application profile or extra fields)", family, raw))
			continue
		}
		action, proto, dport, dst, sport, src, dir := f[0], f[1], f[2], f[3], f[4], f[5], f[6]
		action = strings.TrimSuffix(action, "_log-all")
		action = strings.TrimSuffix(action, "_log")
		port, err := strconv.Atoi(dport)
		switch {
		case action != "allow" && action != "deny" && action != "reject" && action != "limit":
			review = append(review, fmt.Sprintf("%s: %s (action %s)", family, raw, f[0]))
		case dir != "in":
			review = append(review, fmt.Sprintf("%s: %s (direction/interface %s)", family, raw, dir))
		case err != nil || port < 1 || port > 65535:
			review = append(review, fmt.Sprintf("%s: %s (port %s is not a single port)", family, raw, dport))
		case !anyAddr[dst] || !anyAddr[src] || sport != "any":
			review = append(review, fmt.Sprintf("%s: %s (source/destination restriction)", family, raw))
		case proto == "tcp" || proto == "udp":
			rules = append(rules, ufwRule{action: action, proto: proto, port: port, raw: raw})
		case proto == "any":
			rules = append(rules, ufwRule{action: action, proto: "tcp", port: port, raw: raw},
				ufwRule{action: action, proto: "udp", port: port, raw: raw})
		default:
			review = append(review, fmt.Sprintf("%s: %s (protocol %s)", family, raw, proto))
		}
	}
	return rules, review
}

// ufwLimit is an incoming allow/limit rule that UFW applies only to certain addresses or to one
// interface. ports is ufw's own port text (a port, a range a:b, a list, or "any").
type ufwLimit struct {
	proto string // tcp, udp, any
	ports string
}

// parseUFWLimits returns the source-, destination- or interface-limited allow rules. They stay
// listed under Requires review; the plan also says when NFTBan opens such a port for every address.
func parseUFWLimits(content string) (out []ufwLimit) {
	anyAddr := map[string]bool{"0.0.0.0/0": true, "::/0": true, "any": true}
	for _, line := range strings.Split(content, "\n") {
		rest, ok := strings.CutPrefix(strings.TrimSpace(line), "### tuple ###")
		if !ok {
			continue
		}
		f := strings.Fields(rest)
		if n := len(f); n > 0 && strings.HasPrefix(f[n-1], "comment=") {
			f = f[:n-1]
		}
		if len(f) != 7 && len(f) != 9 { // 9: with the two application profile fields
			continue
		}
		dir := f[len(f)-1]
		if !strings.HasPrefix(f[0], "allow") && !strings.HasPrefix(f[0], "limit") {
			continue
		}
		if (dir == "in" && (!anyAddr[f[3]] || !anyAddr[f[5]])) || strings.HasPrefix(dir, "in_") {
			out = append(out, ufwLimit{proto: f[1], ports: f[2]})
		}
	}
	return out
}

func (l ufwLimit) covers(proto string, port int) bool {
	if l.proto != "any" && l.proto != proto {
		return false
	}
	if l.ports == "any" {
		return true
	}
	for _, p := range strings.Split(l.ports, ",") {
		lo, hi, isRange := strings.Cut(p, ":")
		if !isRange {
			hi = lo
		}
		a, errA := strconv.Atoi(lo)
		b, errB := strconv.Atoi(hi)
		if errA == nil && errB == nil && a <= port && port <= b {
			return true
		}
	}
	return false
}

const ufwLimited = "accepts it only for the addresses or the interface of its rule"

// ufwPortVerdict is ufwVerdict, corrected for a port that UFW opens only in part.
func ufwPortVerdict(rules []ufwRule, limits []ufwLimit, proto string, port int, defPolicy string) string {
	v := ufwVerdict(rules, proto, port, defPolicy)
	if ufwAccepts(v) {
		return v
	}
	for _, l := range limits {
		if l.covers(proto, port) {
			return ufwLimited
		}
	}
	return v
}

// UFWFilters reports whether UFW filters now: its own chains ufw-before-input or ufw-user-input
// hold a rule. The unit state does not say it (`ufw enable` loads the rules without starting
// ufw.service), and empty chains with jumps into them can be left over from a finished takeover.
// ok=false: iptables-save could not be read. Read-only.
func UFWFilters(exec executor.Executor) (filters, ok bool) {
	r := exec.Run("iptables-save")
	if r.ExitCode != 0 {
		return false, false
	}
	for _, line := range strings.Split(r.Stdout, "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "-A ufw-before-input ") || strings.HasPrefix(line, "-A ufw-user-input ") {
			return true, true
		}
	}
	return false, true
}

// UFWSwitchedOn: /etc/ufw/ufw.conf says ENABLED=yes.
func UFWSwitchedOn(exec executor.Executor) bool {
	b, err := exec.ReadFile(ufwConfPath)
	return err == nil && strings.EqualFold(shellValue(string(b), "ENABLED"), "yes")
}

// UFWUnitMasked: ufw.service is masked, so UFW does not start with the server.
func UFWUnitMasked(exec executor.Executor) bool { return unitMasked(exec, "ufw.service") }

func shellValue(content, key string) string {
	v := ""
	for _, line := range strings.Split(content, "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "#") {
			continue
		}
		if s, ok := strings.CutPrefix(line, key+"="); ok {
			v = strings.Trim(strings.TrimSpace(s), `"'`)
		}
	}
	return v
}

// ufwVerdict: what UFW does today with a new inbound connection to proto/port (first matching
// user rule, else the default input policy). "" = unknown.
func ufwVerdict(rules []ufwRule, proto string, port int, defPolicy string) string {
	for _, r := range rules {
		if r.proto == proto && r.port == port {
			switch r.action {
			case "allow":
				return "accepts"
			case "limit":
				return "accepts with a rate limit"
			case "deny":
				return "drops"
			case "reject":
				return "rejects"
			}
		}
	}
	switch strings.ToUpper(defPolicy) {
	case "DROP":
		return "drops (default policy)"
	case "REJECT":
		return "rejects (default policy)"
	case "ACCEPT":
		return "accepts (default policy)"
	}
	return ""
}

func ufwAccepts(v string) bool { return strings.HasPrefix(v, "accepts") }

// BuildUFWPlan reads UFW's rule files and compares them with NFTBan's inbound policy.
func BuildUFWPlan(exec executor.Executor, nft NftbanInbound) UFWPlan {
	var p UFWPlan
	h := sha256.New()
	read := func(path string) string {
		b, err := exec.ReadFile(path)
		fmt.Fprintf(h, "%s\x00%d\x00", path, len(b))
		h.Write(b)
		if err != nil {
			p.Review = append(p.Review, fmt.Sprintf("%s could not be read: %v", path, err))
			return ""
		}
		return string(b)
	}
	defaults := read(ufwDefaults)
	v4, v6 := read(ufwUserRules), read(ufwUser6Rules)
	fmt.Fprintf(h, "nft tcp=%v udp=%v", nft.TCP, nft.UDP)
	p.ID = hex.EncodeToString(h.Sum(nil))[:12]

	defPolicy := shellValue(defaults, "DEFAULT_INPUT_POLICY")
	if defPolicy == "" {
		p.Review = append(p.Review, "UFW default input policy unknown (DEFAULT_INPUT_POLICY not set in "+ufwDefaults+")")
	}
	r4, rv4 := parseUFWTuples(v4, "IPv4")
	r6, rv6 := parseUFWTuples(v6, "IPv6")
	p.Review = append(p.Review, rv4...)
	p.Review = append(p.Review, rv6...)
	l4, l6 := parseUFWLimits(v4), parseUFWLimits(v6)
	ipv6On := strings.EqualFold(shellValue(defaults, "IPV6"), "yes")
	if !ipv6On {
		p.Review = append(p.Review, "UFW IPv6 handling is off (IPV6 is not yes in "+ufwDefaults+"): the IPv6 preview is not computed")
	}

	nftSet := map[string]map[int]bool{"tcp": {}, "udp": {}}
	for _, x := range nft.TCP {
		nftSet["tcp"][x] = true
	}
	for _, x := range nft.UDP {
		nftSet["udp"][x] = true
	}
	// the ports to compare: every port a mapped UFW rule names, every port NFTBan accepts
	type key struct {
		proto string
		port  int
	}
	seen := map[key]bool{}
	var keys []key
	add := func(proto string, port int) {
		k := key{proto, port}
		if !seen[k] {
			seen[k] = true
			keys = append(keys, k)
		}
	}
	for _, r := range append(append([]ufwRule{}, r4...), r6...) {
		add(r.proto, r.port)
	}
	for proto, set := range nftSet {
		for port := range set {
			add(proto, port)
		}
	}
	sort.Slice(keys, func(i, j int) bool {
		if keys[i].proto != keys[j].proto {
			return keys[i].proto < keys[j].proto
		}
		return keys[i].port < keys[j].port
	})
	for _, k := range keys {
		nftAccepts := nftSet[k.proto][k.port]
		nftWord := "drop"
		if nftAccepts {
			nftWord = "accept"
		}
		label := fmt.Sprintf("%s/%d", strings.ToUpper(k.proto), k.port)
		type fam struct {
			name    string
			verdict string
		}
		fams := []fam{{"IPv4", ufwPortVerdict(r4, l4, k.proto, k.port, defPolicy)}}
		if ipv6On {
			fams = append(fams, fam{"IPv6", ufwPortVerdict(r6, l6, k.proto, k.port, defPolicy)})
		}
		// group the families that change in the same way
		byVerdict := map[string][]string{}
		var order []string
		for _, f := range fams {
			if f.verdict == "" {
				p.Review = append(p.Review, fmt.Sprintf("%s %s: UFW verdict unknown", label, f.name))
				continue
			}
			if ufwAccepts(f.verdict) == nftAccepts && f.verdict != "accepts with a rate limit" && f.verdict != ufwLimited {
				p.Same = append(p.Same, fmt.Sprintf("%s %s: UFW %s today; NFTBan will %s", label, f.name, f.verdict, nftWord))
				continue
			}
			if _, ok := byVerdict[f.verdict]; !ok {
				order = append(order, f.verdict)
			}
			byVerdict[f.verdict] = append(byVerdict[f.verdict], f.name)
		}
		for _, v := range order {
			if v == ufwLimited && nftAccepts {
				p.Changes = append(p.Changes, fmt.Sprintf("%s — access change on %s. UFW %s today; with the NFTBan policy the port OPENS FOR EVERY ADDRESS. The original rule is in the backup.",
					label, strings.Join(byVerdict[v], " and "), v))
				continue
			}
			p.Changes = append(p.Changes, fmt.Sprintf("%s — access change on %s. UFW %s today; with the NFTBan policy the port will %s. The original rule is in the backup.",
				label, strings.Join(byVerdict[v], " and "), v, nftWord))
		}
	}
	if strings.EqualFold(defPolicy, "ACCEPT") {
		p.Changes = append(p.Changes, "All other ports — access change: UFW accepts them today (default policy ACCEPT); with the NFTBan policy they will drop.")
	}
	return p
}

// Lines renders the plan for the operator.
func (p UFWPlan) Lines() []string {
	var out []string
	if len(p.Changes) == 0 {
		out = append(out, "No access change found for the mapped UFW rules.")
	}
	out = append(out, p.Changes...)
	for _, r := range p.Review {
		out = append(out, "Requires review: "+r)
	}
	return out
}
