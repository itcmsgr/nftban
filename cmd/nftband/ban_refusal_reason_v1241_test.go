// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ban_refusal_reason_v1241_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="In-memory unit test, reserved documentation IPs, no traffic/firewall change. v1.241 DEF-02: an IPC ban refused by Backend.Ban (Exempt) is reported with the refusal class Backend.Ban names, not as never-ban exempt for every class. An internal-interface refusal carries the internal-network reason and the port/route hint; a never-ban refusal still says never-ban exempt. backendBan is stubbed (no netlink)."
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

	"github.com/itcmsgr/nftban/internal/nftbackend"
)

func TestBanRefusalReasonCarriesClass_V1241(t *testing.T) {
	cases := []struct {
		name, ip, msg string
		want          []string
		notWant       string
	}{
		{
			name:    "internal interface",
			ip:      "192.0.2.10",
			msg:     "not banned: admin ban of 192.0.2.10 on internal interface br-app0 (192.0.2.0/24); internal network: use port/route policy (nftban firewall forward allow route … --action drop)",
			want:    []string{"refused: ", "on internal interface br-app0", "internal network: use port/route policy", "--action drop"},
			notWant: "never-ban",
		},
		{
			name: "never-ban exempt",
			ip:   "198.51.100.7",
			msg:  "not banned: never-ban exempt (whitelist)",
			want: []string{"refused: never-ban exempt (whitelist)"},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			orig := backendBan
			backendBan = func(_ *Daemon, req nftbackend.BanRequest) (*nftbackend.BanResult, error) {
				return &nftbackend.BanResult{Success: true, IP: req.IP, Exempt: true, Message: tc.msg}, nil
			}
			t.Cleanup(func() { backendBan = orig })
			d := newTestDaemon()
			t.Cleanup(d.bus.Close)
			resp := d.handleBanRequest(map[string]any{"ip": tc.ip, "source": "manual"})
			if resp.Success {
				t.Fatalf("refused ban reported as success: %+v", resp)
			}
			for _, w := range tc.want {
				if !strings.Contains(resp.Error, w) {
					t.Errorf("error %q lacks %q", resp.Error, w)
				}
			}
			if tc.notWant != "" && strings.Contains(resp.Error, tc.notWant) {
				t.Errorf("error %q must not say %q", resp.Error, tc.notWant)
			}
		})
	}
}
