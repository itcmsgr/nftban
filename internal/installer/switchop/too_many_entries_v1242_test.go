// =============================================================================
// NFTBan v1.242 - too-many-entries-v1242-test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="too-many-entries-v1242-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-27"
// meta:description="A rebuild that refuses the load for its number of entries gives the installer a reason with the number, the limit and what helps; every other error text keeps the present reason"
// meta:inventory.files="internal/installer/switchop/rebuild.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package switchop

import (
	"context"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

func TestTooManyEntries_V1242(t *testing.T) {
	refusal := "ERROR: ruleset content not rendered (rc=3): refused before any change: ruleset content exceeds the supported transaction size: 412345 entries, limit 300000 (existing ruleset untouched)"
	for _, tc := range []struct {
		name, stderr string
		many         bool
	}{
		{"number of entries", refusal, true},
		{"memory", "refused before any change: 412345 elements need ~1500 MB free memory, 900 MB available", false},
		{"other error", "aborted", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			mock := executor.NewMockExecutor()
			mock.StrictUnregistered = true
			redirectResultDir(t)
			mock.RunHook = func(_ string, args []string) (executor.Result, bool) {
				if argOf(args, "--result-file") == "" {
					return executor.Result{}, false
				}
				writeWitness(t, args)
				return executor.Result{ExitCode: 1, Stderr: tc.stderr}, true
			}
			_, err := Rebuild(context.Background(), mock, newTestLogger())
			if err == nil {
				t.Fatal("a refused rebuild must stay an error")
			}
			got := err.Error()
			for _, want := range []string{"412345, the limit is 300000", "The old rules stay active", "Do not restart the server first", "NFTBAN_RULESET_MAX_ELEMENTS=<number above 412345>"} {
				if strings.Contains(got, want) != tc.many {
					t.Errorf("%q in the reason = %v, want %v: %s", want, !tc.many, tc.many, got)
				}
			}
			if strings.Contains(got, "no usable result contract") == tc.many {
				t.Errorf("reason: %s", got)
			}
			if strings.Contains(got, "--repair") || strings.Contains(got, "\n") {
				t.Errorf("names a repair that is refused again, or is not one line: %s", got)
			}
		})
	}
}
