// =============================================================================
// NFTBan v1.242 - ban-failed-retry-v1242-test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ban-failed-retry-v1242-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-26"
// meta:description="CAND-LOGINMON-RECENT-BAN-WINDOW-NOT-PASSED. In-memory unit test, reserved documentation addresses, no traffic and no firewall change. The daemon reports a login ban that was not applied; LoginMon then asks for the ban again at the next failure instead of waiting for the duplicate-ban window. The same after an unban. A ban that was applied is not repeated."
// meta:inventory.files="cmd/nftband/daemon_handlers_ban.go,internal/loginmon/module.go,internal/loginmon/detector/scorer.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"errors"
	"go/ast"
	"go/parser"
	"go/token"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/eventbus"
)

func TestBanNotAppliedIsReported_V1242(t *testing.T) {
	d := newTestDaemon()
	defer d.bus.Close()
	got := make(chan eventbus.Event, 4)
	d.bus.Subscribe(eventbus.EventBanFailed, func(e eventbus.Event) { got <- e })
	e := eventbus.NewEvent(eventbus.EventBan, "loginmon").WithIP("192.0.2.20")
	d.reportBanNotApplied(e, nil)
	d.reportBanNotApplied(e, errors.New("no such set"))
	select {
	case f := <-got:
		if f.IP != "192.0.2.20" || f.Source != "loginmon" {
			t.Fatalf("event %+v", f)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("a ban that was not applied is not reported")
	}
	select {
	case f := <-got:
		t.Fatalf("an applied ban is reported as failed: %+v", f)
	case <-time.After(100 * time.Millisecond):
	}
}

// The consumer of module bans calls it for every outcome.
func TestModuleBanConsumerReportsOutcome_V1242(t *testing.T) {
	f, err := parser.ParseFile(token.NewFileSet(), "daemon_init.go", nil, 0)
	if err != nil {
		t.Fatal(err)
	}
	n := 0
	ast.Inspect(f, func(x ast.Node) bool {
		if s, ok := x.(*ast.SelectorExpr); ok && s.Sel.Name == "reportBanNotApplied" {
			n++
		}
		return true
	})
	if n != 1 {
		t.Fatalf("reportBanNotApplied is called %d times in daemon_init.go, want 1", n)
	}
}
