// =============================================================================
// NFTBan v1.241 - LOGIN_ACTION_MODE is read by nftband's LoginMon
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_action_mode_v1241_test"
// meta:type="test"
// meta:version="1.241.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="v1.241 (owner GO 2026-12-20). LOGIN_ACTION_MODE (alert | ban | both, conf.d/login/main.conf) was read only by the legacy shell monitor; nftband never read it, so alert (monitor-only) still banned. Per mode, through the daemon's own parsing (parseShellConfig over loginmonConfigFiles, central nftban.conf.local last) and the real triggerBan: alert -> one login_alert event naming the would-be ban, NO EventBan (nothing banned, persisted, escalated or counted); ban, both and unset (default both) -> EventBan exactly as before, no login_alert event; an invalid value (unknown, wrong case, also via the central file) -> alert-only, the login_alert message says invalid (owner 2026-12-20: invalid = information, never an implicit ban). Status extra carries action_mode. Written against identifiers that exist before the change (string keys and values), so the base tree compiles and fails the alert arm. In-memory unit test, reserved documentation IPs, no traffic/firewall change."
// meta:inventory.files="internal/loginmon/module.go,internal/loginmon/types.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package loginmon

import (
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

// loadActionModeFixture parses main.conf (LOGIN_ACTION_MODE=<mainVal>, "" = absent) and the
// central nftban.conf.local (<centralVal>, "" = absent) exactly as loadConfig's loop does.
func loadActionModeFixture(t *testing.T, m *Module, mainVal, centralVal string) {
	t.Helper()
	root := t.TempDir()
	loginDir := filepath.Join(root, "conf.d", "login")
	if err := os.MkdirAll(loginDir, 0o755); err != nil {
		t.Fatal(err)
	}
	paths := loginmonConfigFiles(loginDir, root)
	if mainVal != "" {
		if err := os.WriteFile(paths[0], []byte("LOGIN_ENABLED=\"true\"\nLOGIN_ACTION_MODE=\""+mainVal+"\"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if centralVal != "" {
		if err := os.WriteFile(paths[4], []byte("LOGIN_ACTION_MODE=\""+centralVal+"\"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for _, p := range paths {
		if data, err := os.ReadFile(p); err == nil {
			m.parseShellConfig(string(data))
		}
	}
}

func TestLoginActionMode_PerMode(t *testing.T) {
	cases := []struct {
		name          string
		main, central string
		wantBan       bool
		wantExtra     string
	}{
		{"alert in main.conf", "alert", "", false, "alert"},
		{"alert via central nftban.conf.local over main both", "both", "alert", false, "alert"},
		{"ban", "ban", "", true, "ban"},
		{"both", "both", "", true, "both"},
		{"unset (default both)", "", "", true, "both"},
		// Owner 2026-12-20: an invalid value is information, not an implicit ban authorization.
		{"unknown value is alert-only", "turbo", "", false, "turbo"},
		{"wrong case is invalid, alert-only", "BAN", "", false, "BAN"},
		{"invalid central value over main both is alert-only", "both", "banned", false, "banned"},
		{"ban via central over main alert", "alert", "ban", true, "ban"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			m := newTestModule()
			m.config.Enabled = true
			defer m.bus.Close()
			loadActionModeFixture(t, m, tc.main, tc.central)

			bans := make(chan eventbus.Event, 4)
			alerts := make(chan eventbus.Event, 4)
			m.bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) { bans <- e })
			m.bus.Subscribe(eventbus.EventType("login_alert"), func(e eventbus.Event) { alerts <- e })

			m.triggerBan(&detector.BanAction{
				IP:       netip.MustParseAddr("192.0.2.10"),
				Duration: time.Hour,
				Reason:   "ssh_invalid_user",
				Score:    50,
				Service:  "sshd",
				IsNew:    true,
			})

			want, other := alerts, bans
			if tc.wantBan {
				want, other = bans, alerts
			}
			var got eventbus.Event
			select {
			case got = <-want:
			case <-time.After(5 * time.Second):
				t.Fatalf("wantBan=%v: the expected event was not published", tc.wantBan)
			}
			select {
			case e := <-other:
				t.Fatalf("wantBan=%v: unexpected %s event too: %q", tc.wantBan, e.Type, e.Message)
			case <-time.After(300 * time.Millisecond):
			}
			if got.IP != "192.0.2.10" {
				t.Fatalf("event IP = %q", got.IP)
			}
			if !tc.wantBan && !strings.Contains(got.Message, "not banned") {
				t.Fatalf("login_alert message does not say not banned: %q", got.Message)
			}
			if !tc.wantBan && tc.wantExtra != "alert" && !strings.Contains(got.Message, "is invalid, alert-only") {
				t.Fatalf("login_alert message for an invalid value does not say invalid: %q", got.Message)
			}
			if a, _ := m.Status().Extra["action_mode"].(string); a != tc.wantExtra {
				t.Fatalf("status extra action_mode = %q, want %q", a, tc.wantExtra)
			}
		})
	}
}
