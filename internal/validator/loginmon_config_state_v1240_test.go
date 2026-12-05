// =============================================================================
// NFTBan v1.240 - LoginMon config state follows LOGIN_ENABLED as nftband resolves it
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_config_state_v1240_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-05"
// meta:description="BUG-VALIDATOR-LOGINMON-STATE-READS-ALERT-KEY-NOT-LOGIN-ENABLED: evaluateLoginMon took the config state from NFTBAN_LOGIN_ALERT_ENABLED (e-mail alert switch) instead of LOGIN_ENABLED, so a default install reported LoginMon disabled while it banned. Table: default (no key) = enabled; alert switch off does not disable LoginMon; LOGIN_ENABLED=false in main.conf / main.conf.local / central nftban.conf.local disables; the last file wins (main.conf.local true over main.conf false; central false over module true)."
// meta:input="setupTestConfig (temp ConfigDir) → evaluateLoginMon"
// meta:output="t.Errorf on a wrong config state"
// meta:depends="testing"
// meta:inventory.files="internal/validator/module_health.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="conf.d/login/main.conf,conf.d/login/main.conf.local,nftban.conf.local,conf.d/login_alert.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package validator

import "testing"

func TestLoginMonConfigStateFollowsLoginEnabled(t *testing.T) {
	cases := []struct {
		name  string
		files map[string]string
		want  ConfigState
	}{
		{"default install, no key anywhere", map[string]string{}, ConfigEnabled},
		{"shipped main.conf true, alert switch off", map[string]string{
			"conf.d/login/main.conf":  `LOGIN_ENABLED="true"`,
			"conf.d/login_alert.conf": `NFTBAN_LOGIN_ALERT_ENABLED="false"`,
		}, ConfigEnabled},
		{"main.conf false", map[string]string{
			"conf.d/login/main.conf": `LOGIN_ENABLED="false"`,
		}, ConfigDisabled},
		{"main.conf.local false over main.conf true", map[string]string{
			"conf.d/login/main.conf":       `LOGIN_ENABLED="true"`,
			"conf.d/login/main.conf.local": "# override\nLOGIN_ENABLED=\"false\"\n",
		}, ConfigDisabled},
		{"main.conf.local true over main.conf false", map[string]string{
			"conf.d/login/main.conf":       `LOGIN_ENABLED="false"`,
			"conf.d/login/main.conf.local": `LOGIN_ENABLED="true"`,
		}, ConfigEnabled},
		{"central nftban.conf.local false wins", map[string]string{
			"conf.d/login/main.conf.local": `LOGIN_ENABLED="true"`,
			"nftban.conf.local":            `LOGIN_ENABLED="false"`,
		}, ConfigDisabled},
		{"last definition in one file wins", map[string]string{
			"conf.d/login/main.conf.local": "LOGIN_ENABLED=\"false\"\nLOGIN_ENABLED=\"true\"\n",
		}, ConfigEnabled},
		{"alert switch on does not enable a disabled LoginMon", map[string]string{
			"conf.d/login/main.conf.local":  `LOGIN_ENABLED="false"`,
			"conf.d/login_alert.conf.local": `NFTBAN_LOGIN_ALERT_ENABLED="true"`,
		}, ConfigDisabled},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			cleanup := setupTestConfig(t, c.files)
			defer cleanup()
			h := evaluateLoginMon(ServiceState{Nftband: RuntimeStopped})
			if h.Config != c.want {
				t.Errorf("config = %s, want %s", h.Config, c.want)
			}
		})
	}
}
