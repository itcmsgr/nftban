// =============================================================================
// NFTBan - installer --detect-external mode tests (v1.241 C2)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="detect_mode_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 C2: --detect-external prints the extfw.Detect result with one verdict (empty / coexistence / conflict / unknown) and the foreign or unreadable tables, and is read-only: only read commands run, no file or directory is written, no table is deleted, and main dispatches it before the logger and the installer lock. Mock executor, documentation addresses; no host access."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"bytes"
	"encoding/json"
	"os"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

const dmDockerFilter = "table ip filter {\n\tchain DOCKER {\n\t\tip daddr 192.0.2.66 iifname != \"br-app0\" oifname \"br-app0\" tcp dport 80 counter packets 0 bytes 0 accept\n\t}\n\tchain FORWARD {\n\t\ttype filter hook forward priority filter; policy drop;\n\t\tcounter packets 0 bytes 0 jump DOCKER-USER\n\t\toifname \"br-app0\" counter packets 0 bytes 0 jump DOCKER\n\t}\n\tchain DOCKER-USER {\n\t\tcounter packets 0 bytes 0 return\n\t}\n}\n"

const dmDockerNat = "table ip nat {\n\tchain PREROUTING {\n\t\ttype nat hook prerouting priority dstnat; policy accept;\n\t\tfib daddr type local counter packets 0 bytes 0 jump DOCKER\n\t}\n\tchain DOCKER {\n\t\ttcp dport 8181 counter packets 0 bytes 0 dnat to 192.0.2.66:80\n\t}\n}\n"

const dmForeignFilter = "table ip filter {\n\tchain INPUT {\n\t\ttype filter hook input priority filter; policy drop;\n\t\ttcp dport 22 counter packets 0 bytes 0 accept\n\t}\n}\n"

const dmIptablesSave = "*filter\n-A INPUT -p tcp --dport 22 -j ACCEPT\n-A FORWARD -j DOCKER-USER\n-A DOCKER-USER -j RETURN\nCOMMIT\n"

// dmHost builds a host: the nft tables given (body "UNREADABLE" = nft list table fails) and, when
// rules is true, an iptables-save that shows live rules.
func dmHost(tables map[string]string, rules bool) *executor.MockExecutor {
	m := executor.NewMockExecutor()
	m.ExistingCommands["nft"] = true
	m.ExistingCommands["iptables-save"] = rules
	if rules {
		m.RunResults["iptables-save:"] = executor.Result{ExitCode: 0, Stdout: dmIptablesSave}
	} else {
		m.RunResults["iptables-save:"] = executor.Result{ExitCode: 127, Stderr: "iptables-save: not found"}
	}
	var list []string
	for t, body := range tables {
		list = append(list, "table "+t)
		f := strings.Fields(t)
		if body == "UNREADABLE" {
			m.RunResults["nft:list:table:"+f[0]+":"+f[1]] = executor.Result{ExitCode: 1, Stderr: "Error: Could not process rule"}
			continue
		}
		m.RunResults["nft:list:table:"+f[0]+":"+f[1]] = executor.Result{ExitCode: 0, Stdout: body}
	}
	m.RunResults["nft:list:tables"] = executor.Result{ExitCode: 0, Stdout: strings.Join(list, "\n") + "\n"}
	return m
}

func dmRun(t *testing.T, m *executor.MockExecutor) detectReport {
	t.Helper()
	var out bytes.Buffer
	if rc := runDetectExternal(m, &out); rc != 0 {
		t.Fatalf("runDetectExternal rc=%d", rc)
	}
	var rep detectReport
	if err := json.Unmarshal(out.Bytes(), &rep); err != nil {
		t.Fatalf("output is not one JSON document: %v\n%s", err, out.String())
	}
	return rep
}

