// =============================================================================
// NFTBan v1.241 - Source install SELinux relabel test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="source_relabel_v1241_test"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="A source install relabels the staged files; a package install and a host without SELinux do not"
// meta:inventory.files="cmd/nftban-installer/source_relabel_v1241_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package main

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/authority"
	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/state"
)

// A source install relabels the staged files; a package install and a host without SELinux do not.
func TestPhasePrepare_SourceRelabelsStagedFiles(t *testing.T) {
	for _, c := range []struct {
		name            string
		source, selinux bool
		want            int
	}{{"source, SELinux on", true, true, 1}, {"source, SELinux off", true, false, 0}, {"package", false, true, 0}} {
		m := lmMock(lmNormal)
		for _, x := range []string{"jq", "curl", "socat", "bc", "gawk", "getfacl", "tar"} {
			m.ExistingCommands[x] = true
		}
		if !c.selinux {
			m.RunResults["selinuxenabled:"] = executor.Result{ExitCode: 1}
		}
		src := t.TempDir()
		if err := os.MkdirAll(filepath.Join(src, "bin"), 0o750); err != nil {
			t.Fatal(err)
		}
		m.Dirs[src] = true
		sf, log := lmState(t, state.StateDetectComplete)
		globalPhaseData = phaseData{sshPort: 22, sshPorts: []int{22}, decision: authority.Fresh, source: c.source, sourceDir: src,
			distro: &detect.DistroInfo{NftConfPath: lmDistroConf}}
		_ = phasePrepare(context.Background(), m, sf, log)
		got := 0
		for _, k := range m.Commands {
			if k.Name == "restorecon" {
				got++
			}
		}
		if got != c.want {
			t.Errorf("%s: restorecon ran %d times, want %d (state %s %s)", c.name, got, c.want, sf.State, sf.FailureReason)
		}
	}
}
