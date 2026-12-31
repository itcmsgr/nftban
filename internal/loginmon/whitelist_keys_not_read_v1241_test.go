// =============================================================================
// NFTBan v1.241 - LOGIN_WHITELIST_LOCALHOST / _PRIVATE: what nftband's LoginMon does with them
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_whitelist_keys_not_read_v1241_test"
// meta:type="test"
// meta:version="1.241.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="Evidence for LOGIN_WHITELIST_LOCALHOST / LOGIN_WHITELIST_PRIVATE equivalence (owner 2026-12-20; read only by the legacy shell monitor, core/nftban_login_classic.sh / _suricata.sh). With each key set true and set false through loginmonConfigFiles, nftband's LoginMon config is identical to the default (no reader), and for 127.0.0.0/8, ::1, RFC1918, fc00::/7, fe80::/10 and 100.64.0.0/10 a ban decision is published as an EventBan with that address (LoginMon itself does not filter these classes). Whether the address is then banned is decided by Backend.Ban's address-class gate: nftbackend loginmon_nonpublic_refused_v1241_test. In-memory unit test, no traffic or firewall change."
// meta:inventory.files="internal/loginmon/module.go"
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
	"reflect"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/eventbus"
	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

func TestLoginWhitelistKeys_NotReadByNftband_v1241(t *testing.T) {
	ips := []string{"127.0.0.1", "127.10.20.30", "::1", "10.1.2.3", "172.16.5.4", "192.168.1.10",
		"fc00::1", "fd12:3456::7", "fe80::1", "100.64.0.1", "100.127.255.254"}
	for _, val := range []string{"true", "false"} {
		m := newTestModule()
		m.config.Enabled = true
		root := t.TempDir()
		loginDir := filepath.Join(root, "conf.d", "login")
		if err := os.MkdirAll(loginDir, 0o755); err != nil {
			t.Fatal(err)
		}
		paths := loginmonConfigFiles(loginDir, root)
		body := "LOGIN_ENABLED=\"true\"\nLOGIN_WHITELIST_LOCALHOST=\"" + val + "\"\nLOGIN_WHITELIST_PRIVATE=\"" + val + "\"\n"
		if err := os.WriteFile(paths[0], []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
		want := *fixedLimits(New()).config
		want.Enabled = true
		for _, p := range paths { // exactly loadConfig's loop
			if data, err := os.ReadFile(p); err == nil {
				m.parseShellConfig(string(data))
			}
		}
		if !reflect.DeepEqual(*m.config, want) {
			t.Fatalf("LOGIN_WHITELIST_*=%s changed LoginMon's config: nftband has a reader now; re-check this evidence", val)
		}

		bans := make(chan eventbus.Event, len(ips))
		m.bus.Subscribe(eventbus.EventBan, func(e eventbus.Event) { bans <- e })
		for _, ip := range ips {
			m.triggerBan(&detector.BanAction{IP: netip.MustParseAddr(ip), Duration: 15 * time.Minute,
				Reason: "ssh_invalid_user", Score: 50, Service: "sshd", IsNew: true})
		}
		seen := map[string]bool{}
		deadline := time.After(5 * time.Second)
		for len(seen) < len(ips) {
			select {
			case e := <-bans:
				seen[e.IP] = true
			case <-deadline:
				t.Fatalf("keys=%s: %d of %d ban decisions published: %v", val, len(seen), len(ips), seen)
			}
		}
		t.Logf("LOGIN_WHITELIST_*=%s: config unchanged; EventBan published for all %d non-public sources (Ban's class gate decides)", val, len(ips))
		m.bus.Close()
	}
}
