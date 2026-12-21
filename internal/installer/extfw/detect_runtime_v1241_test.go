// =============================================================================
// NFTBan v1.241 C2 — container-runtime coexistence in the one external-firewall classifier
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="extfw-detect-runtime-v1241-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-16"
// meta:description="v1.241 C2 (33_ §0.5, owner GO 2026-12-16): Detect attributes iptables-nft tables whose content is a container runtime's own layout (Docker, Podman/netavark iptables and nftables drivers, containerd/CNI) as compatible coexistence, so iptables is not an authority and no conflict is reported; a foreign chain, an INPUT rule, an admin DOCKER-USER rule, a set, mixed runtimes or the iptables service keep iptables active; an unreadable table is UNKNOWN and keeps the rules counted. Fixtures: the ip filter / ip nat tables of a Debian 13 VM with Docker 26.1.5 (addresses rewritten to documentation ranges). Mock executor; no host access."
// =============================================================================
package extfw

import (
	"reflect"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

const dockerFilter = `# Warning: table ip filter is managed by iptables-nft, do not touch!
table ip filter {
	chain DOCKER {
		ip daddr 192.0.2.66 iifname != "br-app0" oifname "br-app0" tcp dport 80 counter packets 0 bytes 0 accept
	}
	chain DOCKER-ISOLATION-STAGE-1 {
		iifname "br-app0" oifname != "br-app0" counter packets 0 bytes 0 jump DOCKER-ISOLATION-STAGE-2
		counter packets 0 bytes 0 return
	}
	chain FORWARD {
		type filter hook forward priority filter; policy drop;
		counter packets 0 bytes 0 jump DOCKER-USER
		counter packets 0 bytes 0 jump DOCKER-ISOLATION-STAGE-1
		oifname "br-app0" ct state related,established counter packets 0 bytes 0 accept
		oifname "br-app0" counter packets 0 bytes 0 jump DOCKER
		iifname "br-app0" oifname != "br-app0" counter packets 0 bytes 0 accept
		iifname "br-app0" oifname "br-app0" counter packets 0 bytes 0 accept
	}
	chain DOCKER-USER {
		counter packets 0 bytes 0 return
	}
	chain DOCKER-ISOLATION-STAGE-2 {
		oifname "br-app0" counter packets 0 bytes 0 drop
		counter packets 0 bytes 0 return
	}
}
`

const dockerNat = `table ip nat {
	chain POSTROUTING {
		type nat hook postrouting priority srcnat; policy accept;
		ip saddr 192.0.2.64/26 oifname != "br-app0" counter packets 0 bytes 0 masquerade
		ip saddr 203.0.113.0/24 oifname != "docker0" counter packets 0 bytes 0 masquerade
	}
	chain PREROUTING {
		type nat hook prerouting priority dstnat; policy accept;
		fib daddr type local counter packets 0 bytes 0 jump DOCKER
	}
	chain DOCKER {
		tcp dport 8181 counter packets 0 bytes 0 dnat to 192.0.2.66:80
	}
}
`

const dockerIptablesSave = "*nat\n:DOCKER - [0:0]\n-A PREROUTING -m addrtype --dst-type LOCAL -j DOCKER\n-A POSTROUTING -s 192.0.2.64/26 ! -o br-app0 -j MASQUERADE\n-A DOCKER -p tcp -m tcp --dport 8181 -j DNAT --to-destination 192.0.2.66:80\nCOMMIT\n*filter\n-A FORWARD -j DOCKER-USER\n-A DOCKER-USER -j RETURN\nCOMMIT\n"

// runtimeMock: a host whose iptables-save shows rules and whose nft tables are given.
func runtimeMock(tables map[string]string) *executor.MockExecutor {
	m := cleanMock()
	m.RunResults["iptables-save:"] = executor.Result{ExitCode: 0, Stdout: dockerIptablesSave}
	var list []string
	for t, body := range tables {
		list = append(list, "table "+t)
		f := strings.Fields(t)
		if body == "UNREADABLE" {
			m.RunResults["nft:list:table:"+f[0]+":"+f[1]] = executor.Result{ExitCode: 1, Stderr: "Error: Could not process rule"}
			continue
		}
		m.RunResults["nft:list:table:"+f[0]+":"+f[1]] = executor.Result{ExitCode: 0, Stdout: body}
	}
	m.RunResults["nft:list:tables"] = executor.Result{ExitCode: 0, Stdout: strings.Join(list, "\n") + "\n"}
	return m
}

func hasSource(res *DetectionResult, s Source) bool {
	for _, o := range res.Observations {
		if o.Source == s {
			return true
		}
	}
	return false
}

func TestDetectRuntime_DockerIsCoexistenceNotAuthority(t *testing.T) {
	res := Detect(runtimeMock(map[string]string{"ip filter": dockerFilter, "ip nat": dockerNat, "ip nftban": "x"}), newTestLogger())
	if len(res.Active) != 0 || res.Authoritative != NameNone {
		t.Fatalf("Docker host: Active=%v Authoritative=%q; want none (compatible coexistence)", res.Active, res.Authoritative)
	}
	if !reflect.DeepEqual(res.Coexistence, []string{"docker"}) || res.Unknown {
		t.Errorf("Coexistence=%v Unknown=%v; want [docker] false", res.Coexistence, res.Unknown)
	}
	if !hasSource(res, SourceContainerRuntime) || hasSource(res, SourceIptablesRules) {
		t.Errorf("observations must record container_runtime and no iptables_rules: %+v", res.Observations)
	}
}

func TestDetectRuntime_RealConflictsKeepIptablesActive(t *testing.T) {
	cases := map[string]map[string]string{
		"admin chain in the Docker table": {"ip filter": strings.Replace(dockerFilter, "chain DOCKER-USER {", "chain MYPOLICY {\n\t\ttcp dport 22 accept\n\t}\n\tchain DOCKER-USER {", 1), "ip nat": dockerNat},
		"INPUT rule":                      {"ip filter": strings.Replace(dockerFilter, "chain FORWARD {", "chain INPUT {\n\t\ttype filter hook input priority filter; policy accept;\n\t\ttcp dport 22 counter packets 0 bytes 0 accept\n\t}\n\tchain FORWARD {", 1), "ip nat": dockerNat},
		"admin DOCKER-USER rule":          {"ip filter": strings.Replace(dockerFilter, "chain DOCKER-USER {\n\t\tcounter", "chain DOCKER-USER {\n\t\tip saddr 198.51.100.7 counter packets 0 bytes 0 drop\n\t\tcounter", 1), "ip nat": dockerNat},
		"a set in the table":              {"ip filter": strings.Replace(dockerFilter, "chain DOCKER {", "set blocked {\n\t\ttype ipv4_addr\n\t}\n\tchain DOCKER {", 1), "ip nat": dockerNat},
		"mixed runtimes in one table":     {"ip filter": strings.Replace(dockerFilter, "chain DOCKER-USER {", "chain CNI-FORWARD {\n\t\tcounter packets 0 bytes 0 accept\n\t}\n\tchain DOCKER-USER {", 1), "ip nat": dockerNat},
		"plain iptables table":            {"ip filter": "table ip filter {\n\tchain INPUT {\n\t\ttype filter hook input priority filter; policy drop;\n\t\ttcp dport 22 accept\n\t}\n}\n", "ip nat": dockerNat},
	}
	for name, tables := range cases {
		res := Detect(runtimeMock(tables), newTestLogger())
		if res.Authoritative != NameIptables {
			t.Errorf("%s: Authoritative=%q Active=%v; want iptables (a real conflict keeps ABORT)", name, res.Authoritative, res.Active)
		}
		if !hasSource(res, SourceIptablesRules) {
			t.Errorf("%s: the iptables_rules observation must be kept", name)
		}
	}
}

func TestDetectRuntime_UnreadableTableIsUnknownNotCoexistence(t *testing.T) {
	res := Detect(runtimeMock(map[string]string{"ip filter": dockerFilter, "ip nat": "UNREADABLE"}), newTestLogger())
	if res.Authoritative != NameIptables || !res.Unknown || !hasSource(res, SourceUnreadableTable) {
		t.Fatalf("unreadable nat: Authoritative=%q Unknown=%v; want iptables + Unknown (never coexistence)", res.Authoritative, res.Unknown)
	}
}

func TestDetectRuntime_IptablesServiceStillAuthority(t *testing.T) {
	m := runtimeMock(map[string]string{"ip filter": dockerFilter, "ip nat": dockerNat})
	m.Services["iptables.service"] = true
	if res := Detect(m, newTestLogger()); res.Authoritative != NameIptables {
		t.Fatalf("iptables.service active beside Docker: Authoritative=%q; want iptables", res.Authoritative)
	}
}

func TestDetectRuntime_PodmanAndContainerd(t *testing.T) {
	netavarkIpt := "table ip filter {\n\tchain INPUT {\n\t\ttype filter hook input priority filter; policy accept;\n\t\tcounter packets 0 bytes 0 jump NETAVARK_INPUT\n\t}\n\tchain NETAVARK_INPUT {\n\t\tip daddr 192.0.2.1 udp dport 53 accept\n\t}\n\tchain NETAVARK_FORWARD {\n\t\tct state related,established accept\n\t}\n\tchain FORWARD {\n\t\ttype filter hook forward priority filter; policy accept;\n\t\tjump NETAVARK_FORWARD\n\t}\n}\n"
	cni := "table ip nat {\n\tchain PREROUTING {\n\t\ttype nat hook prerouting priority dstnat; policy accept;\n\t\tfib daddr type local jump CNI-HOSTPORT-DNAT\n\t}\n\tchain CNI-HOSTPORT-DNAT {\n\t\ttcp dport 8080 jump CNI-DN-0123456789abcdef\n\t}\n\tchain CNI-DN-0123456789abcdef {\n\t\ttcp dport 8080 dnat to 192.0.2.10:80\n\t}\n}\n"
	for name, c := range map[string]struct {
		tables map[string]string
		want   []string
	}{
		"podman (netavark iptables driver)": {map[string]string{"ip filter": netavarkIpt}, []string{"podman"}},
		"containerd (CNI)":                  {map[string]string{"ip nat": cni}, []string{"containerd"}},
		"docker + podman, separate tables":  {map[string]string{"ip filter": dockerFilter, "ip nat": dockerNat, "ip6 filter": strings.Replace(netavarkIpt, "table ip filter", "table ip6 filter", 1)}, []string{"docker", "podman"}},
	} {
		res := Detect(runtimeMock(c.tables), newTestLogger())
		if len(res.Active) != 0 || !reflect.DeepEqual(res.Coexistence, c.want) {
			t.Errorf("%s: Active=%v Coexistence=%v; want none and %v", name, res.Active, res.Coexistence, c.want)
		}
	}
	// netavark nftables driver: its own inet table, no iptables rules at all.
	m := cleanMock()
	m.RunResults["nft:list:tables"] = executor.Result{ExitCode: 0, Stdout: "table inet netavark\n"}
	m.RunResults["nft:list:table:inet:netavark"] = executor.Result{ExitCode: 0, Stdout: "table inet netavark {\n}\n"}
	res := Detect(m, newTestLogger())
	if len(res.Active) != 0 || !reflect.DeepEqual(res.Coexistence, []string{"podman"}) {
		t.Errorf("inet netavark: Active=%v Coexistence=%v; want none and [podman]", res.Active, res.Coexistence)
	}
}

func TestDetectRuntime_StockGhostTableUnchanged(t *testing.T) {
	// PR-P2-2A guard still holds: an empty stock table and no iptables rules is no authority
	// and no coexistence.
	m := cleanMock()
	m.RunResults["nft:list:tables"] = executor.Result{ExitCode: 0, Stdout: "table inet filter\n"}
	res := Detect(m, newTestLogger())
	if len(res.Active) != 0 || len(res.Coexistence) != 0 || res.Unknown {
		t.Errorf("stock inet filter: Active=%v Coexistence=%v Unknown=%v; want none", res.Active, res.Coexistence, res.Unknown)
	}
}
