// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package uninstall

// v1.241 BUG-NFTBAND-SOCKET-MASK: every unit the uninstall masks must have its mask symlink removed
// by Phase e.3, or the next install finds it masked. Temp dirs and the mock executor only; no
// systemctl, no firewall change.

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

// unitsMaskedByUninstall are the units Apply masks: step 2b (TableWriterUnits) and step 10.
func unitsMaskedByUninstall() []string {
	return append(append([]string{}, TableWriterUnits...), "nftband.service")
}

func TestMaskSweepCoversEveryUnitTheUninstallMasks(t *testing.T) {
	for _, u := range unitsMaskedByUninstall() {
		if !isNftbanArtifact(u) {
			t.Errorf("%s: masked by the uninstall but outside the nftban*/nftband* sweep prefix", u)
			continue
		}
		covered := false
		for _, g := range maskSweepGlobs {
			if ok, _ := filepath.Match(g, u); ok {
				covered = true
				break
			}
		}
		if !covered {
			t.Errorf("%s: masked by the uninstall but no maskSweepGlobs entry removes its mask (globs %v)", u, maskSweepGlobs)
		}
	}
}

// An uninstall cycle's masks (symlinks to /dev/null) are all removed, nftband.socket included;
// a non-nftban unit in the same directory is left alone.
func TestRemoveMaskSymlinksAtDest_LeavesNoNftbanSocketMask(t *testing.T) {
	dir := t.TempDir()
	for _, u := range append(unitsMaskedByUninstall(), "operator-app.socket") {
		if err := os.Symlink("/dev/null", filepath.Join(dir, u)); err != nil {
			t.Fatal(err)
		}
	}
	m := executor.NewMockExecutor()
	r := &RemovalResult{}
	removeMaskSymlinksAtDest(m, newTestLogger(), dir, r)

	rms := recordedRMs(m)
	for _, u := range unitsMaskedByUninstall() {
		if indexOf(rms, filepath.Join(dir, u)) < 0 {
			t.Errorf("mask of %s not removed; rm calls: %v", u, rms)
		}
	}
	if indexOf(rms, filepath.Join(dir, "operator-app.socket")) >= 0 {
		t.Errorf("a non-nftban unit was removed: %v", rms)
	}
}
