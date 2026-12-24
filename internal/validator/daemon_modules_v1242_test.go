// =============================================================================
// NFTBan v1.242 - daemon_modules_v1242_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="daemon_modules_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-24"
// meta:description="UPDATE-15: health takes the LoginMon source states and the BotGuard state from the modules answer of the running service. Real unix sockets with a fake service: normal answer, answer without reasons (older service), no answer in time, refusal, malformed answers, no socket. A stopped service is not asked (its socket would start it)."
// meta:inventory.files="internal/validator/daemon_modules.go,internal/validator/module_health.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package validator

import (
	"bufio"
	"net"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// No test of this package asks a real service on the machine it runs on.
func init() {
	daemonModulesFunc = func() (map[string]daemonModule, string) { return nil, "no service in this test" }
}

// stubSources makes the service answer with these LoginMon sources ("STATE" or "STATE reason").
// The expected sources that are not named answer OK.
func stubSources(t *testing.T, sources map[string]string) {
	t.Helper()
	yes := true
	lm, bg := daemonModule{Enabled: true, Running: &yes}, daemonModule{Enabled: true, Running: &yes}
	lm.Extra.InputSources, lm.Extra.InputReasons = map[string]string{}, map[string]string{}
	for _, n := range loginMonSourceNames {
		lm.Extra.InputSources[n] = "OK"
	}
	for n, v := range sources {
		st, reason, _ := strings.Cut(v, " ")
		lm.Extra.InputSources[n] = st
		if reason != "" {
			lm.Extra.InputReasons[n] = reason
		}
	}
	old := daemonModulesFunc
	daemonModulesFunc = func() (map[string]daemonModule, string) {
		return map[string]daemonModule{"loginmon": lm, "botguard": bg}, ""
	}
	t.Cleanup(func() { daemonModulesFunc = old })
}

// fakeService answers every connection with reply ("" = never answers) and counts them.
func fakeService(t *testing.T, reply string) *atomic.Int32 {
	t.Helper()
	sock := filepath.Join(t.TempDir(), "s.sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	var n atomic.Int32
	done := make(chan struct{})
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			n.Add(1)
			go func() {
				defer c.Close()
				_, _ = bufio.NewReader(c).ReadString('\n')
				if reply == "" {
					<-done
					return
				}
				_, _ = c.Write([]byte(reply + "\n"))
			}()
		}
	}()
	oldP, oldT, oldF := daemonSocketPath, daemonModulesTimeout, daemonModulesFunc
	daemonSocketPath, daemonModulesTimeout, daemonModulesFunc = sock, 300*time.Millisecond, queryDaemonModules
	t.Cleanup(func() {
		daemonSocketPath, daemonModulesTimeout, daemonModulesFunc = oldP, oldT, oldF
		close(done)
		ln.Close()
	})
	return &n
}

func evalLogin(t *testing.T, conf string, st ServiceState) (*ModuleHealth, []Finding) {
	t.Helper()
	cleanup := setupTestConfig(t, map[string]string{"conf.d/login/main.conf": conf})
	defer cleanup()
	SetJournalReader(mockJournalReader{lines: []string{"loginmon_source_binding_heartbeat resolved_by=heartbeat"}})
	defer SetJournalReader(SystemdJournalReader{})
	moduleFindings = nil
	h := evaluateLoginMon(st)
	return h, moduleFindings
}

func TestServiceAnswer_Sources(t *testing.T) {
	const ans = `{"success":true,"data":{"loginmon":{"name":"loginmon","enabled":true,"running":true,"extra":{` +
		`"input_sources":{"journal":"WATCHER_DOWN","webauth":"OK","ftpauth":"WARN_NO_LOGS","roundcube":"NO_LOGS","newsource":"HALF"},` +
		`"input_reasons":{"journal":"watcher_respawn","ftpauth":"ftp_file_daemon_present_no_logs","roundcube":"no_roundcube"}}}}}`
	fakeService(t, ans)
	h, fs := evalLogin(t, "", ServiceState{Nftband: RuntimeRunning})
	want := []struct {
		code string
		sev  Severity
		text string
	}{
		{CodeLoginMonNoInput, SeverityWarn, "journal watcher is DOWN"},
		{CodeLoginMonNoInput, SeverityWarn, "ftpauth source present but produced no readable logs (reason=ftp_file_daemon_present_no_logs)"},
		{CodeLoginMonNoInput, SeverityInfo, "roundcube source not present on this host (reason=no_roundcube)"},
		{CodeLoginMonInputUnknown, SeverityWarn, "newsource source UNKNOWN"},
	}
	if len(fs) != len(want) {
		t.Fatalf("findings: %+v", fs)
	}
	for i, w := range want {
		if fs[i].Code != w.code || fs[i].Severity != w.sev || !strings.Contains(fs[i].Message, w.text) {
			t.Errorf("finding %d = %+v, want %+v", i, fs[i], w)
		}
	}
	if h.Input != InputWatcherDown {
		t.Errorf("Input=%q", h.Input)
	}
}

