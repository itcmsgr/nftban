// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="nftband_ipc_guards_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 row 1006 stage (b): daemon-side anti-lockout guards. The SSH floor refuses removing a live SSH port from tcp_ports_in/ssh_ports (single port, range, delete_port_element) and refuses flushing those sets; other ports and sets are unaffected. The whitelist guard refuses a /0 (CIDR or full interval, IPv4 and IPv6) and accepts normal entries. Handler arms prove the refusal happens before the backend is touched. Reserved documentation IPs and in-memory calls only: no traffic, no firewall change."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package main

import (
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/feeds"
)

func withSSHFloor(t *testing.T, ports ...int) {
	t.Helper()
	saved := sshFloorPorts
	t.Cleanup(func() { sshFloorPorts = saved })
	sshFloorPorts = func() (map[int]string, bool) {
		m := map[int]string{}
		for _, p := range ports {
			m[p] = "test"
		}
		return m, true
	}
}

// v1.242: listeners that cannot be read at all are not "no SSH port".
func TestGuardDeleteElement_UnreadableListenersRefuse(t *testing.T) {
	saved := sshFloorPorts
	t.Cleanup(func() { sshFloorPorts = saved })
	sshFloorPorts = func() (map[int]string, bool) { return map[int]string{}, false }
	if msg := guardDeleteElement("ssh_ports", "2222"); !strings.Contains(msg, "could not be read") {
		t.Errorf("delete with unreadable listeners: %q, want a refusal that says so", msg)
	}
	if msg := guardDeletePortElements([]string{"tcp_ports_in"}, []int{2222}); msg == "" {
		t.Error("delete_port_element with unreadable listeners is not refused")
	}
	if msg := guardDeleteElement("udp_ports_in", "2222"); msg != "" {
		t.Errorf("a set without SSH is refused: %q", msg)
	}
}

func TestGuardDeleteElement_SSHFloor(t *testing.T) {
	withSSHFloor(t, 22, 2222)
	for _, c := range []struct {
		set, elem string
		refused   bool
	}{
		{"tcp_ports_in", "22", true},
		{"ssh_ports", "2222", true},
		{"tcp_ports_in", "20-30", true},
		{"tcp_ports_in", "8080", false},
		{"tcp_ports_out", "22", false},
		{"udp_ports_in", "22", false},
		{"whitelist_ipv4", "192.0.2.1", false},
		{"tcp_ports_in", "not-a-port", false},
	} {
		if got := guardDeleteElement(c.set, c.elem) != ""; got != c.refused {
			t.Errorf("delete %s %s: refused=%v want %v", c.set, c.elem, got, c.refused)
		}
	}
}

func TestGuardFlushSet_SSHFloor(t *testing.T) {
	for set, want := range map[string]bool{"tcp_ports_in": true, "ssh_ports": true, "tcp_ports_out": false,
		"blacklist_ipv4": false, "whitelist_ipv4": false, "port_allow_tcp_ipv4": false} {
		if got := guardFlushSet(set) != ""; got != want {
			t.Errorf("flush %s: refused=%v want %v", set, got, want)
		}
	}
}

// The manual ban sets: flush_set reaches the backend, raw add and delete stay refused.
func TestManualBanSets_FlushOnly(t *testing.T) {
	for _, set := range []string{"blacklist_manual_ipv4", "blacklist_manual_ipv6"} {
		if !validFlushSet(set) || guardFlushSet(set) != "" {
			t.Errorf("flush of %s refused", set)
		}
		d := &Daemon{}
		p := map[string]any{"table": "ip nftban", "set": set, "element": "192.0.2.1"}
		if r := d.handleAddElementRequest(p); r.Success || !strings.Contains(r.Error, "invalid set") {
			t.Errorf("add_element %s: %+v", set, r)
		}
		if r := d.handleDeleteElementRequest(p); r.Success || !strings.Contains(r.Error, "invalid set") {
			t.Errorf("delete_element %s: %+v", set, r)
		}
	}
	if validFlushSet("no_such_set") {
		t.Error("an unknown set is accepted")
	}
}

