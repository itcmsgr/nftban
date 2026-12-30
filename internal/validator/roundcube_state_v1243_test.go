// =============================================================================
// NFTBan v1.243 - Health finding of the Roundcube source
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="validator_roundcube_state_v1243_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="The finding takes the action of the service answer: a form that is not known is a warning although the log is read, an install folder that cannot be looked at is information and never 'not present', an acked source stays visible, an empty log gives no finding."
//
// meta:inventory.files="roundcube_state_v1243_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package validator

import (
	"strings"
	"testing"
)

func roundcubeFinding(t *testing.T, ack, input, reason, state, action string) *Finding {
	t.Helper()
	fakeService(t, `{"success":true,"data":{"loginmon":{"running":true,"extra":{"input_sources":{"journal":"OK","webauth":"OK","ftpauth":"OK","roundcube":"`+input+`"},"input_reasons":{"roundcube":"`+reason+`"},"roundcube":{"state":"`+state+`","action":"`+action+`"}}}}}`)
	_, fs := evalLogin(t, "NFTBAN_LOGIN_ALERT_ENABLED=\"true\"\nLOGINMON_SOURCE_ACK=\""+ack+"\"\n", ServiceState{Nftband: RuntimeRunning})
	for i := range fs {
		if strings.Contains(fs[i].Message, "roundcube") {
			return &fs[i]
		}
	}
	return nil
}

func TestRoundcubeFinding(t *testing.T) {
	if f := roundcubeFinding(t, "", "OK", "", "source_empty", ""); f != nil {
		t.Errorf("an empty log is no finding: %+v", f)
	}
	f := roundcubeFinding(t, "", "OK", "", "unsupported_format", "Report it.")
	if f == nil || f.Severity != SeverityWarn || !strings.Contains(f.Message, "not counted") || !strings.HasPrefix(f.Remediation, "Report it.") {
		t.Errorf("unknown form: %+v", f)
	}
	if f = roundcubeFinding(t, "roundcube", "OK", "", "unsupported_format", "Report it."); f == nil || f.Severity != SeverityInfo {
		t.Errorf("acked: %+v", f)
	}
	f = roundcubeFinding(t, "", "WARN_NO_LOGS", "roundcube_log_unreadable", "source_unreadable", "NFTBan cannot read /x.")
	if f == nil || f.Severity != SeverityWarn || !strings.HasPrefix(f.Remediation, "NFTBan cannot read /x.") || !strings.Contains(f.Remediation, "LOGINMON_SOURCE_ACK") {
		t.Errorf("unreadable: %+v", f)
	}
	f = roundcubeFinding(t, "", "NO_LOGS", "roundcube_not_checked", "source_unreadable", "NFTBan cannot look into /x.")
	if f == nil || f.Severity != SeverityInfo || strings.Contains(f.Message, "not present") || !strings.Contains(f.Message, "/x") {
		t.Errorf("not checked: %+v", f)
	}
}
