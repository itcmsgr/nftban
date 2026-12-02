// =============================================================================
// NFTBan v1.239 - nil-table guard for the set helpers that take a table
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nil_table_guard_v1239_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-11-30"
// meta:description="BUG-NFTBACKEND-FAMILY-INIT-FAILURE-PANICS-ON-NIL-TABLE-INSTEAD-OF-DEGRADED. A family whose table init failed leaves a nil table; GetOrCreatePortSet / GetPortSet / GetOrCreateConcatSet must return an error for it instead of panicking in conn.GetSets(nil). Zero-value NFTManager, no kernel access, no firewall change."
// meta:input="None"
// meta:output="t.Fatal on panic or nil error"
// meta:depends="testing"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""

package setsync

import "testing"

func TestNilTableGuard_V1239(t *testing.T) {
	m := &NFTManager{}
	calls := map[string]func() error{
		"GetOrCreatePortSet": func() error { _, err := m.GetOrCreatePortSet(nil, "tcp_ports_in"); return err },
		"GetPortSet":         func() error { _, err := m.GetPortSet(nil, "tcp_ports_in"); return err },
		"GetOrCreateConcatSet": func() error {
			_, err := m.GetOrCreateConcatSet(nil, "port_allow_tcp_ipv6", false)
			return err
		},
	}
	for name, call := range calls {
		t.Run(name, func(t *testing.T) {
			defer func() {
				if r := recover(); r != nil {
					t.Fatalf("%s(nil table) panicked: %v", name, r)
				}
			}()
			if err := call(); err == nil {
				t.Fatalf("%s(nil table) returned nil error", name)
			}
		})
	}
}
