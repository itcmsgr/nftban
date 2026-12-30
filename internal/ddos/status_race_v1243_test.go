// =============================================================================
// NFTBan v1.243 - ddos: Status() while the module works
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ddos_status_race_v1243_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="Status() is asked while the module starts with a failing reconcile and while the periodic check sets the mode. Needs go test -race to find a missing lock."
//
// meta:inventory.files="status_race_v1243_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package ddos

import (
	"context"
	"errors"
	"testing"
)

func TestStatus_WhileTheModuleWorks(t *testing.T) {
	stubReconcile(t)
	runReconcile = func() error { return errors.New("reconcile failed") }
	m, _ := newStoppableModule(t, true)
	m.checkInterval = 1 << 40 // the check is called below
	done := make(chan struct{})
	go func() {
		defer close(done)
		if err := m.Start(context.Background()); err != nil {
			t.Errorf("Start: %v", err)
		}
		if st := m.Status(); st.ErrorCount != 1 || st.LastError == "" {
			t.Errorf("the failed reconcile is not recorded: %+v", st)
		}
		for i := 0; i < 5; i++ {
			m.checkStatus()
		}
	}()
	for {
		st := m.Status()
		select {
		case <-done:
			m.cancel()
			if st = m.Status(); st.EventCount != 5 || st.Extra["mode"] == "" {
				t.Errorf("%+v", st)
			}
			return
		default:
		}
	}
}
