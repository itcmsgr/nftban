// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="revalidate-ssh-moved-v1242-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-27"
// meta:description="revalidate looks for the port that SSH uses now, not for the port of the last installation, and only reports. In-memory mock: no firewall change."
// meta:inventory.files="cmd/nftban-installer/revalidate_ssh_moved_v1242_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/state"
)

func TestRevalidate_SSHPortsOfNow(t *testing.T) {
	for name, c := range map[string]struct {
		config, set string
		want        state.InstallState
	}{
		"SSH moved from 22 to 2222, 2222 is open":    {"Port 2222\n", "80, 2222", state.StateCommitted},
		"SSH moved to 2222, only 22 is open":         {"Port 2222\n", "22, 80", state.StateDegraded},
		"SSH on 22, only 2222 is open":               {"Port 22\n", "80, 2222", state.StateDegraded},
		"two ports, the second is missing":           {"Port 22\nPort 2222\n", "22", state.StateDegraded},
		"no port found: the port of the record (22)": {"", "80, 2222", state.StateDegraded},
	} {
		t.Run(name, func(t *testing.T) {
			inj, m, cleanup := newAllAssertionsPassFixture(t)
			defer cleanup()
			inj.healthProfile = mediumProfilePtr()
			setHealthActiveMatch(m, mediumProfile())
			delete(m.Files, "/etc/ssh/sshd_config")
			if c.config != "" {
				m.Files["/etc/ssh/sshd_config"] = []byte(c.config)
			}
			m.NftSets["ip:nftban:tcp_ports_in"], m.NftSets["ip6:nftban:tcp_ports_in"] = c.set, c.set
			got, _ := driveRevalidate(t, inj, m)
			if got.State != c.want {
				t.Errorf("state=%s (%s), want %s", got.State, got.FailureReason, c.want)
			}
			if m.NftSets["ip:nftban:tcp_ports_in"] != c.set {
				t.Errorf("revalidate changed the set: %q", m.NftSets["ip:nftban:tcp_ports_in"])
			}
		})
	}
}
