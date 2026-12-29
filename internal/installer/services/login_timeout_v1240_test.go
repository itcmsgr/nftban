// =============================================================================
// NFTBan v1.240 - installer `nftban login enable` gets a timeout that covers the restart
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="login_timeout_v1240_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-05"
// meta:description="BUG-INSTALLER-LOGIN-ENABLE-EXIT-MINUS1-DURING-UPGRADE-WARNING: EnableLogin ran `nftban login enable` with the executor default (30 s); since v1.238.4 the command restarts nftband (stop up to 30 s, notify start up to 90 s) and waits up to 30 s for the modules IPC confirmation, so it was killed (exit -1, spurious upgrade warning). Asserts EnableLogin uses an explicit timeout of at least 30+90+30 s and never the default Run."
// meta:input="executor.MockExecutor wrapper recording the timeout"
// meta:output="t.Errorf on default timeout or too short a bound"
// meta:depends="testing,time,internal/installer/executor"
// meta:inventory.files="internal/installer/services/login.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package services

import (
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

type timeoutRecorder struct {
	*executor.MockExecutor
	defaultRun bool
	timeout    time.Duration
}

func (r *timeoutRecorder) Run(name string, args ...string) executor.Result {
	r.defaultRun = true
	return r.MockExecutor.Run(name, args...)
}

func (r *timeoutRecorder) RunTimeout(d time.Duration, name string, args ...string) executor.Result {
	r.timeout = d
	return r.MockExecutor.Run(name, args...)
}

func TestEnableLoginTimeoutCoversRestartAndConfirmation(t *testing.T) {
	rec := &timeoutRecorder{MockExecutor: executor.NewMockExecutor()}
	EnableLogin(rec, "install", nolog())
	if rec.defaultRun {
		t.Fatal("EnableLogin used the executor default timeout (30 s): killed during the nftband restart + confirmation")
	}
	floor := 30*time.Second + 90*time.Second + 30*time.Second // stop + notify start + IPC confirmation loop
	if rec.timeout < floor {
		t.Errorf("login enable timeout = %s, want >= %s", rec.timeout, floor)
	}
}