// A service older than v1.242 sends no reasons: the state counts, the reason is left out.
func TestServiceAnswer_OlderServiceWithoutReasons(t *testing.T) {
	fakeService(t, `{"success":true,"data":{"loginmon":{"running":true,"extra":{"input_sources":{"journal":"WATCHER_DEGRADED","webauth":"OK","ftpauth":"OK","roundcube":"OK"}}}}}`)
	_, fs := evalLogin(t, "", ServiceState{Nftband: RuntimeRunning})
	if len(fs) != 1 || fs[0].Severity != SeverityWarn || !strings.Contains(fs[0].Message, "journal watcher is DEGRADED") ||
		strings.Contains(fs[0].Message, "reason=") {
		t.Fatalf("findings: %+v", fs)
	}
}

func TestServiceAnswer_NoneIsUnknown(t *testing.T) {
	for name, c := range map[string]struct{ reply, why string }{
		"timeout":           {"", "did not answer within"},
		"refused":           {`{"success":false,"error":"no"}`, "refused the question: no"},
		"not JSON":          {"hello", "no readable answer"},
		"no data":           {`{"success":true}`, "malformed"},
		"data is a list":    {`{"success":true,"data":[1]}`, "malformed"},
		"states not words":  {`{"success":true,"data":{"loginmon":{"running":true,"extra":{"input_sources":7}}}}`, "malformed"},
		"other modules":     {`{"success":true,"data":{"ddos":{"running":true}}}`, "does not contain the LoginMon state"},
		"running not given": {`{"success":true,"data":{"loginmon":{}}}`, "does not contain the LoginMon state"},
	} {
		t.Run(name, func(t *testing.T) {
			fakeService(t, c.reply)
			h, fs := evalLogin(t, "", ServiceState{Nftband: RuntimeRunning})
			if len(fs) != 1 || fs[0].Code != CodeLoginMonInputUnknown || fs[0].Severity != SeverityWarn ||
				!strings.Contains(fs[0].Message, "UNKNOWN") || !strings.Contains(fs[0].Message, c.why) {
				t.Fatalf("findings: %+v", fs)
			}
			if h.Input != InputUnknown {
				t.Errorf("Input=%q", h.Input)
			}
		})
	}
	t.Run("no socket", func(t *testing.T) {
		fakeService(t, "")
		daemonSocketPath = filepath.Join(t.TempDir(), "none.sock")
		_, fs := evalLogin(t, "", ServiceState{Nftband: RuntimeRunning})
		if len(fs) != 1 || !strings.Contains(fs[0].Message, "could not be asked") {
			t.Fatalf("findings: %+v", fs)
		}
	})
}

// One source missing from a good answer (for example right after the start) is UNKNOWN alone.
func TestServiceAnswer_MissingSourceIsUnknown(t *testing.T) {
	fakeService(t, `{"success":true,"data":{"loginmon":{"running":true,"extra":{"input_sources":{"journal":"OK","webauth":"OK","ftpauth":"OK"}}}}}`)
	h, fs := evalLogin(t, "", ServiceState{Nftband: RuntimeRunning})
	if len(fs) != 1 || fs[0].Code != CodeLoginMonInputUnknown || !strings.Contains(fs[0].Message, "roundcube source UNKNOWN") {
		t.Fatalf("findings: %+v", fs)
	}
	if h.Input != InputUnknown {
		t.Errorf("Input=%q, one unknown source must not read ok", h.Input)
	}
}

