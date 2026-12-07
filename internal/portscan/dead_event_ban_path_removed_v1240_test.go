// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="portscan_dead_event_ban_path_removed_v1240_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="v1.240 BUG-DDOS-GO-EVENT-BAN-PATH-DEAD: nothing in nftband published eventbus.EventPortscan, so the portscan module's subscriber (handlePortscanEvent, its per-IP trackers and its EventBan publish) was a dead ban path. Structural AST arm over the shipped module.go: the module subscribes to no event and the handler is gone; negative control over the pre-fix Init() body. Hermetic: parses source only."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""

package portscan

import (
	"go/ast"
	"go/parser"
	"go/token"
	"testing"
)

// portscanDeadEventPathHits reports every event-bus subscription and every handlePortscanEvent declaration.
func portscanDeadEventPathHits(f *ast.File) []string {
	var hits []string
	ast.Inspect(f, func(n ast.Node) bool {
		switch x := n.(type) {
		case *ast.CallExpr:
			if sel, ok := x.Fun.(*ast.SelectorExpr); ok {
				switch sel.Sel.Name {
				case "Subscribe", "SubscribeAll", "SubscribeMultiple":
					hits = append(hits, "call "+sel.Sel.Name+"()")
				}
			}
		case *ast.FuncDecl:
			if x.Name.Name == "handlePortscanEvent" {
				hits = append(hits, "func handlePortscanEvent")
			}
		}
		return true
	})
	return hits
}

func TestPortscanDeadEventBanPath_Removed_V1240(t *testing.T) {
	f, err := parser.ParseFile(token.NewFileSet(), "module.go", nil, 0)
	if err != nil {
		t.Fatalf("parse module.go: %v", err)
	}
	if hits := portscanDeadEventPathHits(f); len(hits) > 0 {
		t.Fatalf("dead EventPortscan ban path is back (no producer publishes it): %v", hits)
	}
}

// NEGATIVE CONTROL: the walker must detect the pre-fix Init()/handler, otherwise the arm above is vacuous.
func TestPortscanDeadEventBanPath_NegativeControl_V1240(t *testing.T) {
	const preFix = `package portscan
func (m *Module) Init(bus *eventbus.Bus) error {
	m.bus = bus
	bus.Subscribe(eventbus.EventPortscan, m.handlePortscanEvent)
	m.detectMode()
	return nil
}
func (m *Module) handlePortscanEvent(e eventbus.Event) {}
`
	f, err := parser.ParseFile(token.NewFileSet(), "prefix_module.go", preFix, 0)
	if err != nil {
		t.Fatalf("parse negative-control source: %v", err)
	}
	if hits := portscanDeadEventPathHits(f); len(hits) != 2 {
		t.Fatalf("negative control: want 2 hits (Subscribe + handler), got %v", hits)
	}
}
