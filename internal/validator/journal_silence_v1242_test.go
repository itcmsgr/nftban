// =============================================================================
// NFTBan v1.242 - journal_silence_v1242_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="journal_silence_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-24"
// meta:description="UPDATE-15: a journal without the start lines (older than 15 minutes, rotated, unreadable) is not evidence that a LoginMon source is healthy. Uses only names that v1.241.1 has too, so it runs there and fails there by its assertion."
// meta:inventory.files="internal/validator/module_health.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package validator

import (
	"errors"
	"strings"
	"testing"
)

func TestJournalSilenceIsNotRecovery(t *testing.T) {
	for name, j := range map[string]mockJournalReader{
		"lines aged out": {lines: []string{"loginmon_source_binding_heartbeat resolved_by=heartbeat sources=4 state=running"}},
		"read failed":    {errKind: ErrTimeout, err: errors.New("timeout")},
	} {
		t.Run(name, func(t *testing.T) {
			cleanup := setupTestConfig(t, map[string]string{"conf.d/login/main.conf": "LOGIN_ENABLED=\"true\"\n"})
			defer cleanup()
			SetJournalReader(j)
			defer SetJournalReader(SystemdJournalReader{})
			moduleFindings = nil
			evaluateLoginMon(ServiceState{Nftband: RuntimeRunning})
			for _, f := range moduleFindings {
				if strings.HasPrefix(f.Code, "VAL-LOGINMON-") && f.Severity == SeverityWarn &&
					strings.Contains(f.Message, "UNKNOWN") && strings.Contains(f.Message, "ftpauth") {
					return
				}
			}
			t.Fatalf("no source state was observed, but health says nothing about it: %+v", moduleFindings)
		})
	}
}

func TestBotGuardOldStartLineIsNoFinding(t *testing.T) {
	cleanup := setupTestConfig(t, map[string]string{"conf.d/botguard/main.conf": "HTTP_BOTGUARD_ENABLED=\"true\"\n"})
	defer cleanup()
	old := countSetElementsStateFunc
	countSetElementsStateFunc = func(_, _ string) (int, bool, bool) { return 0, true, false }
	defer func() { countSetElementsStateFunc = old }()
	SetJournalReader(mockJournalReader{lines: []string{"another line"}})
	defer SetJournalReader(SystemdJournalReader{})
	moduleFindings = nil
	evaluateBotGuard(buildDoc([]string{"http_bot_guard"}, []string{"http_bot_suspect", "http_bot_pending",
		"http_bot_allow", "http_bot_grey", "http_bot_ban", "http_bot_emergency"}), ServiceState{Nftband: RuntimeRunning})
	for _, f := range moduleFindings {
		if strings.Contains(f.Message, "no recent") {
			t.Errorf("a finding only because time passed: %+v", f)
		}
	}
}
