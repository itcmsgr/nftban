// =============================================================================
// NFTBan v1.242 - loginmon_input_reason_v1242_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_input_reason_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-24"
// meta:description="UPDATE-15: the reason of a source state is part of the modules answer (extra.input_reasons), changes together with the state, disappears when the source is OK, and the JSON answer does not contain the key when there is no reason."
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
	"encoding/json"
	"strings"
	"sync"
	"testing"
)

func TestInputReasonInStatus(t *testing.T) {
	m := New()
	m.recordInputState("webauth", inputStateOK)
	b, err := json.Marshal(m.Status())
	if err != nil || strings.Contains(string(b), "input_reasons") {
		t.Fatalf("no reason recorded, answer: %s (%v)", b, err)
	}
	m.recordInputStateReason("ftpauth", inputStateWarnNoLogs, "ftp_file_daemon_present_no_logs")
	got, _ := m.Status().Extra["input_reasons"].(map[string]string)
	if got["ftpauth"] != "ftp_file_daemon_present_no_logs" || len(got) != 1 {
		t.Fatalf("input_reasons = %v", got)
	}
	m.recordInputState("ftpauth", inputStateOK)
	if _, ok := m.Status().Extra["input_reasons"]; ok {
		t.Error("the reason is still there after the source is OK")
	}
}

// Every state other than OK that the start records has a reason in the answer.
func TestStartRecordsReasons(t *testing.T) {
	m := New()
	m.startFileWatchers(cancelledCtx())
	st := m.Status()
	src, _ := st.Extra["input_sources"].(map[string]string)
	why, _ := st.Extra["input_reasons"].(map[string]string)
	for _, n := range []string{"webauth", "ftpauth", "roundcube"} {
		if src[n] == "" || (src[n] != inputStateOK) != (why[n] != "") {
			t.Errorf("%s: state=%q reason=%q", n, src[n], why[n])
		}
	}
}

func TestInputReasonConcurrent(t *testing.T) {
	m := New()
	var wg sync.WaitGroup
	for i := 0; i < 4; i++ {
		wg.Add(2)
		go func() {
			defer wg.Done()
			for j := 0; j < 200; j++ {
				m.recordInputStateReason("journal", inputStateWatcherDown, "watcher_respawn")
				m.recordInputState("journal", inputStateOK)
			}
		}()
		go func() {
			defer wg.Done()
			for j := 0; j < 200; j++ {
				st := m.Status().Extra
				s, _ := st["input_sources"].(map[string]string)
				r, _ := st["input_reasons"].(map[string]string)
				if (s["journal"] == inputStateWatcherDown) != (r["journal"] != "") {
					t.Errorf("state %q with reason %q", s["journal"], r["journal"])
					return
				}
			}
		}()
	}
	wg.Wait()
}
