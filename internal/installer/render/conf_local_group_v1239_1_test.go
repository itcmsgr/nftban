// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package render

// v1.239.1 B1 (v1.239.0 RC R2): the installer rewrites nftban.conf.local on every install and
// upgrade (Prepare phase → PersistSSHPort → updateConfLocal → WriteFileAtomic = temp + rename).
// The renamed file was root:root 0640, so the User=nftban BotScan scanner could not read it
// ("BotScan enforcement paused"). REAL CHAIN, root on a lab host: RealExecutor writes a temp
// copy of the file → stat is root:nftban 0640 (fhs-spec /etc/nftban "*.local") → BotScan's
// resolver (module_authority.sh) run AS nftban reads the operator's mode, state "valid".
// Skipped (not failed) without root or without the nftban user/group.

import (
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

func TestUpdateConfLocalKeepsNftbanGroupRealChain(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("needs root (chown + runuser): ROOT_LAB proof")
	}
	grp, err := user.LookupGroup("nftban")
	if err != nil {
		t.Skip("group nftban missing")
	}
	if _, err := user.Lookup("nftban"); err != nil {
		t.Skip("user nftban missing")
	}
	if _, err := exec.LookPath("runuser"); err != nil {
		t.Skip("runuser missing")
	}
	gid, _ := strconv.Atoi(grp.Gid)

	ma, err := os.ReadFile(filepath.Join("..", "..", "..", "cli", "lib", "nftban", "lib", "module_authority.sh"))
	if err != nil {
		t.Fatalf("read module_authority.sh: %v", err)
	}

	for _, tc := range []struct {
		name string
		seed bool
	}{{"update existing file (rename :220)", true}, {"create missing file (:196)", false}} {
		t.Run(tc.name, func(t *testing.T) {
			// Not t.TempDir(): its parent is 0700, so nftban could not traverse to the file.
			work, err := os.MkdirTemp("/tmp", "nftban-b1-go.")
			must(t, err)
			t.Cleanup(func() { _ = os.RemoveAll(work) })
			must(t, os.Chmod(work, 0o755))
			lib := filepath.Join(work, "module_authority.sh")
			must(t, os.WriteFile(lib, ma, 0o644))
			cfg := filepath.Join(work, "etc")
			bs := filepath.Join(cfg, "conf.d", "botscan")
			must(t, os.MkdirAll(bs, 0o750))
			for _, d := range []string{cfg, filepath.Join(cfg, "conf.d"), bs} {
				must(t, os.Chown(d, 0, gid))
				must(t, os.Chmod(d, 0o750))
			}
			mc := filepath.Join(bs, "main.conf")
			must(t, os.WriteFile(mc, []byte("BOTSCAN_ACTION_MODE=\"both\"\n"), 0o640))
			must(t, os.Chown(mc, 0, gid))

			old := confLocal
			confLocal = filepath.Join(cfg, "nftban.conf.local")
			defer func() { confLocal = old }()
			wantMode := "both"
			if tc.seed {
				must(t, os.WriteFile(confLocal, []byte("# operator\nBOTSCAN_ACTION_MODE=\"alert\"\nSSH_PORT=22\n"), 0o640))
				must(t, os.Chown(confLocal, 0, gid))
				wantMode = "alert"
			}

			updateConfLocal(&executor.RealExecutor{}, "SSH_PORT", "2222", newTestLogger())

			fi, err := os.Stat(confLocal)
			if err != nil {
				t.Fatalf("stat: %v", err)
			}
			st := fi.Sys().(*syscall.Stat_t)
			if st.Uid != 0 || int(st.Gid) != gid || fi.Mode().Perm() != 0o640 {
				t.Fatalf("stat = uid %d gid %d mode %o; want root:nftban(%d) 0640", st.Uid, st.Gid, fi.Mode().Perm(), gid)
			}
			// Next real step: the scanner's resolver, run as nftban.
			out, err := exec.Command("runuser", "-u", "nftban", "--", "env", "NFTBAN_CONFIG_DIR="+cfg,
				"bash", "-c", "source '"+lib+"' >/dev/null 2>&1; nftban_botscan_action_mode_resolve").Output()
			if err != nil {
				t.Fatalf("resolver as nftban: %v", err)
			}
			f := strings.Split(strings.TrimSpace(string(out)), "\t")
			if len(f) != 4 || f[0] != wantMode || f[3] != "valid" {
				t.Fatalf("resolver as nftban = %q; want mode %s (never paused/unreadable)", out, wantMode)
			}
		})
	}
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}
