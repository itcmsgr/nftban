// =============================================================================
// NFTBan v1.242 — CSF that is installed, stopped and disabled is no conflict
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="validator-csf-conflict-installed-v1242-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="Drives the real DetectCSFConflict with units and files of the test: an executable binary or a configuration alone is no conflict; an active or enabled unit is, and so is a cron file with an executable binary, which is then named; a systemd that does not answer stays UNKNOWN. No host access."
// meta:inventory.files="internal/validator/csf_conflict.go"
// meta:inventory.privileges="none"
// =============================================================================
package validator

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestCSFInstalledV1242(t *testing.T) {
	type unit struct{ active, enabled string } // active: running, stopped or error
	off := unit{"stopped", "disabled"}
	cases := []struct {
		name     string
		csf, lfd unit
		files    string // of: bin noexec conf cron lfdcron
		want     CSFConflictState
		says     string
	}{
		{"nothing installed", unit{"stopped", ""}, unit{"stopped", ""}, "", CSFNotObserved, ""},
		{"stopped and disabled, binary", off, off, "bin", CSFNotObserved, ""},
		{"stopped and disabled, binary and configuration", off, off, "bin conf", CSFNotObserved, ""},
		{"masked, binary and configuration", unit{"stopped", "masked"}, unit{"stopped", "masked"}, "bin conf", CSFNotObserved, ""},
		{"csf active", unit{"running", "disabled"}, off, "bin conf", CSFPresent, "csf.service active"},
		{"lfd active", off, unit{"running", "disabled"}, "bin", CSFPresent, "lfd.service active"},
		{"csf stopped but enabled", unit{"stopped", "enabled"}, off, "bin", CSFPresent, "csf.service enabled"},
		{"lfd enabled, no binary", off, unit{"stopped", "enabled"}, "", CSFPresent, "lfd.service enabled"},
		{"csf cron file and binary", off, off, "bin conf cron", CSFPresent, "/csf-cron"},
		{"lfd cron file and binary", off, off, "bin lfdcron", CSFPresent, "/lfd-cron"},
		{"cron file, binary not executable", off, off, "noexec conf cron", CSFNotObserved, ""},
		{"cron file without binary", off, off, "conf cron", CSFNotObserved, ""},
		{"systemd does not answer", unit{"error", ""}, unit{"error", ""}, "", CSFUnknown, "systemd not queryable"},
		{"systemd does not answer, binary", unit{"error", ""}, unit{"error", ""}, "bin conf", CSFUnknown, "systemd not queryable"},
	}
	b, c, r := csfBinaries, csfConfigs, csfCrons
	uc, ue := csfUnitCheck, csfUnitEnabled
	defer func() { csfBinaries, csfConfigs, csfCrons, csfUnitCheck, csfUnitEnabled = b, c, r, uc, ue }()
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			d := t.TempDir()
			csfBinaries = []string{filepath.Join(d, "csf"), filepath.Join(d, "lfd")}
			csfConfigs = []string{filepath.Join(d, "csf.conf")}
			csfCrons = []string{filepath.Join(d, "csf-cron"), filepath.Join(d, "lfd-cron")}
			for _, f := range strings.Fields(tc.files) {
				name, mode := map[string]string{"bin": "csf", "noexec": "csf", "conf": "csf.conf", "cron": "csf-cron", "lfdcron": "lfd-cron"}[f], os.FileMode(0o600)
				if f == "bin" {
					mode = 0o700
				}
				if err := os.WriteFile(filepath.Join(d, name), []byte("x"), mode); err != nil {
					t.Fatal(err)
				}
			}
			pick := func(u string) unit {
				if u == "lfd.service" {
					return tc.lfd
				}
				return tc.csf
			}
			csfUnitCheck = func(u string) (RuntimeState, string) {
				switch pick(u).active {
				case "running":
					return RuntimeRunning, "active"
				case "error":
					return RuntimeError, "no answer"
				}
				return RuntimeStopped, "inactive"
			}
			csfUnitEnabled = func(u string) (string, bool) { return pick(u).enabled, pick(u).enabled != "" }

			res := DetectCSFConflict()
			f := csfConflictFinding(res)
			if res.State != tc.want {
				t.Fatalf("state %s, want %s (%v)", res.State, tc.want, res.Evidence)
			}
			if tc.want == CSFNotObserved {
				if f != nil {
					t.Fatalf("no conflict must give no finding, got %+v", f)
				}
				return
			}
			if !hasErrorFinding(f) || !strings.Contains(f.Message, tc.says) {
				t.Fatalf("finding %+v does not say %q", f, tc.says)
			}
			if tc.want == CSFPresent && strings.Contains(f.Message, "executable") {
				t.Errorf("the binary alone is given as a reason: %s", f.Message)
			}
		})
	}
}
