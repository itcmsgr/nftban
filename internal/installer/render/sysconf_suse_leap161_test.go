// =============================================================================
// NFTBan - System nftables include on openSUSE (file absent at the unit's path)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-11-29"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// meta:name="render-sysconf-suse-test"
// meta:description="openSUSE: the absent /etc/nftables/rules/main.nft is created holding exactly the fenced include; other absent paths are still skipped"
// meta:inventory.files="internal/installer/render/sysconf_suse_leap161_test.go"
// =============================================================================
package render

import (
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
)

func TestIntegrateSystemConf_SUSEPathAbsent_CreatesFencedInclude(t *testing.T) {
	m := executor.NewMockExecutor()
	p := detect.SUSENftConfPath
	if err := IntegrateSystemConf(m, p, IncludeDependencyBootProjection, true, newTestLogger()); err != nil {
		t.Fatalf("IntegrateSystemConf: %v", err)
	}
	if !m.Dirs["/etc/nftables/rules"] {
		t.Error("expected /etc/nftables/rules to be created")
	}
	got, ok := m.WrittenFiles[p]
	if !ok {
		t.Fatalf("expected %s to be written", p)
	}
	if string(got) != fencedBlock() {
		t.Errorf("content = %q, want exactly the fenced block %q", got, fencedBlock())
	}
	// Idempotent: a second run is a no-op on the now-canonical file.
	delete(m.WrittenFiles, p)
	if err := IntegrateSystemConf(m, p, IncludeDependencyBootProjection, true, newTestLogger()); err != nil {
		t.Fatal(err)
	}
	if _, again := m.WrittenFiles[p]; again {
		t.Error("second run rewrote an already-canonical file")
	}
}

func TestIntegrateSystemConf_SUSEPathAbsent_RefusedWithoutProjection(t *testing.T) {
	m := executor.NewMockExecutor()
	if err := IntegrateSystemConf(m, detect.SUSENftConfPath, IncludeDependencyBootProjection, false, newTestLogger()); err == nil {
		t.Error("expected the pre-mutation gate to refuse without an established boot projection")
	}
	if len(m.WrittenFiles) != 0 || len(m.Dirs) != 0 {
		t.Errorf("refused call mutated state: files=%v dirs=%v", m.WrittenFiles, m.Dirs)
	}
}

func TestIntegrateSystemConf_NonSUSEPathAbsent_StillSkipped(t *testing.T) {
	m := executor.NewMockExecutor()
	if err := IntegrateSystemConf(m, "/etc/nftables.conf", IncludeDependencyBootProjection, true, newTestLogger()); err != nil {
		t.Fatal(err)
	}
	if len(m.WrittenFiles) != 0 || len(m.Dirs) != 0 {
		t.Errorf("absent /etc/nftables.conf must stay a skip: files=%v dirs=%v", m.WrittenFiles, m.Dirs)
	}
}
