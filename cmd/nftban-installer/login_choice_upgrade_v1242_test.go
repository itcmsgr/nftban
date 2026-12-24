// =============================================================================
// NFTBan v1.242 - LoginMon stays off after an upgrade when the operator turned it off
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="login_choice_upgrade_v1242_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-24"
// meta:description="LOGINMON-ON-AFTER-UPGRADE (owner 2026-12-24): the configure phase ran 'nftban login enable' in every mode, so an upgrade turned LoginMon on again after the operator turned it off. Asserts per mode and effective LOGIN_ENABLED value whether the command runs, and the log line that names the case."
// meta:input="Mock executor, temporary config directory and installer log"
// meta:output="t.Errorf when the choice of the operator is lost or the log does not name the case"
// meta:depends="testing,internal/validator,internal/installer/logging,internal/installer/state"
// meta:inventory.files="cmd/nftban-installer/phases.go,internal/installer/services/login.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/internal/validator"
)

func TestPhaseConfigure_LoginChoiceOfTheOperator(t *testing.T) {
	const (
		shipped = "conf.d/login/main.conf"
		local   = "conf.d/login/main.conf.local"
		central = "nftban.conf.local"
		on      = "LOGIN_ENABLED=\"true\"\n"
		off     = "LOGIN_ENABLED=\"false\"\n"
	)
	for _, tc := range []struct {
		name, mode string
		files      map[string]string
		enable     bool
		logText    string
	}{
		{"upgrade, turned off", "upgrade", map[string]string{shipped: on, local: off}, false, "set by the operator; it stays off"},
		{"upgrade, turned off in the central file", "upgrade", map[string]string{shipped: on, central: off}, false, "set by the operator; it stays off"},
		{"repair, turned off", "", map[string]string{shipped: on, local: off}, false, "set by the operator; it stays off"},
		{"upgrade, on", "upgrade", map[string]string{shipped: on}, true, "keeping it on"},
		{"upgrade, on again after off", "upgrade", map[string]string{shipped: on, local: off + on}, true, "keeping it on"},
		{"upgrade, not set", "upgrade", map[string]string{shipped: "# LOGIN_ENABLED=\"false\"\n"}, true, "is not set, enabling it"},
		{"upgrade, no file", "upgrade", nil, true, "is not set, enabling it"},
		{"fresh install, old off value", "install", map[string]string{shipped: on, local: off}, true, "fresh install, enabling it"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			for rel, text := range tc.files {
				p := filepath.Join(dir, rel)
				if err := os.MkdirAll(filepath.Dir(p), 0o750); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(p, []byte(text), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			saved := validator.ConfigDir
			validator.ConfigDir = dir
			t.Cleanup(func() { validator.ConfigDir = saved })

			m := lmMock(lmNormal)
			sf, _ := lmState(t, state.StateSwitchComplete)
			sf.Mode = tc.mode
			logFile := filepath.Join(dir, "installer.log")
			log := logging.New(logFile, false)
			globalPhaseData = phaseData{sshPort: 22}
			_ = phaseConfigure(context.Background(), m, sf, log)
			log.Close()

			ran := false
			for _, c := range m.Commands {
				if strings.HasSuffix(c.Name, "/nftban") && strings.Join(c.Args, " ") == "login enable" {
					ran = true
				}
			}
			if ran != tc.enable {
				t.Errorf("'nftban login enable' ran = %v, want %v", ran, tc.enable)
			}
			text, err := os.ReadFile(logFile)
			if err != nil {
				t.Fatal(err)
			}
			if !strings.Contains(string(text), tc.logText) {
				t.Errorf("the installer log does not name the case %q", tc.logText)
			}
		})
	}
}
