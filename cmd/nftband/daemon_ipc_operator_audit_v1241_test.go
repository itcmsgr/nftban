// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

import (
	"strings"
	"testing"
)

// An operator's change names who made it; reads and other roles add nothing, and request values
// cannot start a second journal line. In-memory test, reserved documentation address.
func TestOperatorAuditLine(t *testing.T) {
	old := peerUserName
	peerUserName = func(uint32) (string, bool) { return "operator1", true }
	defer func() { peerUserName = old }()

	req := SocketRequest{Method: "unpersist_ban", Params: map[string]any{"ip": "192.0.2.7"}}
	got := operatorAuditLine(roleUser, 1001, req, true)
	want := `[OPERATOR] uid=1001 user="operator1" method=unpersist_ban success=true ip="192.0.2.7"`
	if got != want {
		t.Fatalf("got  %s\nwant %s", got, want)
	}
	if l := operatorAuditLine(roleRoot, 0, req, true); l != "" {
		t.Errorf("root request logged: %s", l)
	}
	if l := operatorAuditLine(roleUser, 1001, SocketRequest{Method: "check"}, true); l != "" {
		t.Errorf("read logged: %s", l)
	}
	req.Params["ip"] = "192.0.2.7\n[OPERATOR] uid=0"
	if l := operatorAuditLine(roleUser, 1001, req, false); strings.Contains(l, "\n") {
		t.Errorf("request value started a new line: %q", l)
	}
}
