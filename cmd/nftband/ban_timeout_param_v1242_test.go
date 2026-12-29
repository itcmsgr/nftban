// =============================================================================
// NFTBan v1.242 - a timed ban never becomes permanent
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftband/ban_timeout_param_v1242_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="v1.242: a ban or an element whose time is no whole number of seconds (text, null, negative, a fraction) is refused and never handed on as 0 = permanent; an absent time and 0 stay permanent."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/nftbackend"
)

func TestBanWithUnknownTimeIsRefused(t *testing.T) {
	var got []nftbackend.BanRequest
	orig := backendBan
	backendBan = func(_ *Daemon, req nftbackend.BanRequest) (*nftbackend.BanResult, error) {
		got = append(got, req)
		return &nftbackend.BanResult{Success: true, Exempt: true, IP: req.IP}, nil // exempt: nothing is recorded
	}
	t.Cleanup(func() { backendBan = orig })
	d := newTestDaemon()
	t.Cleanup(func() { d.bus.Close() })
	d.configDir = t.TempDir()
	params := func(extra string) map[string]any {
		var p map[string]any
		if err := json.Unmarshal([]byte(`{"ip":"11.50.0.1","table":"ip nftban","set":"whitelist_ipv4","element":"11.50.0.1"`+extra+"}"), &p); err != nil {
			t.Fatal(err)
		}
		return p
	}
	for _, bad := range []string{`"3600"`, `"1h"`, `""`, "null", "-5", "0.5", "1e30", "true"} {
		got = nil
		resp := d.handleBanRequest(params(`,"timeout":` + bad))
		if resp.Success || !strings.Contains(resp.Error, "invalid timeout") || len(got) != 0 {
			t.Fatalf("ban, timeout %s: %+v, backend got %+v; want refused as invalid timeout", bad, resp, got)
		}
		resp = d.handleAddElementRequest(params(`,"timeout":` + bad))
		if resp.Success || !strings.Contains(resp.Error, "invalid timeout") {
			t.Fatalf("add_element, timeout %s: %+v; want refused as invalid timeout", bad, resp)
		}
	}
	for extra, want := range map[string]int{"": 0, `,"timeout":0`: 0, `,"timeout":3600`: 3600} {
		got = nil
		d.handleBanRequest(params(extra))
		if len(got) != 1 || got[0].Timeout != want {
			t.Errorf("%q: backend got %+v, want timeout %d", extra, got, want)
		}
	}
}
