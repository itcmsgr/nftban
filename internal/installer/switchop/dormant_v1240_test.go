// =============================================================================
// NFTBan v1.240 — dormant competing firewalls are backed up, then disabled and masked
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="switchop_dormant_v1240_test"
// meta:type="test"
// meta:description="BUG-INSTALL-ABORTS-ON-INSTALLED-BUT-INACTIVE-UFW: DisableDormant writes the conflicts --fix backup layout (conflicts_fix_<UTC>_install with MANIFEST, RESTORE, files/ via cp -a --parents) BEFORE it disables and masks the unit; without the backup location nothing is changed and the failure is reported; the summary lines name the unit and the backup."
// =============================================================================
package switchop

import (
	"errors"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/extfw"
)

var dormantUFW = []extfw.Dormant{{Name: extfw.NameUFW, Unit: "ufw.service", Paths: []string{"/etc/ufw", "/etc/default/ufw"}, Detail: "ufw installed, not active"}}

func TestDisableDormantBacksUpThenDisablesAndMasks(t *testing.T) {
	m := executor.NewMockExecutor()
	m.Dirs[ConflictsBackupBase] = true
	m.Dirs["/etc/ufw"] = true
	m.Files["/etc/default/ufw"] = []byte("IPV6=yes\n")
	m.ServicesEnabled["ufw.service"] = true
	backupFindHook(m, "root", "root", "600")
	now := time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)
	r := DisableDormant(m, dormantUFW, now, newTestLogger())
	dir := ConflictsBackupBase + "/conflicts_fix_20261207_120000_install"
	if r.BackupDir != dir || len(r.Disabled) != 1 || r.Disabled[0] != "ufw.service" || len(r.Failed) != 0 {
		t.Fatalf("result: %+v", r)
	}
	for _, c := range [][]string{
		{"cp", "-a", "--parents", "--", "/etc/ufw", dir + "/files/"},
		{"cp", "-a", "--parents", "--", "/etc/default/ufw", dir + "/files/"},
		{"systemctl", "disable", "ufw.service"},
		{"systemctl", "mask", "ufw.service"},
	} {
		if !m.CommandCalled(c...) {
			t.Fatalf("missing %v; commands: %+v", c, m.Commands)
		}
	}
	// v1.242: the parent directories exist before cp --parents runs (cp of coreutils 9.1, Debian 12)
	for _, d := range []string{dir + "/files/etc", dir + "/files/etc/default"} {
		if !m.Dirs[d] {
			t.Fatalf("not created before the copy: %s; dirs: %v", d, m.Dirs)
		}
	}
	// backup strictly before the unit change
	first := -1
	for i, c := range m.Commands {
		if c.Name == "systemctl" {
			first = i
			break
		}
	}
	for i, c := range m.Commands {
		if c.Name == "cp" && i > first {
			t.Fatalf("a copy ran after the unit change: %+v", m.Commands)
		}
	}
	man, rst := string(m.WrittenFiles[dir+"/MANIFEST"]), string(m.WrittenFiles[dir+"/RESTORE"])
	if !strings.Contains(man, "unit (ufw): ufw.service enabled=enabled") || !strings.Contains(man, "file (ufw): /etc/ufw") {
		t.Fatalf("MANIFEST: %q", man)
	}
	if !strings.Contains(rst, "systemctl unmask ufw.service") || !strings.Contains(rst, "systemctl enable ufw.service") ||
		!strings.Contains(rst, "cp -a "+dir+"/files/etc/ufw /etc/") {
		t.Fatalf("RESTORE: %q", rst)
	}
	l := strings.Join(r.Lines(), "\n")
	if !strings.Contains(l, "disabled and masked so it cannot start at boot: ufw.service") || !strings.Contains(l, dir+"/RESTORE") {
		t.Fatalf("summary: %q", l)
	}
}

