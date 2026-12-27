// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ssh-in-set-exact-v1242-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-27"
// meta:description="ssh_in_set passes only when every SSH port is really in tcp_ports_in, for IPv4 and IPv6. In-memory mock: no firewall change."
// meta:inventory.files="internal/installer/validate/ssh_in_set_exact_v1242_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package validate

import (
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

func TestSSHInSetExact(t *testing.T) {
	for name, c := range map[string]struct {
		in4, in6 string // "-" = the set cannot be read
		noIP6    bool
		ports    []int
		pass     bool
		detail   string
	}{
		"2222 present, 22 missing": {"80, 2222", "80, 2222", false, []int{22}, false, "SSH port 22 not in ip nftban"},
		"range 20-30 holds 22":     {"20-30", "20-30", false, []int{22}, true, ""},
		"second port missing":      {"22", "22", false, []int{22, 2222}, false, "SSH port 2222 not in ip nftban"},
		"missing only in IPv6":     {"22", "80", false, []int{22}, false, "SSH port 22 not in ip6 nftban"},
		"no IPv6 table":            {"22", "-", true, []int{22}, true, ""},
		"set cannot be read":       {"-", "22", false, []int{22}, false, "cannot list ip nftban"},
		"all present":              {"22, 2222", "22, 2222", false, []int{22, 2222}, true, ""},
		"no port":                  {"80", "80", false, []int{0}, true, "no SSH port configured"},
	} {
		t.Run(name, func(t *testing.T) {
			m := executor.NewMockExecutor()
			m.NftTables["ip:nftban"], m.NftTables["ip6:nftban"] = true, !c.noIP6
			for fam, v := range map[string]string{"ip": c.in4, "ip6": c.in6} {
				if v != "-" {
					m.NftSets[fam+":nftban:tcp_ports_in"] = v
				}
			}
			r := assertSSHInSet(m, c.ports, newTestLogger())
			if r.Passed != c.pass || !strings.Contains(r.Detail, c.detail) {
				t.Errorf("passed=%v detail=%q, want %v %q", r.Passed, r.Detail, c.pass, c.detail)
			}
		})
	}
}
