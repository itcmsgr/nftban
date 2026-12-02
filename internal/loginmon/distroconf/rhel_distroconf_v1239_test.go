// =============================================================================
// NFTBan v1.239 - distroconf RHEL 9 / RHEL 10 profile resolution (RHEL-DISTRO-CONFIG)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_distroconf_rhel_v1239_test"
// meta:type="test"
// meta:version="1.239.0"
// meta:package="distroconf"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-11-30"
// meta:description="Fake os-release ID=rhel VERSION_ID=9.9/10.3 resolves to the shipped rhel-N.conf (not an error, not another distro's profile) and every section equals rocky-N.conf except [distro] id/name/version_codename"
// meta:inventory.files="rhel_distroconf_v1239_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="../../../etc/nftban/distros/rhel-9.conf,../../../etc/nftban/distros/rhel-10.conf,../../../etc/nftban/distros/rocky-9.conf,../../../etc/nftban/distros/rocky-10.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package distroconf

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func TestRHELOsReleaseResolvesToRHELProfile_v1239(t *testing.T) {
	cases := []struct {
		versionID string
		wantID    string
		rocky     string
	}{
		{"9.9", "rhel-9", "rocky-9.conf"},
		{"10.3", "rhel-10", "rocky-10.conf"},
	}
	for _, tc := range cases {
		t.Run(tc.versionID, func(t *testing.T) {
			osRel := filepath.Join(t.TempDir(), "os-release")
			body := "NAME=\"Red Hat Enterprise Linux\"\nID=\"rhel\"\nID_LIKE=\"fedora\"\nVERSION_ID=\"" + tc.versionID + "\"\n"
			if err := os.WriteFile(osRel, []byte(body), 0o600); err != nil {
				t.Fatalf("write fake os-release: %v", err)
			}
			id, err := detectDistro(osRel)
			if err != nil {
				t.Fatalf("detectDistro: %v", err)
			}
			if id != tc.wantID {
				t.Fatalf("detectDistro = %q, want %q", id, tc.wantID)
			}
			l, err := loadByID(realConfDir, id)
			if err != nil {
				t.Fatalf("loadByID(%q): %v (no RHEL profile shipped)", id, err)
			}
			if got := filepath.Base(l.ConfPath()); got != tc.wantID+".conf" {
				t.Fatalf("loaded %s, want %s.conf", got, tc.wantID)
			}
			if l.Family() != "rhel" {
				t.Errorf("family = %q, want rhel", l.Family())
			}
			if r := l.Resolve("auth_log"); r.Outcome != Resolved || r.Path != "/var/log/secure" {
				t.Errorf("Resolve(auth_log) = %+v, want Resolved /var/log/secure", r)
			}

			ref, err := LoadFromFile(filepath.Join(realConfDir, tc.rocky))
			if err != nil {
				t.Fatalf("load reference %s: %v", tc.rocky, err)
			}
			got := copyINI(l.ini)
			want := copyINI(ref.ini)
			for _, k := range []string{"id", "name", "version_codename"} {
				delete(got["distro"], k)
				delete(want["distro"], k)
			}
			// [tier] is metadata with no runtime reader; rhel-9 differs from rocky-9 there by design.
			delete(got, "tier")
			delete(want, "tier")
			if !reflect.DeepEqual(got, want) {
				t.Errorf("rhel profile diverges from %s outside [distro] id/name/version_codename and [tier]", tc.rocky)
			}
		})
	}
}

func copyINI(in iniFile) iniFile {
	out := make(iniFile, len(in))
	for s, kv := range in {
		m := make(map[string]string, len(kv))
		for k, v := range kv {
			m[k] = v
		}
		out[s] = m
	}
	return out
}
