// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ssh-port-exact-v1242-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-27"
// meta:description="AssertSSHInLiveSet asks the kernel for exactly each SSH port, for IPv4 and IPv6, and adds only what is missing. In-memory mock: no firewall change."
// meta:inventory.files="internal/installer/switchop/ssh_port_exact_v1242_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package switchop

import (
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/nftlock"
)

func TestAssertSSHInLiveSetExactPorts(t *testing.T) {
	const v4, v6 = "ip:nftban:tcp_ports_in", "ip6:nftban:tcp_ports_in"
	for name, c := range map[string]struct {
		in4, in6     string
		ports        []int
		want4, want6 string
	}{
		"2222 present, 22 missing":       {"80, 2222", "80, 2222", []int{22}, "80, 2222, 22", "80, 2222, 22"},
		"8022 present, 22 missing":       {"8022", "8022", []int{22}, "8022, 22", "8022, 22"},
		"port inside a range":            {"20-30, 80", "20-30, 80", []int{22}, "20-30, 80", "20-30, 80"},
		"second port missing":            {"22, 80", "22, 80", []int{22, 2222}, "22, 80, 2222", "22, 80, 2222"},
		"missing only in IPv6":           {"22, 80", "80", []int{22}, "22, 80", "80, 22"},
		"all present":                    {"22, 2222", "22, 2222", []int{22, 2222}, "22, 2222", "22, 2222"},
		"no port known, nothing changes": {"80", "80", []int{0}, "80", "80"},
	} {
		t.Run(name, func(t *testing.T) {
			withBoundary(t, func() (func(), error) { return func() {}, nil })
			m := executor.NewMockExecutor()
			m.NftTables["ip:nftban"], m.NftTables["ip6:nftban"] = true, true
			m.NftSets[v4], m.NftSets[v6] = c.in4, c.in6
			AssertSSHInLiveSet(m, c.ports, newTestLogger())
			if m.NftSets[v4] != c.want4 || m.NftSets[v6] != c.want6 {
				t.Errorf("ip %q (want %q), ip6 %q (want %q)", m.NftSets[v4], c.want4, m.NftSets[v6], c.want6)
			}
		})
	}
}

func TestAssertSSHInLiveSetUnreadableOrBusy(t *testing.T) {
	m := executor.NewMockExecutor()
	m.NftTables["ip:nftban"] = true // the set cannot be read
	withBoundary(t, func() (func(), error) { t.Error("boundary taken although nothing is known"); return func() {}, nil })
	AssertSSHInLiveSet(m, []int{22}, newTestLogger())
	if len(m.NftSets) != 0 {
		t.Errorf("written although the set could not be read: %v", m.NftSets)
	}
	m.NftSets["ip:nftban:tcp_ports_in"] = "2222"
	withBoundary(t, func() (func(), error) { return nil, nftlock.ErrBusy })
	AssertSSHInLiveSet(m, []int{22}, newTestLogger())
	if got := m.NftSets["ip:nftban:tcp_ports_in"]; got != "2222" {
		t.Errorf("written although the boundary was busy: %q", got)
	}
}