func TestDetectExternal_Verdicts(t *testing.T) {
	cases := []struct {
		name    string
		tables  map[string]string
		rules   bool
		verdict string
		named   string
	}{
		{"clean host, no iptables binary", map[string]string{"ip nftban": "x"}, false, detectVerdictEmpty, ""},
		{"Docker host", map[string]string{"ip filter": dmDockerFilter, "ip nat": dmDockerNat}, true, detectVerdictCoexistence, ""},
		{"foreign rules, no iptables service", map[string]string{"ip filter": dmForeignFilter, "ip nat": dmDockerNat}, true, detectVerdictConflict, "ip filter (foreign)"},
		{"unreadable runtime table", map[string]string{"ip filter": dmDockerFilter, "ip nat": "UNREADABLE"}, true, detectVerdictUnknown, "ip nat (unknown)"},
	}
	for _, c := range cases {
		rep := dmRun(t, dmHost(c.tables, c.rules))
		if rep.Verdict != c.verdict {
			t.Errorf("%s: verdict=%q; want %q (result %+v)", c.name, rep.Verdict, c.verdict, rep.Result)
		}
		if c.named != "" && !strings.Contains(strings.Join(rep.ConflictTables, ","), c.named) {
			t.Errorf("%s: conflict_tables=%v; want it to name %q", c.name, rep.ConflictTables, c.named)
		}
		if c.named == "" && len(rep.ConflictTables) != 0 {
			t.Errorf("%s: conflict_tables=%v; want none", c.name, rep.ConflictTables)
		}
	}
	// The per-table classes are in the document: health reads them.
	rep := dmRun(t, dmHost(map[string]string{"ip filter": dmDockerFilter, "ip nat": dmDockerNat}, true))
	got := map[string]string{}
	for _, tc := range rep.Result.Tables {
		got[tc.Table] = tc.Class
	}
	if got["ip filter"] != "runtime:docker" || got["ip nat"] != "runtime:docker" {
		t.Errorf("tables=%v; want ip filter and ip nat runtime:docker", got)
	}
}

// The mode is read-only: only read commands, no file or directory written, no table deleted.
func TestDetectExternal_WritesNothing(t *testing.T) {
	m := dmHost(map[string]string{"ip filter": dmForeignFilter, "ip nat": "UNREADABLE"}, true)
	dirs := len(m.Dirs)
	dmRun(t, m)
	if len(m.WrittenFiles) != 0 || len(m.Dirs) != dirs || len(m.NftDeleteTableCalls) != 0 {
		t.Fatalf("writes: files=%v dirs=%d->%d nft deletes=%v; want none", m.WrittenFiles, dirs, len(m.Dirs), m.NftDeleteTableCalls)
	}
	for _, c := range m.Commands {
		key := c.Name + " " + strings.Join(c.Args, " ")
		if !(strings.HasPrefix(key, "nft list ") || key == "iptables-save " || strings.HasPrefix(key, "systemctl is-")) {
			t.Errorf("command %q is not a read", key)
		}
	}
}

// main dispatches the mode before the logger (which opens the installer log) and before the
// installer lock: the state directory and the log are never touched.
func TestDetectExternal_DispatchedBeforeLoggerAndLock(t *testing.T) {
	src, err := os.ReadFile("main.go")
	if err != nil {
		t.Fatalf("read main.go: %v", err)
	}
	s := string(src)
	d := strings.Index(s, "runDetectExternal(")
	l := strings.Index(s, ":= logging.New(")
	k := strings.Index(s, "= lock.Acquire(")
	if d < 0 || l < 0 || k < 0 || d > l || d > k {
		t.Fatalf("dispatch order: detect=%d logging.New=%d lock.Acquire=%d; detect must come first", d, l, k)
	}
}

func TestDetectExternal_FlagAllowlist(t *testing.T) {
	if !detectAllowedFlags["detect-external"] || !detectAllowedFlags["json"] || len(detectAllowedFlags) != 2 {
		t.Fatalf("allowlist=%v; want only detect-external and json", detectAllowedFlags)
	}
}
