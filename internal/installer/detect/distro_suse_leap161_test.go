// =============================================================================
// NFTBan - Installer Distro Detection: openSUSE Leap 16.1 (Leap qualification)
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
// meta:name="installer-detect-distro-suse-test"
// meta:description="openSUSE/SLES are recognised (ID prefix or ID_LIKE suse) and get the nftables path their nftables.service loads"
// meta:inventory.files="internal/installer/detect/distro_suse_leap161_test.go"
// =============================================================================
package detect

import (
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

// os-release as shipped by openSUSE Leap 16.1 (Minimal-VM Build3.29), trimmed.
const leap161OSRelease = `NAME="openSUSE Leap"
VERSION="16.1"
ID="opensuse-leap"
ID_LIKE="suse opensuse"
VERSION_ID="16.1"
PRETTY_NAME="openSUSE Leap 16.1"
`

func TestDetectDistro_OpenSUSELeap161(t *testing.T) {
	mock := executor.NewMockExecutor()
	mock.Files["/etc/os-release"] = []byte(leap161OSRelease)

	info, err := DetectDistro(mock, newTestLogger())
	if err != nil {
		t.Fatalf("DetectDistro: %v", err)
	}
	if info.ID != "opensuse-leap" || info.VersionID != "16.1" {
		t.Errorf("ID/VersionID = %s/%s, want opensuse-leap/16.1", info.ID, info.VersionID)
	}
	if info.IDLike != "suse opensuse" {
		t.Errorf("IDLike = %q, want %q", info.IDLike, "suse opensuse")
	}
	if !info.IsSUSE() {
		t.Error("IsSUSE() = false for openSUSE Leap 16.1")
	}
	if info.NftConfPath != SUSENftConfPath {
		t.Errorf("NftConfPath = %s, want %s (the file Leap's nftables.service loads)", info.NftConfPath, SUSENftConfPath)
	}
}

func TestIsSUSE_Table(t *testing.T) {
	cases := []struct {
		id, like string
		want     bool
	}{
		{"opensuse-leap", "suse opensuse", true},
		{"opensuse-tumbleweed", "opensuse suse", true},
		{"sles", "suse", true},
		{"sle-micro", "suse", true}, // ID_LIKE carries it
		{"rocky", "rhel centos fedora", false},
		{"almalinux", "rhel centos fedora", false},
		{"ubuntu", "debian", false},
		{"debian", "", false},
		{"", "", false},
	}
	for _, c := range cases {
		if got := isSUSE(c.id, c.like); got != c.want {
			t.Errorf("isSUSE(%q,%q) = %v, want %v", c.id, c.like, got, c.want)
		}
	}
	var nilInfo *DistroInfo
	if nilInfo.IsSUSE() {
		t.Error("nil DistroInfo must not be SUSE")
	}
}

// EL and Debian paths are unchanged by the SUSE branch.
func TestDetectDistro_NonSUSEPathsUnchanged(t *testing.T) {
	mock := executor.NewMockExecutor()
	mock.Files["/etc/os-release"] = []byte("ID=\"rocky\"\nID_LIKE=\"rhel centos fedora\"\nVERSION_ID=\"10.1\"\n")
	mock.Files["/etc/sysconfig/nftables.conf"] = []byte("# nftables\n")
	info, err := DetectDistro(mock, newTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	if info.IsSUSE() || info.NftConfPath != "/etc/sysconfig/nftables.conf" {
		t.Errorf("rocky: IsSUSE=%v NftConfPath=%s", info.IsSUSE(), info.NftConfPath)
	}
	mock2 := executor.NewMockExecutor()
	mock2.Files["/etc/os-release"] = []byte("ID=debian\nVERSION_ID=\"13\"\n")
	info2, err := DetectDistro(mock2, newTestLogger())
	if err != nil {
		t.Fatal(err)
	}
	if info2.IsSUSE() || info2.NftConfPath != "/etc/nftables.conf" {
		t.Errorf("debian: IsSUSE=%v NftConfPath=%s", info2.IsSUSE(), info2.NftConfPath)
	}
}
