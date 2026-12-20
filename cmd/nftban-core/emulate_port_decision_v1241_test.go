// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="emulate_port_decision_v1241_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="In-memory unit test, reserved documentation IPs, no traffic/firewall change. v1.241 BUG-EMULATE-GO-ENGINE-ALLOWS-CLOSED-PORT-DEFAULT-POLICY: for a source in no list, a NEW inbound tcp/udp connection to a port outside tcp_ports_in/udp_ports_in is BLOCK (not_in_allowed_ports), as the rendered input chain decides (policy drop); a service port is allow; per-IP port access (port_allow_<proto>_<fam>, address or CIDR, port or range) is allow; a campaign prefix on tcp 80/443 is block; the manual ban set is checked before the unified blacklist; whitelist still wins. Cases the engine cannot model (direction out/fwd, other protocols, unreadable sets, unparseable elements such as service names) are not_simulated, never allow. IP-only queries keep the membership answer. The nft set reader is faked."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package main

import (
	"errors"
	"fmt"
	"strings"
	"testing"
)

func fakeSets(t *testing.T, sets map[string]string) {
	t.Helper()
	old := emulateListSet
	emulateListSet = func(family, table, set string) (string, error) {
		body, ok := sets[family+" "+set]
		if !ok {
			return "", errors.New("Error: No such file or directory")
		}
		if body == "" {
			return fmt.Sprintf("table %s %s {\n\tset %s {\n\t\ttype x\n\t}\n}\n", family, table, set), nil
		}
		return fmt.Sprintf("table %s %s {\n\tset %s {\n\t\ttype x\n\t\telements = { %s }\n\t}\n}\n", family, table, set, body), nil
	}
	t.Cleanup(func() { emulateListSet = old })
}

func baseSets() map[string]string {
	m := map[string]string{}
	for _, f := range []struct{ fam, sfx string }{{"ip", "ipv4"}, {"ip6", "ipv6"}} {
		m[f.fam+" whitelist_"+f.sfx] = ""
		m[f.fam+" blacklist_manual_"+f.sfx] = ""
		m[f.fam+" blacklist_"+f.sfx] = ""
		m[f.fam+" campaign_prefix_"+f.sfx] = ""
		m[f.fam+" port_allow_tcp_"+f.sfx] = ""
		m[f.fam+" port_allow_udp_"+f.sfx] = ""
		m[f.fam+" tcp_ports_in"] = "22, 80, 443, 8000-8100"
		m[f.fam+" udp_ports_in"] = "53"
	}
	return m
}

func emu(t *testing.T, ip, proto, port, dir string) EmulateDecision {
	t.Helper()
	r, err := emulatePacket(ip, proto, port, dir)
	if err != nil {
		t.Fatalf("emulatePacket(%s %s %s %s): %v", ip, proto, port, dir, err)
	}
	return r.Result
}

func TestEmulatePortDecision_v1241(t *testing.T) {
	const v4, v6 = "203.0.113.7", "2001:db8:ff::7"
	cases := []struct {
		name, ip, proto, port, dir string
		edit                       func(m map[string]string)
		want, source               string
	}{
		{"closed tcp v4", v4, "tcp", "9", "in", nil, "block", "not_in_allowed_ports"},
		{"closed tcp v6", v6, "tcp", "9", "in", nil, "block", "not_in_allowed_ports"},
		{"closed udp v4", v4, "udp", "9", "in", nil, "block", "not_in_allowed_ports"},
		{"open tcp v4", v4, "tcp", "22", "in", nil, "allow", "in_allowed_ports"},
		{"open tcp v6", v6, "tcp", "443", "in", nil, "allow", "in_allowed_ports"},
		{"open tcp range", v4, "tcp", "8050", "in", nil, "allow", "in_allowed_ports"},
		{"open udp v6", v6, "udp", "53", "in", nil, "allow", "in_allowed_ports"},
		{"ip only", v4, "", "", "in", nil, "allow", "no_match"},
		{"whitelisted closed", v4, "tcp", "9", "in", func(m map[string]string) { m["ip whitelist_ipv4"] = "203.0.113.0/24" }, "allow", "manual"},
		{"manual ban open port", v6, "tcp", "22", "in", func(m map[string]string) { m["ip6 blacklist_manual_ipv6"] = v6 + " timeout 1h expires 59m" }, "block", "manual_blacklist"},
		{"feed ban open port", v4, "tcp", "22", "in", func(m map[string]string) { m["ip blacklist_ipv4"] = "203.0.113.0/24" }, "block", "unified_blacklist"},
		{"campaign prefix 443", v4, "tcp", "443", "in", func(m map[string]string) { m["ip campaign_prefix_ipv4"] = "203.0.113.0/24" }, "block", "campaign_prefix"},
		{"campaign prefix other port", v4, "tcp", "22", "in", func(m map[string]string) { m["ip campaign_prefix_ipv4"] = "203.0.113.0/24" }, "allow", "in_allowed_ports"},
		{"per-ip access exact", v4, "tcp", "9", "in", func(m map[string]string) { m["ip port_allow_tcp_ipv4"] = "203.0.113.7 . 9 timeout 1h" }, "allow", "per_ip_port_access"},
		{"per-ip access cidr range v6", v6, "tcp", "9", "in", func(m map[string]string) { m["ip6 port_allow_tcp_ipv6"] = "2001:db8:ff::/64 . 1-10" }, "allow", "per_ip_port_access"},
		{"per-ip access other ip", v4, "tcp", "9", "in", func(m map[string]string) { m["ip port_allow_tcp_ipv4"] = "198.51.100.1 . 9" }, "block", "not_in_allowed_ports"},
		{"direction out", v4, "tcp", "9", "out", nil, "not_simulated", "unsupported"},
		{"direction fwd", v4, "tcp", "9", "fwd", nil, "not_simulated", "unsupported"},
		{"icmp with port", v4, "icmp", "8", "in", nil, "not_simulated", "unsupported"},
		{"service set unreadable", v4, "tcp", "9", "in", func(m map[string]string) { delete(m, "ip tcp_ports_in") }, "not_simulated", "unsupported"},
		{"service names", v4, "tcp", "9", "in", func(m map[string]string) { m["ip tcp_ports_in"] = "ssh, http" }, "not_simulated", "unsupported"},
		{"per-ip set unreadable", v4, "tcp", "9", "in", func(m map[string]string) { delete(m, "ip port_allow_tcp_ipv4") }, "not_simulated", "unsupported"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			m := baseSets()
			if c.edit != nil {
				c.edit(m)
			}
			fakeSets(t, m)
			got := emu(t, c.ip, c.proto, c.port, c.dir)
			if got.Decision != c.want || got.Reason.Source != c.source {
				t.Fatalf("decision=%s source=%s, want %s/%s (%s)", got.Decision, got.Reason.Source, c.want, c.source, got.Explanation)
			}
			if c.want == "not_simulated" && !strings.HasPrefix(got.Explanation, "NOT SIMULATED: ") {
				t.Fatalf("not_simulated without a reason: %q", got.Explanation)
			}
		})
	}
}