func TestDisableDormantWithoutBackupChangesNothing(t *testing.T) {
	m := executor.NewMockExecutor() // no backup base
	r := DisableDormant(m, dormantUFW, time.Now(), newTestLogger())
	if r.BackupDir != "" || len(r.Disabled) != 0 || len(r.Failed) != 1 {
		t.Fatalf("result: %+v", r)
	}
	if m.CommandCalled("systemctl", "disable", "ufw.service") || m.CommandCalled("systemctl", "mask", "ufw.service") {
		t.Fatalf("unit changed without a backup: %+v", m.Commands)
	}
	if !strings.Contains(strings.Join(r.Lines(), "\n"), "NOT disabled: ufw.service") {
		t.Fatalf("summary: %q", r.Lines())
	}
	// a failed MANIFEST write also changes nothing
	m2 := executor.NewMockExecutor()
	m2.Dirs[ConflictsBackupBase] = true
	m2.WriteFileAtomicErr = errors.New("disk full")
	if r := DisableDormant(m2, dormantUFW, time.Now(), newTestLogger()); len(r.Disabled) != 0 || m2.CommandCalled("systemctl", "mask", "ufw.service") {
		t.Fatalf("unit changed after a failed backup: %+v", r)
	}
}

func TestDisableDormantNothingToDo(t *testing.T) {
	m := executor.NewMockExecutor()
	if r := DisableDormant(m, nil, time.Now(), newTestLogger()); len(r.Lines()) != 0 || len(m.Commands) != 0 {
		t.Fatalf("no dormant firewall: %+v %+v", r, m.Commands)
	}
}

// backupFindHook answers the two find calls of the backup writer from the mock's written files:
// the checksum list, and the verification listing with the given owner/group/mode for every file.
func backupFindHook(m *executor.MockExecutor, owner, group, mode string) {
	m.RunHook = func(name string, args []string) (executor.Result, bool) {
		if name != "find" || len(args) < 2 {
			return executor.Result{}, false
		}
		dir := args[0]
		if args[len(args)-2] == "{}" { // sha256sum list
			return executor.Result{Stdout: "e3b0  " + dir + "/MANIFEST\n"}, true
		}
		var b strings.Builder
		b.WriteString("root root 700 d 4096 " + dir + "\n")
		for p, data := range m.WrittenFiles {
			if strings.HasPrefix(p, dir+"/") {
				b.WriteString(owner + " " + group + " " + mode + " f " + strconv.Itoa(len(data)) + " " + p + "\n")
			}
		}
		return executor.Result{Stdout: b.String()}, true
	}
}

func TestDisableDormantVerifiesBackupBeforeDisabling(t *testing.T) {
	for name, c := range map[string][3]string{
		"owned by nftban":       {"nftban", "nftban", "640"},
		"group nftban writable": {"root", "nftban", "660"},
		"writable by others":    {"root", "root", "606"},
	} {
		m := executor.NewMockExecutor()
		m.Dirs[ConflictsBackupBase] = true
		backupFindHook(m, c[0], c[1], c[2])
		r := DisableDormant(m, dormantUFW, time.Now(), newTestLogger())
		if len(r.Disabled) != 0 || len(r.Failed) != 1 || !strings.Contains(r.Failed[0], "not verified") {
			t.Fatalf("%s: %+v", name, r)
		}
		if m.CommandCalled("systemctl", "disable", "ufw.service") || m.CommandCalled("systemctl", "mask", "ufw.service") {
			t.Fatalf("%s: unit changed after a failed verification: %+v", name, m.Commands)
		}
	}
	// verified: root-owned 0600, MANIFEST/RESTORE/SHA256SUMS present -> disabled
	m := executor.NewMockExecutor()
	m.Dirs[ConflictsBackupBase] = true
	backupFindHook(m, "root", "root", "600")
	if r := DisableDormant(m, dormantUFW, time.Now(), newTestLogger()); len(r.Disabled) != 1 {
		t.Fatalf("verified backup: %+v", r)
	}
}
