// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package executor

import (
	"os"
	"path/filepath"
	"testing"
)

// In a chroot 'systemctl is-active' prints nothing and exits 0 for every unit. That is no active unit:
// a new installation named six firewalls that were not there.
func TestServiceActiveNeedsAnAnswer(t *testing.T) {
	for _, c := range []struct {
		script string
		want   bool
	}{
		{"echo active; exit 0", true},
		{"echo reloading; exit 0", true},
		{"echo \"Running in chroot, ignoring command 'is-active'\" >&2; exit 0", false},
		{"echo inactive; exit 3", false},
		{"echo active; exit 1", false},
	} {
		dir := t.TempDir()
		if err := os.WriteFile(filepath.Join(dir, "systemctl"), []byte("#!/bin/sh\n"+c.script+"\n"), 0o755); err != nil { // #nosec G306 -- a command of this test must be executable
			t.Fatal(err)
		}
		t.Setenv("PATH", dir+":/usr/bin:/bin")
		if got := (&RealExecutor{}).ServiceActive("firewalld.service"); got != c.want {
			t.Errorf("%q: active = %v, want %v", c.script, got, c.want)
		}
	}
}
