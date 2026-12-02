// =============================================================================
// NFTBan v1.239 - LoginMon starts the journal watcher and no EVE watcher
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_no_eve_watcher_v1239_test"
// meta:type="test"
// meta:version="1.239.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="Owner 2026-12-02 dead-code follow-up of #1597: since #1597 Suricata EVE lines reach no LoginMon detector, so the EVE watcher was removed. Asserts: (1) at runtime, LOGIN_MODE=suricata (Suricata available) and LOGIN_MODE=auto (Suricata available, resolves to hybrid) both start the journal watcher through Start(); (2) by source inspection of module.go, every goroutine Start() launches from its mode switch is runJournalWatcher, no function named runEVEWatcher/processEVELines exists, and DefaultEVEPath is read only by checkSuricataAvailable (mode resolution, unchanged). Hermetic: in-memory unit test, injected sleep child in place of journalctl, file watchers stubbed, no root, no traffic or firewall change."
// meta:inventory.files="internal/loginmon/module.go"
// meta:inventory.binaries="sleep"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package loginmon

import (
	"context"
	"go/ast"
	"go/parser"
	"go/token"
	"os/exec"
	"sync/atomic"
	"testing"
	"time"
)

func TestSuricataAndAutoModes_StartJournalWatcher(t *testing.T) {
	for _, configured := range []Mode{ModeSuricata, ModeAuto} {
		t.Run(string(configured), func(t *testing.T) {
			m := newTestModule()
			m.config.Enabled = true
			m.mode = configured
			m.suricataAvail = true
			m.mode = m.detectMode()

			var journalSpawns int64
			m.newJournalCmd = func(ctx context.Context) *exec.Cmd {
				atomic.AddInt64(&journalSpawns, 1)
				return exec.CommandContext(ctx, "sleep", "30")
			}
			m.newWatcherCmd = func(ctx context.Context, _ string) *exec.Cmd {
				return exec.CommandContext(ctx, "sleep", "30")
			}

			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			if err := m.Start(ctx); err != nil {
				t.Fatalf("Start: %v", err)
			}
			deadline := time.Now().Add(5 * time.Second)
			for atomic.LoadInt64(&journalSpawns) == 0 && time.Now().Before(deadline) {
				time.Sleep(10 * time.Millisecond)
			}
			if atomic.LoadInt64(&journalSpawns) == 0 {
				t.Fatalf("mode=%s (resolved %s): no journal watcher started", configured, m.mode)
			}
		})
	}
}

func TestModuleSource_NoEVEWatcher(t *testing.T) {
	fset := token.NewFileSet()
	f, err := parser.ParseFile(fset, "module.go", nil, 0)
	if err != nil {
		t.Fatalf("parse module.go: %v", err)
	}

	for _, d := range f.Decls {
		fd, ok := d.(*ast.FuncDecl)
		if !ok {
			continue
		}
		switch fd.Name.Name {
		case "runEVEWatcher", "processEVELines":
			t.Errorf("%s: %s still exists; EVE feeds no LoginMon detector", fset.Position(fd.Pos()), fd.Name.Name)
		}

		// DefaultEVEPath may only be read by mode resolution.
		ast.Inspect(fd, func(n ast.Node) bool {
			if id, ok := n.(*ast.Ident); ok && id.Name == "DefaultEVEPath" && fd.Name.Name != "checkSuricataAvailable" {
				t.Errorf("%s: %s reads DefaultEVEPath; only checkSuricataAvailable may", fset.Position(id.Pos()), fd.Name.Name)
			}
			return true
		})

		if fd.Name.Name != "Start" || fd.Recv == nil {
			continue
		}
		// Every goroutine launched from Start()'s mode switch must be the journal watcher.
		var cases int
		ast.Inspect(fd.Body, func(n ast.Node) bool {
			sw, ok := n.(*ast.SwitchStmt)
			if !ok {
				return true
			}
			if sel, ok := sw.Tag.(*ast.SelectorExpr); !ok || sel.Sel.Name != "mode" {
				return true
			}
			for _, st := range sw.Body.List {
				cc := st.(*ast.CaseClause)
				cases++
				var journal bool
				for _, s := range cc.Body {
					g, ok := s.(*ast.GoStmt)
					if !ok {
						continue
					}
					sel, ok := g.Call.Fun.(*ast.SelectorExpr)
					if !ok || sel.Sel.Name != "runJournalWatcher" {
						t.Errorf("%s: Start() mode switch launches a goroutine other than runJournalWatcher", fset.Position(g.Pos()))
						continue
					}
					journal = true
				}
				if !journal {
					t.Errorf("%s: a Start() mode case launches no journal watcher", fset.Position(cc.Pos()))
				}
			}
			return false
		})
		if cases == 0 {
			t.Fatal("Start(): mode switch not found")
		}
	}
}
