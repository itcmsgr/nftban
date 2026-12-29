// =============================================================================
// NFTBan v1.242 - portscan_runs_v1242_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="portscan_runs_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-27"
// meta:description="QA3-056: health takes the state of the PortScan detection runs from the modules answer of the service. Good, starting, failing, refused bans, older service, no answer, module not running, stopped service, Suricata mode, switched off."
// meta:inventory.files="internal/validator/module_health.go,internal/validator/daemon_modules.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package validator

import (
	"strings"
	"testing"
)

func TestPortscanRuns_V1242(t *testing.T) {
	ans := func(extra string) string {
		return `{"success":true,"data":{"portscan":{"enabled":true,"running":true,"extra":{"mode":"classic"` + extra + `}}}}`
	}
	failing := ans(`,"run_state":"failing","runs_failed":4,"last_good_run":"","run_error":"exit status 1"`)
	for name, c := range map[string]struct {
		reply, mode, enabled string
		svc                  RuntimeState
		code                 string
		sev                  Severity
		text                 string
	}{
		"good":                {ans(`,"run_state":"ok"`), "classic", "true", RuntimeRunning, "", "", ""},
		"starting":            {ans(`,"run_state":"starting"`), "classic", "true", RuntimeRunning, "", "", ""},
		"failing":             {failing, "classic", "true", RuntimeRunning, CodePortscanRunsFail, SeverityWarn, "4 failed run(s) in a row, last good run: none since the start"},
		"refused bans":        {ans(`,"run_state":"bans_refused","runs_bans_refused":3`), "classic", "true", RuntimeRunning, CodePortscanBansRefused, SeverityWarn, "bans are refused (3 runs"},
		"older service":       {ans(""), "classic", "true", RuntimeRunning, CodePortscanRunsUnknown, SeverityWarn, "UNKNOWN"},
		"unknown word":        {ans(`,"run_state":"half"`), "classic", "true", RuntimeRunning, CodePortscanRunsUnknown, SeverityWarn, "UNKNOWN"},
		"no answer":           {"", "classic", "true", RuntimeRunning, CodePortscanRunsUnknown, SeverityWarn, "did not answer"},
		"not running":         {`{"success":true,"data":{"portscan":{"running":false}}}`, "classic", "true", RuntimeRunning, "", "", ""},
		"service starts":      {"", "classic", "true", RuntimeStopped, "", "", ""}, // systemd "activating" is read as not running
		"no answer, suricata": {"", "suricata", "true", RuntimeRunning, "", "", ""},
		"no answer, off":      {"", "classic", "false", RuntimeRunning, "", "", ""},
		"stopped service":     {failing, "classic", "true", RuntimeStopped, "", "", ""},
		"suricata":            {failing, "suricata", "true", RuntimeRunning, "", "", ""},
		"off":                 {failing, "classic", "false", RuntimeRunning, "", "", ""},
	} {
		t.Run(name, func(t *testing.T) {
			cleanup := setupTestConfig(t, map[string]string{"conf.d/portscan/main.conf": "PORTSCAN_ENABLED=\"" + c.enabled + "\"\nPORTSCAN_MODE=\"" + c.mode + "\"\n"})
			defer cleanup()
			fakeService(t, c.reply)
			moduleFindings = nil
			doc := buildDoc([]string{"portscan_detection"}, nil)
			if c.mode == "suricata" {
				doc = buildDoc(nil, nil)
			}
			h := evaluatePortscan(doc)
			if c.enabled == "true" && h.Structural != StructuralPresent {
				t.Fatalf("fixture: structural=%s", h.Structural)
			}
			evaluatePortscanRuns(h, ServiceState{Nftband: c.svc})
			if c.code == "" {
				if len(moduleFindings) != 0 {
					t.Fatalf("findings: %+v", moduleFindings)
				}
				return
			}
			if len(moduleFindings) != 1 || moduleFindings[0].Code != c.code || moduleFindings[0].Severity != c.sev ||
				!strings.Contains(moduleFindings[0].Message, c.text) {
				t.Fatalf("findings: %+v", moduleFindings)
			}
		})
	}
}

// The whole evaluation of health contains the finding.
func TestPortscanRunsAreInHealth_V1242(t *testing.T) {
	cleanup := setupTestConfig(t, map[string]string{"conf.d/portscan/main.conf": "PORTSCAN_ENABLED=\"true\"\nPORTSCAN_MODE=\"classic\"\n"})
	defer cleanup()
	fakeService(t, `{"success":true,"data":{"portscan":{"running":true,"extra":{"run_state":"failing","runs_failed":3}}}}`)
	SetJournalReader(mockJournalReader{})
	defer SetJournalReader(SystemdJournalReader{})
	evaluateModuleHealth(buildDoc([]string{"portscan_detection"}, nil), ServiceState{Nftband: RuntimeRunning})
	for _, f := range moduleFindings {
		if f.Code == CodePortscanRunsFail {
			return
		}
	}
	t.Fatalf("no finding for the failed runs: %+v", moduleFindings)
}
