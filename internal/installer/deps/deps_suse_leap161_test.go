// =============================================================================
// NFTBan - Installer Dependency Auto-Install: openSUSE uses zypper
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
// meta:name="installer-deps-suse-test"
// meta:description="On openSUSE/SLES missing dependencies are installed with zypper --non-interactive, never dnf/yum/apt-get"
// meta:inventory.files="internal/installer/deps/deps_suse_leap161_test.go"
// =============================================================================
package deps

import (
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
)

func TestInstallMissing_SUSE_CallsZypper(t *testing.T) {
	mock := executor.NewMockExecutor()
	for _, d := range requiredDeps {
		if d.cmd != "socat" {
			mock.ExistingCommands[d.cmd] = true
		}
	}
	mock.ExistingCommands["zypper"] = true
	mock.ExistingCommands["dnf"] = true // even if present, SUSE must use zypper

	distro := &detect.DistroInfo{ID: "opensuse-leap", IDLike: "suse opensuse", VersionID: "16.1"}
	_ = InstallMissing(mock, distro, newTestLogger())

	found := false
	for _, cmd := range mock.Commands {
		switch cmd.Name {
		case "zypper":
			if len(cmd.Args) >= 2 && cmd.Args[0] == "--non-interactive" && cmd.Args[1] == "install" {
				found = true
				if !strings.Contains(strings.Join(cmd.Args, " "), "socat") {
					t.Errorf("expected socat in zypper args, got %v", cmd.Args)
				}
			}
		case "dnf", "yum", "apt-get":
			t.Errorf("SUSE host must not call %s (args %v)", cmd.Name, cmd.Args)
		}
	}
	if !found {
		t.Error("expected zypper --non-interactive install on openSUSE Leap")
	}
}

func TestInstallMissing_SUSE_NoZypperIsCriticalMissing(t *testing.T) {
	mock := executor.NewMockExecutor()
	for _, d := range requiredDeps {
		if d.cmd != "jq" {
			mock.ExistingCommands[d.cmd] = true
		}
	}
	distro := &detect.DistroInfo{ID: "opensuse-leap", IDLike: "suse opensuse"}
	if err := InstallMissing(mock, distro, newTestLogger()); err == nil {
		t.Error("critical jq still missing without zypper: expected an error")
	}
}
