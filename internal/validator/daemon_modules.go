// =============================================================================
// NFTBan v1.242 - Module states as the running service reports them
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="daemon_modules"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-24"
// meta:description="Reads the existing modules IPC answer of nftband (LoginMon source states, BotGuard running) for the health evaluation"
// meta:inventory.files="internal/validator/daemon_modules.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units="nftband.service"
// meta:inventory.network="/run/nftban/nftband.sock (Unix)"
// meta:inventory.privileges="root"
//
// UPDATE-15: health read these states from the last 15 minutes of the journal. The service
// writes them once, at its start, so a finding disappeared after 15 minutes while the problem
// was still there. The service answers the "modules" call with the current state at any time;
// `nftban login status` uses the same call.
//
// A missing observation is not evidence of recovery: no answer, a timeout, an error or a
// malformed answer is a reason text here, and the callers report UNKNOWN with it.
// =============================================================================
package validator

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"time"

	"github.com/itcmsgr/nftban/pkg/ipc"
)

// daemonModulesTimeout is the bound the shell readers of the same call use
// (cli/lib/nftban/lib/module_authority.sh nftban_login_daemon_sources).
// A var, like the socket path, so the tests can use a fake service.
var (
	daemonModulesTimeout = 5 * time.Second
	daemonSocketPath     = ipc.DefaultSocketPath
)

// daemonModule is the part of internal/module.Status that health reads.
type daemonModule struct {
	Enabled bool  `json:"enabled"`
	Running *bool `json:"running"` // nil = the answer does not say it
	Extra   struct {
		InputSources map[string]string `json:"input_sources"`
		InputReasons map[string]string `json:"input_reasons"` // absent before v1.242
		// absent before v1.243 (internal/loginmon RoundcubeStatus)
		Roundcube *struct {
			State  string `json:"state"`
			Action string `json:"action"`
		} `json:"roundcube"`
		// PortScan (internal/portscan runHealth), absent before v1.242
		RunState    string `json:"run_state"`
		RunsFailed  int    `json:"runs_failed"`
		RunsRefused int    `json:"runs_bans_refused"`
		LastGoodRun string `json:"last_good_run"`
		RunError    string `json:"run_error"`
	} `json:"extra"`
}

// daemonAnswer is one modules answer, or why there is none.
type daemonAnswer struct {
	mods map[string]daemonModule
	why  string
}

// daemonModulesFunc returns the modules answer, or why there is none. Test seam.
var daemonModulesFunc = queryDaemonModules

// daemonModules asks the service. It connects only when the unit is running: nftband.socket
// would start a stopped service, and a health check must not do that.
func daemonModules(svcState ServiceState) (map[string]daemonModule, string) {
	if svcState.daemon != nil {
		return svcState.daemon.mods, svcState.daemon.why
	}
	if svcState.Nftband != RuntimeRunning {
		return nil, "nftband is not running"
	}
	return daemonModulesFunc()
}

func queryDaemonModules() (map[string]daemonModule, string) {
	c := ipc.NewClientWithSocket(daemonSocketPath)
	c.SetTimeout(daemonModulesTimeout)
	resp, err := c.Modules()
	if err != nil {
		var ne net.Error
		if errors.As(err, &ne) && ne.Timeout() {
			return nil, fmt.Sprintf("nftband did not answer within %s", daemonModulesTimeout)
		}
		if errors.Is(err, ipc.ErrNotDelivered) {
			return nil, "nftband could not be asked: " + err.Error()
		}
		return nil, "nftband gave no readable answer: " + err.Error()
	}
	if !resp.Success {
		return nil, "nftband refused the question: " + resp.Error
	}
	return parseDaemonModules(resp.Data)
}

// parseDaemonModules maps the data member (module name -> status). An answer without any
// module is malformed: nftband always registers its modules.
func parseDaemonModules(data any) (map[string]daemonModule, string) {
	raw, err := json.Marshal(data)
	if err != nil {
		return nil, "nftband gave a malformed answer"
	}
	var mods map[string]daemonModule
	if err := json.Unmarshal(raw, &mods); err != nil || len(mods) == 0 {
		return nil, "nftband gave a malformed answer"
	}
	return mods, ""
}
