// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="portscan_cycle_timeout_v1240_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="v1.240 BUG-PORTSCAN-DAEMON-CYCLE-HAS-NO-TIMEOUT-UNBOUNDED-GAP: a hung detection cycle is bounded. A substitute cycle (bash with a long-running child) is killed at the shortened cycleTimeout together with its child (whole process group), runCycle returns promptly and records the timeout as the module's last error; a cycle that finishes in time clears the error (control). Hermetic: runs only a local bash/sleep, no nftban script, no firewall or network change."
// meta:inventory.files=""
// meta:inventory.binaries="bash,sleep"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package portscan

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/module"
)

func withCycle(t *testing.T, timeout time.Duration, script string) {
	t.Helper()
	origT, origC := cycleTimeout, cycleCommand
	cycleTimeout = timeout
	cycleCommand = func(ctx context.Context) *exec.Cmd {
		return exec.CommandContext(ctx, "bash", "-c", script)
	}
	t.Cleanup(func() { cycleTimeout, cycleCommand = origT, origC })
}

func TestPortscanCycle_HungCycleIsKilledWithItsChild_V1240(t *testing.T) {
	pidFile := filepath.Join(t.TempDir(), "child.pid")
	// The child (sleep) is what hangs; bash waits on it, like a cycle stuck in journalctl/nft.
	withCycle(t, 300*time.Millisecond, `sleep 60 & echo $! > "`+pidFile+`"; wait`)

	m := newTestModule()
	m.status = module.NewStatus(ModuleName)
	start := time.Now()
	m.runCycle()
	elapsed := time.Since(start)

	if elapsed > 10*time.Second {
		t.Fatalf("runCycle took %s on a hung cycle: the cycle is not bounded", elapsed)
	}
	if elapsed < 250*time.Millisecond {
		t.Fatalf("runCycle returned after %s: the substitute cycle did not run (non-vacuity)", elapsed)
	}
	if st := m.Status(); !strings.Contains(st.LastError, "timed out") {
		t.Fatalf("a killed cycle must be visible as the last error, got %q", st.LastError)
	}

	raw, err := os.ReadFile(pidFile)
	if err != nil {
		t.Fatalf("child pid not recorded (non-vacuity): %v", err)
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(raw)))
	if err != nil || pid <= 0 {
		t.Fatalf("bad child pid %q", raw)
	}
	deadline := time.Now().Add(5 * time.Second)
	for syscall.Kill(pid, 0) == nil {
		if time.Now().After(deadline) {
			_ = syscall.Kill(pid, syscall.SIGKILL)
			t.Fatalf("child %d of the timed-out cycle is still running: only bash was killed, not its process group", pid)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func TestPortscanCycle_CompletedCycleClearsError_V1240(t *testing.T) {
	withCycle(t, 10*time.Second, `exit 0`)
	m := newTestModule()
	m.status = module.NewStatus(ModuleName)
	m.status.RecordError(errCycleTimeout)
	m.runCycle()
	if st := m.Status(); st.LastError != "" {
		t.Fatalf("a completed cycle must clear the error, got %q", st.LastError)
	}
}
