// =============================================================================
// NFTBan v1.242 - run_health_v1242_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="run_health_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-27"
// meta:description="QA3-056: how the PortScan detection runs end. Just started, quiet server, failed runs, a long run, a stopped run, refused bans, a failure and its repair; the real runCycle with a substitute script and the fields of the status answer."
// meta:inventory.files="internal/portscan/module.go"
// meta:inventory.binaries="bash"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package portscan

import (
	"errors"
	"os/exec"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/module"
)

func refusedErr(t *testing.T) error {
	t.Helper()
	err := exec.Command("bash", "-c", "exit 80").Run()
	if err == nil {
		t.Fatal("exit 80 gave no error")
	}
	return err
}

func TestRunHealth_V1242(t *testing.T) {
	bad, refused := errors.New("exit status 1"), refusedErr(t)
	type step struct {
		after time.Duration // since the step before
		err   error
		want  string
	}
	for name, steps := range map[string][]step{
		"quiet server":               {{time.Minute, nil, "ok"}, {time.Minute, nil, "ok"}, {time.Minute, nil, "ok"}},
		"two failed, then good":      {{time.Minute, bad, "ok"}, {time.Minute, bad, "ok"}, {time.Minute, nil, "ok"}, {time.Minute, bad, "ok"}, {time.Minute, bad, "ok"}},
		"a good run of 5 minutes":    {{time.Minute, nil, "ok"}, {11 * time.Minute, nil, "ok"}},
		"one stopped run, then good": {{time.Minute, nil, "ok"}, {6 * time.Minute, errCycleTimeout, "ok"}, {time.Minute, nil, "ok"}},
		"refused bans":               {{time.Minute, refused, "ok"}, {time.Minute, refused, "ok"}, {time.Minute, refused, "bans_refused"}, {time.Minute, nil, "ok"}},
		"refused run is a good run":  {{time.Minute, bad, "ok"}, {time.Minute, bad, "ok"}, {time.Minute, refused, "ok"}, {time.Minute, bad, "ok"}},
		"three failed, then repair":  {{time.Minute, bad, "ok"}, {time.Minute, bad, "ok"}, {time.Minute, bad, "failing"}, {time.Minute, nil, "ok"}},
		"two long runs, 15 minutes":  {{8 * time.Minute, bad, "ok"}, {7 * time.Minute, bad, "failing"}},
	} {
		t.Run(name, func(t *testing.T) {
			now := time.Now()
			r := runHealth{since: now}
			if got := r.state(now); got != "starting" {
				t.Fatalf("just started: %s", got)
			}
			for i, s := range steps {
				now = now.Add(s.after)
				r.record(s.err, now)
				if got := r.state(now); got != s.want {
					t.Fatalf("run %d: %s, want %s (%+v)", i+1, got, s.want, r)
				}
			}
		})
	}
	// A run that never ends: the time alone says it.
	start := time.Now()
	r := runHealth{since: start}
	if got := r.state(start.Add(14 * time.Minute)); got != "starting" {
		t.Errorf("14 minutes: %s", got)
	}
	if got := r.state(start.Add(15 * time.Minute)); got != "failing" {
		t.Errorf("15 minutes: %s", got)
	}
}

func TestRunCycleReportsRunHealth_V1242(t *testing.T) {
	m := newTestModule()
	m.status = module.NewStatus(ModuleName)
	m.runs = runHealth{since: time.Now()}
	m.status.RecordError(errors.New("start")) // an error at the start is not a failed run
	extra := func(k string) any { return m.Status().Extra[k] }
	if extra("run_state") != "starting" || extra("runs_failed") != 0 || extra("last_good_run") != "" {
		t.Fatalf("start: %+v", m.Status().Extra)
	}
	withCycle(t, 10*time.Second, "exit 1")
	m.runCycle()
	m.runCycle()
	if extra("run_state") != "ok" || extra("runs_failed") != 2 {
		t.Fatalf("two failed: %+v", m.Status().Extra)
	}
	m.runCycle()
	if extra("run_state") != "failing" || extra("run_error") == "" {
		t.Fatalf("three failed: %+v", m.Status().Extra)
	}
	withCycle(t, 10*time.Second, "exit 80")
	for i := 0; i < 3; i++ {
		m.runCycle()
	}
	if extra("run_state") != "bans_refused" || extra("runs_failed") != 0 || extra("runs_bans_refused") != 3 {
		t.Fatalf("refused: %+v", m.Status().Extra)
	}
	withCycle(t, 10*time.Second, "exit 0")
	m.runCycle()
	if extra("run_state") != "ok" || extra("last_good_run") == "" || extra("run_error") != "" || extra("runs_bans_refused") != 0 {
		t.Fatalf("repaired: %+v", m.Status().Extra)
	}
}