func TestServiceAnswer_LoginMonNotRunning(t *testing.T) {
	fakeService(t, `{"success":true,"data":{"loginmon":{"enabled":false,"running":false,"extra":{}}}}`)
	_, fs := evalLogin(t, "", ServiceState{Nftband: RuntimeRunning})
	if len(fs) != 1 || fs[0].Severity != SeverityWarn || !strings.Contains(fs[0].Message, "not running") {
		t.Fatalf("findings: %+v", fs)
	}
}

// nftband.socket starts the service on a connection: a stopped service is UNKNOWN, not asked.
func TestStoppedServiceIsNotAsked(t *testing.T) {
	n := fakeService(t, `{"success":true,"data":{}}`)
	_, fs := evalLogin(t, "", ServiceState{Nftband: RuntimeStopped})
	if len(fs) != 1 || fs[0].Code != CodeLoginMonInputUnknown || !strings.Contains(fs[0].Message, "nftband is not running") {
		t.Fatalf("findings: %+v", fs)
	}
	if n.Load() != 0 {
		t.Error("the socket of a stopped service was connected")
	}
}

func TestDisabledLoginMonHasNoSourceFinding(t *testing.T) {
	_, fs := evalLogin(t, "LOGIN_ENABLED=\"false\"\n", ServiceState{Nftband: RuntimeStopped})
	if len(fs) != 0 {
		t.Fatalf("findings: %+v", fs)
	}
}

func TestBotGuardStateFromService(t *testing.T) {
	cleanup := setupTestConfig(t, map[string]string{"conf.d/botguard/main.conf": "HTTP_BOTGUARD_ENABLED=\"true\"\n"})
	defer cleanup()
	old := countSetElementsStateFunc
	countSetElementsStateFunc = func(_, _ string) (int, bool, bool) { return 0, true, false }
	defer func() { countSetElementsStateFunc = old }()
	doc := buildDoc([]string{"http_bot_guard"}, []string{"http_bot_suspect", "http_bot_pending", "http_bot_allow",
		"http_bot_grey", "http_bot_ban", "http_bot_emergency"})
	for name, c := range map[string]struct {
		reply, code string
		state       RuntimeState
	}{
		"running":     {`{"success":true,"data":{"botguard":{"running":true}}}`, "", RuntimeRunning},
		"not running": {`{"success":true,"data":{"botguard":{"running":false}}}`, CodeBotGuardNoEvidence, RuntimeRunning},
		"not named":   {`{"success":true,"data":{"ddos":{"running":true}}}`, CodeBotGuardStateUnknown, RuntimeRunning},
		"no answer":   {"", CodeBotGuardStateUnknown, RuntimeRunning},
		"stopped":     {`{"success":true,"data":{"botguard":{"running":true}}}`, CodeBotGuardStateUnknown, RuntimeStopped},
	} {
		t.Run(name, func(t *testing.T) {
			fakeService(t, c.reply)
			moduleFindings = nil
			h := evaluateBotGuard(doc, ServiceState{Nftband: c.state})
			if h.Runtime != c.state || h.Effective != EffectiveIdle {
				t.Errorf("runtime=%s effective=%s", h.Runtime, h.Effective)
			}
			got := ""
			if len(moduleFindings) > 0 {
				got = moduleFindings[0].Code
			}
			if got != c.code || len(moduleFindings) > 1 {
				t.Errorf("findings %+v, want %q", moduleFindings, c.code)
			}
			if c.code != "" && len(moduleFindings) == 1 && moduleFindings[0].Severity != SeverityWarn {
				t.Errorf("severity %s", moduleFindings[0].Severity)
			}
		})
	}
}

// One evaluation asks the service once, for all modules.
func TestServiceIsAskedOnce(t *testing.T) {
	cleanup := setupTestConfig(t, map[string]string{"conf.d/botguard/main.conf": "HTTP_BOTGUARD_ENABLED=\"true\"\n"})
	defer cleanup()
	n := fakeService(t, `{"success":true,"data":{"ddos":{"running":true}}}`)
	SetJournalReader(mockJournalReader{})
	defer SetJournalReader(SystemdJournalReader{})
	evaluateModuleHealth(buildDoc(nil, nil), ServiceState{Nftband: RuntimeRunning})
	if n.Load() != 1 {
		t.Errorf("service asked %d times, want 1", n.Load())
	}
}
