// =============================================================================
// NFTBan v1.242 - --mode=restore only reports
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="restore-report-only-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="--mode=restore in every outcome (refused, not clear, an earlier firewall found, unusable record): install_state is byte-identical, no file is written, no command that changes the firewall or a service runs, no execution dependency is built, exit is never 0 (owner 2026-12-29)"
// =============================================================================
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/internal/installer/uninstall"
)

func TestRestore_OnlyReports(t *testing.T) {
	record := func(active bool) []byte {
		now := time.Now()
		b, err := json.Marshal(uninstall.PriorRecord{SchemaVersion: uninstall.PriorRecordSchemaVersion, FirewallType: "csf", RecordedAt: &now, InstallerVersion: "1.200.0", ActiveAtInstall: &active})
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	for name, c := range map[string]struct {
		record  []byte
		restore bool
		exit    int
	}{
		"nothing recorded":             {nil, false, 0},
		"nothing recorded, asked for":  {nil, true, 0},
		"earlier csf, not asked for":   {record(true), false, 0},
		"earlier csf, asked for":       {record(true), true, state.ExitRefused},
		"earlier csf was not active":   {record(false), true, 0},
		"the record is no valid JSON":  {[]byte("{"), true, state.ExitFatal},
		"the record has another shape": {[]byte("{\"schema_version\":\"1\"}"), true, 0},
	} {
		t.Run(name, func(t *testing.T) {
			fake := &fakeDispatcherDeps{preflightOK: true, activeRet: true, safeRet: true}
			withFakeDeps(t, fake)
			m := executor.NewMockExecutor()
			if c.record != nil {
				m.Files[uninstall.PriorAuthorityPath] = c.record
			}
			sf, before := committedState(t)
			sf.Mode, sf.Version = "restore", "9.9.9" // as main() sets them, in memory only
			exit := runRestoreDecide(context.Background(), m, sf, &config{mode: "restore", restorePriorAuthority: c.restore}, newTestLogger(t))
			if exit == 0 || (c.exit != 0 && exit != c.exit) {
				t.Errorf("exit = %d, want %d (0 = any but success)", exit, c.exit)
			}
			after, err := os.ReadFile(sf.Path())
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(before, after) || sf.State != state.StateCommitted {
				t.Errorf("install_state changed: %s\n%s", sf.State, after)
			}
			if fake.insertCalls != 0 || fake.mutateCalls != 0 || len(m.WrittenFiles) > 0 || len(changes(m)) > 0 {
				t.Errorf("the host was changed: insert=%d mutate=%d files=%d commands=%q", fake.insertCalls, fake.mutateCalls, len(m.WrittenFiles), changes(m))
			}
			for _, cmd := range m.Commands {
				if l := cmd.Name + " " + strings.Join(cmd.Args, " "); strings.HasPrefix(l, "systemctl ") && !strings.HasPrefix(l, "systemctl is-") && !strings.HasPrefix(l, "systemctl show") {
					t.Errorf("ran %q", l)
				}
			}
			if historyWriteAllowed(&config{mode: "restore"}, sf.State) {
				t.Error("a restore would be written into the update history")
			}
		})
	}
}