func TestGuardDeletePortElements_SSHFloor(t *testing.T) {
	withSSHFloor(t, 22)
	if guardDeletePortElements([]string{"tcp_ports_in"}, []int{8080, 22}) == "" {
		t.Error("tcp in removal of 22 not refused")
	}
	if guardDeletePortElements([]string{"tcp_ports_in", "tcp_ports_out"}, []int{22}) == "" {
		t.Error("tcp inout removal of 22 not refused")
	}
	if msg := guardDeletePortElements([]string{"tcp_ports_out"}, []int{22}); msg != "" {
		t.Errorf("tcp out removal refused: %s", msg)
	}
	if msg := guardDeletePortElements([]string{"tcp_ports_in"}, []int{8080}); msg != "" {
		t.Errorf("non-SSH removal refused: %s", msg)
	}
}

func TestGuardAddElement_WhitelistCatchAll(t *testing.T) {
	for _, c := range []struct {
		set, elem string
		refused   bool
	}{
		{"whitelist_ipv4", "0.0.0.0/0", true},
		{"whitelist_ipv6", "::/0", true},
		{"whitelist_ipv4", " 0.0.0.0/0 ", true},
		{"whitelist_ipv4", "0.0.0.0-255.255.255.255", true},
		{"whitelist_ipv6", "::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", true},
		{"whitelist_ipv4", "192.0.2.0/24", false},
		{"whitelist_ipv4", "192.0.2.10", false},
		{"whitelist_ipv6", "2001:db8::/32", false},
		{"whitelist_ipv4", "0.0.0.0-192.0.2.255", false},
		{"blacklist_ipv4", "0.0.0.0/0", false}, // not a whitelist set: the backend's own rules apply
	} {
		if got := guardAddElement(c.set, c.elem) != ""; got != c.refused {
			t.Errorf("add %s %q: refused=%v want %v", c.set, c.elem, got, c.refused)
		}
	}
}

// Feed limit on a caller-supplied blacklist list (load_cidrs with cidrs): refused before the
// backend, like the daemon's own feed load. Limit pinned to 3 for the test.
func TestLoadCIDRs_ExplicitListHonoursFeedLimit(t *testing.T) {
	saved := feeds.ProfileCap
	t.Cleanup(func() { feeds.ProfileCap = saved })
	feeds.ProfileCap = func() (int, string) { return 3, "test" }
	d := &Daemon{}
	cidrs := []any{"192.0.2.1/32", "192.0.2.2/32", "198.51.100.0/24", "203.0.113.0/24"}
	r := d.handleLoadCIDRsRequest(map[string]any{"set_type": "blacklist", "cidrs": cidrs})
	if r.Success || !strings.Contains(r.Error, "4") {
		t.Fatalf("over-limit explicit blacklist list not refused: %+v", r)
	}
}

// The handler refuses before the backend is used: a zero Daemon (nil backend) would panic otherwise.
func TestHandlers_RefuseBeforeBackend(t *testing.T) {
	withSSHFloor(t, 22)
	d := &Daemon{}
	if r := d.handleDeleteElementRequest(map[string]any{"table": "ip nftban", "set": "tcp_ports_in", "element": "22"}); r.Success || !strings.Contains(r.Error, "SSH port") {
		t.Errorf("delete_element 22: %+v", r)
	}
	if r := d.handleFlushSetRequest(map[string]any{"table": "ip6 nftban", "set": "ssh_ports"}); r.Success || !strings.Contains(r.Error, "SSH") {
		t.Errorf("flush_set ssh_ports: %+v", r)
	}
	if r := d.handleAddElementRequest(map[string]any{"table": "ip nftban", "set": "whitelist_ipv4", "element": "0.0.0.0/0"}); r.Success || !strings.Contains(r.Error, "/0") {
		t.Errorf("add_element 0.0.0.0/0: %+v", r)
	}
}
