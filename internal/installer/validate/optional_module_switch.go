// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="optional_module_switch.go"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.239.2 (owner 2026-12-05): read the NFTBan configuration switch of an OPTIONAL module (DNS Tunnel, RBL) for a failed unit, so the installer can tell an old failure of a module that is switched off (INFO) from one that matters. Read-only; the timer state is never used as the switch."
package validate

import (
	"bufio"
	"os"
	"path/filepath"
	"strings"

	"github.com/itcmsgr/nftban/internal/util"
)

// optionalModuleSwitchConfigRoot is the NFTBan configuration directory (a variable for tests).
var optionalModuleSwitchConfigRoot = "/etc/nftban"

type optionalModuleSwitch struct {
	dir     string // conf.d/<dir>/main.conf (+ main.conf.local)
	key     string
	central bool // nftban.conf.local is read last (the RBL rule, lib/module_authority.sh)
}

// optionalModuleSwitches maps a unit stem to its module switch. Only modules that have their own
// switch, written by `nftban <module> enable|disable`, are listed:
//   - nftban-tunnel: NFTBAN_TUNNEL_ENABLED, conf.d/tunnel/main.conf < main.conf.local
//     (cli/cmd_tunnel.sh writes main.conf.local; shipped "NO")
//   - nftban-rbl-check: NFTBAN_RBL_ENABLED, conf.d/rbl/main.conf < main.conf.local <
//     nftban.conf.local (lib/module_authority.sh _nftban_module_central_wins rbl; shipped "NO")
var optionalModuleSwitches = map[string]optionalModuleSwitch{
	"nftban-tunnel":    {dir: "tunnel", key: "NFTBAN_TUNNEL_ENABLED"},
	"nftban-rbl-check": {dir: "rbl", key: "NFTBAN_RBL_ENABLED", central: true},
}

// optionalModuleSwitchState returns the switch key and its resolved value for unit. known is
// false when the unit has no switch, a file that exists cannot be read, or the value is not a
// recognised boolean (util.ModuleSwitchValue): the caller then changes nothing.
func optionalModuleSwitchState(unit string) (key string, on, known bool) {
	stem := strings.TrimSuffix(unit, ".service")
	sw, ok := optionalModuleSwitches[stem]
	if !ok || stem == unit {
		return "", false, false
	}
	files := []string{
		filepath.Join(optionalModuleSwitchConfigRoot, "conf.d", sw.dir, "main.conf"),
		filepath.Join(optionalModuleSwitchConfigRoot, "conf.d", sw.dir, "main.conf.local"),
	}
	if sw.central {
		files = append(files, filepath.Join(optionalModuleSwitchConfigRoot, "nftban.conf.local"))
	}
	val := ""
	for _, f := range files {
		v, found, err := lastShellValue(f, sw.key)
		if err != nil {
			return sw.key, false, false
		}
		if found {
			val = v
		}
	}
	on, valid := util.ModuleSwitchValue(val)
	if !valid {
		return sw.key, false, false
	}
	return sw.key, on, true
}

// lastShellValue returns the last KEY=value in a shell-style config file (comments skipped,
// surrounding quotes removed). A missing file is ("", false, nil); an unreadable one is an error.
func lastShellValue(path, key string) (string, bool, error) {
	fh, err := os.Open(filepath.Clean(path)) // #nosec G304 -- fixed NFTBan configuration paths (optionalModuleSwitches)
	if err != nil {
		if os.IsNotExist(err) {
			return "", false, nil
		}
		return "", false, err
	}
	defer fh.Close()
	val, found := "", false
	sc := bufio.NewScanner(fh)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok || strings.TrimSpace(k) != key {
			continue
		}
		v = strings.TrimSpace(v)
		v = strings.Trim(v, `"'`)
		val, found = v, true
	}
	if err := sc.Err(); err != nil {
		return "", false, err
	}
	return val, found, nil
}
