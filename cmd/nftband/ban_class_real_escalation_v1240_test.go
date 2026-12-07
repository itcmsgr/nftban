// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ban_class_real_escalation_v1240_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="In-memory unit test, no traffic/firewall change. v1.240 srv4 review phase E: bans.log class 'escalated' only for a real escalation (LoginMon is_new=false), never because the timeout is > 900 s (a first PortScan 7200 s or BotScan 86400 s ban was logged as escalated). Covers the EventBan subscriber rule (eventBanClass) and the IPC handler rule (ipcBanClass). Also F7 CLI path: nftban-core's escalation reaches the daemon as an IPC ban with source persistent and timeout 0, which the daemon logs as ONE row persistent/0/permanent; nftban-core itself writes no BANNED row (source guard)."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package main

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/banlog"
)

func TestEventBanClass_EscalatedOnlyWhenProducerSaysSo_V1240(t *testing.T) {
	cases := []struct {
		name    string
		timeout int
		data    map[string]any
		want    string
	}{
		{"first PortScan-length module ban", 7200, map[string]any{}, banlog.ClassTemp},
		{"BotScan via BotGuard EventBan (no is_new)", 86400, map[string]any{"duration": "86400s"}, banlog.ClassTemp},
		{"LoginMon first ban", 7200, map[string]any{"is_new": true}, banlog.ClassTemp},
		{"LoginMon repeat-offender ladder", 43200, map[string]any{"is_new": false}, banlog.ClassEscalated},
		{"short temp ban", 900, nil, banlog.ClassTemp},
		{"permanent", 0, map[string]any{"is_new": false}, banlog.ClassPermanent},
	}
	for _, c := range cases {
		if got := eventBanClass(c.timeout, c.data); got != c.want {
			t.Errorf("%s: eventBanClass(%d) = %q want %q", c.name, c.timeout, got, c.want)
		}
	}
}

func TestIPCBanClass_LongTimeoutIsNotEscalated_V1240(t *testing.T) {
	cases := []struct {
		name, source string
		permanent    bool
		timeout      int
		want         string
	}{
		{"first PortScan ban over IPC", "portscan:block", false, 7200, banlog.ClassTemp},
		{"direct BotScan ban over IPC", "botscan", false, 86400, banlog.ClassManual},
		{"login timed", "login", false, 3600, banlog.ClassTemp},
		{"operator", "manual", false, 0, banlog.ClassManual},
		{"permanent flag", "login", true, 0, banlog.ClassPermanent},
	}
	for _, c := range cases {
		cs, _ := ipcBanLabels(c.source)
		if got := ipcBanClass(cs, c.permanent, c.timeout); got != c.want {
			t.Errorf("%s: class = %q want %q", c.name, got, c.want)
		}
	}
}

// F7, CLI path: the escalation IPC ban is logged once, by the daemon, as persistent/0/permanent.
func TestCLIEscalationIPCBan_LoggedAsPromotion_V1240(t *testing.T) {
	cs, ls := ipcBanLabels(escalationPromotionSource)
	if ls != "persistent" {
		t.Fatalf("log source = %q want persistent", ls)
	}
	if got := ipcBanClass(cs, false, 0); got != banlog.ClassPermanent {
		t.Fatalf("class = %q want permanent", got)
	}

	src, err := os.ReadFile(filepath.Join("..", "nftban-core", "cmd_ban.go"))
	if err != nil {
		t.Fatalf("read cmd_ban.go: %v", err)
	}
	if !strings.Contains(string(src), `ipcBanSource = "persistent"`) {
		t.Error(`nftban-core escalation no longer sends source "persistent": its promotion row would carry the detector label`)
	}
	// The daemon is the only writer of the BANNED row: nftban-core must not write one itself.
	if regexp.MustCompile(`banlog\.LogBan(Full|WithID|WithReason)?\(`).Match(src) {
		t.Error("cmd/nftban-core/cmd_ban.go writes a BANNED row itself: the promotion would have two rows")
	}
}
