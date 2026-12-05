// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="preexisting_module_off_v1239_2_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-05"
// meta:description="v1.239.2 (owner 2026-12-05, v1.239.1 RC lab2 nftban-tunnel.service): a unit of an OPTIONAL module switched off in NFTBan configuration that was already failed before the install window is INFO_PREEXISTING_MODULE_OFF and does not fail failed_units_postinstall_ok. Stays fatal: module switched on, switch unknown, failure inside the window, failure time unknown, a unit without a module switch. optionalModuleSwitchState reads a temp config dir (shipped NO, .local YES, central RBL override, invalid value, unreadable file). In-memory classifier inputs + temp files; no host, no systemd."
// meta:input="ValidateInstalledSystemdPayload with scripted findings; temp config tree"
// meta:output="t.Error on a wrong bucket or switch value"
// meta:depends="testing"
package validate

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestPreexistingFailure_ModuleOff_IsInfoNotFatal_v1239_2(t *testing.T) {
	start := time.Date(2026, 12, 5, 1, 30, 0, 0, time.UTC)
	before := start.Add(-48 * time.Hour)
	after := start.Add(time.Minute)
	type tc struct {
		name               string
		unit               string
		failTime           time.Time
		timeKnown, swKnown bool
		swOn               bool
		wantInfo           bool
	}
	cases := []tc{
		{"lab2 case: tunnel off, failed before the upgrade → INFO", "nftban-tunnel.service", before, true, true, false, true},
		{"module switched ON → unchanged (fatal)", "nftban-tunnel.service", before, true, true, true, false},
		{"switch unknown → unchanged (fatal)", "nftban-tunnel.service", before, true, false, false, false},
		{"failed inside this upgrade window → unchanged (fatal)", "nftban-tunnel.service", after, true, true, false, false},
		{"failure time unknown → unchanged (fatal)", "nftban-tunnel.service", time.Time{}, false, true, false, false},
		{"no module switch (protection unit) → unchanged (fatal)", "nftband.service", before, true, false, false, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			res := ValidateInstalledSystemdPayload(SystemdPayloadInputs{
				PathExists:              pathSet(),
				Inventory:               inv(),
				InstallWindowStart:      start,
				InstallWindowStartKnown: true,
				FailedNftbanUnits: []FailedUnitFinding{{
					Unit: c.unit, Active: "failed", Sub: "failed", Detail: "exit-code",
					FailureTime: c.failTime, FailureTimeKnown: c.timeKnown,
					ModuleSwitchKey: "NFTBAN_TUNNEL_ENABLED", ModuleSwitchKnown: c.swKnown, ModuleSwitchOn: c.swOn,
				}},
			})
			gotInfo := len(res.FailedUnitsPreExistingModuleOff) == 1
			if gotInfo != c.wantInfo {
				t.Fatalf("INFO bucket = %v, want %v (FailedUnits=%v)", gotInfo, c.wantInfo, res.FailedUnits)
			}
			if c.wantInfo {
				if !res.FailedUnitsOK() {
					t.Errorf("INFO unit must not fail failed_units_postinstall_ok: %v", res.FailedUnits)
				}
				e := res.FailedUnitsPreExistingModuleOff[0]
				if e.Classification != "INFO_PREEXISTING_MODULE_OFF" || e.ModuleSwitchKey != "NFTBAN_TUNNEL_ENABLED" {
					t.Errorf("entry = %+v", e)
				}
			} else if res.FailedUnitsOK() {
				t.Errorf("expected the unit to stay fatal, FailedUnitsOK()=true")
			}
		})
	}
}

func TestOptionalModuleSwitchState_ReadsNftbanConfig_v1239_2(t *testing.T) {
	root := t.TempDir()
	orig := optionalModuleSwitchConfigRoot
	optionalModuleSwitchConfigRoot = root
	defer func() { optionalModuleSwitchConfigRoot = orig }()
	write := func(rel, body string) {
		p := filepath.Join(root, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	check := func(label, unit string, wantOn, wantKnown bool) {
		t.Helper()
		_, on, known := optionalModuleSwitchState(unit)
		if on != wantOn || known != wantKnown {
			t.Errorf("%s: on=%v known=%v, want on=%v known=%v", label, on, known, wantOn, wantKnown)
		}
	}

	write("conf.d/tunnel/main.conf", "# shipped\nNFTBAN_TUNNEL_ENABLED=\"NO\"\n")
	check("shipped NO", "nftban-tunnel.service", false, true)
	write("conf.d/tunnel/main.conf.local", "NFTBAN_TUNNEL_ENABLED=\"YES\"\n")
	check("main.conf.local YES wins", "nftban-tunnel.service", true, true)
	write("conf.d/tunnel/main.conf.local", "NFTBAN_TUNNEL_ENABLED=\"maybe\"\n")
	check("invalid value → unknown", "nftban-tunnel.service", false, false)

	write("conf.d/rbl/main.conf", "NFTBAN_RBL_ENABLED=\"NO\"\n")
	check("rbl shipped NO", "nftban-rbl-check.service", false, true)
	write("nftban.conf.local", "NFTBAN_RBL_ENABLED=\"true\"\n")
	check("rbl central override ON", "nftban-rbl-check.service", true, true)

	check("unit without a switch", "nftband.service", false, false)
	check("timer unit is never a switch", "nftban-tunnel.timer", false, false)

	if os.Geteuid() != 0 { // root reads a 0000 file; the unreadable case needs a normal user
		write("conf.d/tunnel/main.conf.local", "NFTBAN_TUNNEL_ENABLED=\"NO\"\n")
		if err := os.Chmod(filepath.Join(root, "conf.d/tunnel/main.conf.local"), 0o000); err != nil {
			t.Fatal(err)
		}
		check("unreadable file → unknown", "nftban-tunnel.service", false, false)
	}
}
