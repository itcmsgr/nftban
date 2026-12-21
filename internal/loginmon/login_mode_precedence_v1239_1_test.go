// =============================================================================
// NFTBan v1.239.1 - LOGIN_MODE precedence: daemon side of the shared fixture table
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_login_mode_precedence_v1239_1_test"
// meta:type="test"
// meta:version="1.239.1"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="v1.239.1 §3d(d) (BUG-LOGIN-MODE-CLI-READERS-IGNORE-CENTRAL-OVERRIDE). `nftban config set login LOGIN_MODE=…` writes the central nftban.conf.local, which LoginMon applies, while `nftban modes` and `nftban login status` read conf.d/login/main.conf(.local) only. The shell reader (lib/module_authority.sh nftban_login_mode_resolve) now reads loginmonConfigFiles in the same order. This test replays testdata/login_mode_precedence.tsv through the daemon's own parsing (loginmonConfigFiles + parseShellConfig, exactly as loadConfig does) and detectMode without Suricata; the shell test tests/login_mode_central_override_v1239_1_test.sh replays the SAME table through the shell reader, so the two cannot drift. v1.241 row 1127 (LOGIN_MODE deprecated): the shell reader no longer feeds `nftban modes` or `nftban login status` (they show nftband's input_sources); its remaining consumers are the legacy `nftban login run` and the config validate key scope, and this table still pins it to the daemon's parsing. Hermetic: temp dir fixtures, no root, no daemon, no traffic or firewall change."
// meta:inventory.files="internal/loginmon/module.go,internal/loginmon/testdata/login_mode_precedence.tsv"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package loginmon

import (
	"bufio"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

type loginModeFixture struct {
	name     string
	files    [5]string // main.conf, scorer.conf, main.conf.local, scorer.conf.local, nftban.conf.local ("-" = absent)
	wantMode string
	wantEff  Mode
}

func readLoginModeFixtures(t *testing.T) []loginModeFixture {
	t.Helper()
	f, err := os.Open(filepath.Join("testdata", "login_mode_precedence.tsv"))
	if err != nil {
		t.Fatalf("open fixtures: %v", err)
	}
	defer f.Close()
	var out []loginModeFixture
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := sc.Text()
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		c := strings.Split(line, "\t")
		if len(c) != 8 {
			t.Fatalf("fixture row has %d fields, want 8: %q", len(c), line)
		}
		fx := loginModeFixture{name: c[0], wantMode: c[6], wantEff: Mode(c[7])}
		copy(fx.files[:], c[1:6])
		if fx.wantMode == "<empty>" {
			fx.wantMode = ""
		}
		out = append(out, fx)
	}
	if err := sc.Err(); err != nil {
		t.Fatalf("read fixtures: %v", err)
	}
	if len(out) < 10 {
		t.Fatalf("only %d fixture rows read", len(out))
	}
	return out
}

// The file order is the contract the shell reader copies.
func TestLoginmonConfigFiles_Order(t *testing.T) {
	got := loginmonConfigFiles("/c/conf.d/login", "/c")
	want := []string{"/c/conf.d/login/main.conf", "/c/conf.d/login/scorer.conf",
		"/c/conf.d/login/main.conf.local", "/c/conf.d/login/scorer.conf.local", "/c/nftban.conf.local"}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("loginmonConfigFiles = %v, want %v", got, want)
	}
}

func TestLoginModePrecedence_SharedFixtures(t *testing.T) {
	for _, fx := range readLoginModeFixtures(t) {
		t.Run(fx.name, func(t *testing.T) {
			root := t.TempDir()
			loginDir := filepath.Join(root, "conf.d", "login")
			if err := os.MkdirAll(loginDir, 0o755); err != nil {
				t.Fatal(err)
			}
			paths := loginmonConfigFiles(loginDir, root)
			for i, content := range fx.files {
				if content == "-" {
					continue
				}
				body := strings.ReplaceAll(content, `\n`, "\n") + "\n"
				if err := os.WriteFile(paths[i], []byte(body), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			m := New()
			// Exactly loadConfig's loop (loadConfig itself resolves paths from the installed tree).
			for _, p := range paths {
				if data, err := os.ReadFile(p); err == nil {
					m.parseShellConfig(string(data))
				}
			}
			if string(m.mode) != fx.wantMode {
				t.Fatalf("configured mode = %q, want %q", m.mode, fx.wantMode)
			}
			m.suricataAvail = false
			if got := m.detectMode(); got != fx.wantEff {
				t.Fatalf("detectMode (no Suricata) = %q, want %q", got, fx.wantEff)
			}
		})
	}
}
