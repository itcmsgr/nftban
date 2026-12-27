// =============================================================================
// NFTBan v1.240 — takeover writes the backup BEFORE it stops/disables/masks the active firewall
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="switchop_takeover_backup_v1240_test"
// meta:type="test"
// meta:description="BUG-INSTALL-TAKEOVER-ACTIVE-FIREWALL-NO-BACKUP (owner rule: backup before disabling any other firewall). The REAL takeover backup writer (conflicts_fix_<UTC>_takeover: iptables-save/ip6tables-save rules, files/, MANIFEST, RESTORE) runs before the first stop/disable/mask of an ACTIVE ufw; a failed backup (no backup location, failed rules save) returns an error and stops, disables and masks NOTHING. The other DisableConflicts tests stub the writer (TestMain)."
// =============================================================================
package switchop

import (
	"os"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
)

var realTakeoverBackupFn = takeoverBackupFn

// TestMain stubs the takeover backup for the pre-v1.240 DisableConflicts tests (they test the
// disable logic, not the backup); the tests below restore the real writer.
func TestMain(m *testing.M) {
	takeoverBackupFn = func(executor.Executor, []detect.Conflict) (string, error) { return "/stub-backup", nil }
	os.Exit(m.Run())
}

func useRealTakeoverBackup(t *testing.T) {
	t.Helper()
	takeoverBackupFn = realTakeoverBackupFn
	t.Cleanup(func() {
		takeoverBackupFn = func(executor.Executor, []detect.Conflict) (string, error) { return "/stub-backup", nil }
	})
}

var activeUFW = []detect.Conflict{{Name: "UFW", Service: "ufw.service", Active: true}}

func TestTakeoverBacksUpBeforeStoppingActiveUFW(t *testing.T) {
	useRealTakeoverBackup(t)
	m := executor.NewMockExecutor()
	m.Dirs[ConflictsBackupBase] = true
	m.Dirs["/etc/ufw"] = true
	m.Services["ufw.service"] = true
	m.ServicesEnabled["ufw.service"] = true
	m.ExistingCommands["iptables-save"] = true
	m.RunResults["iptables-save:"] = executor.Result{Stdout: "*filter\n-A ufw-user-input -p tcp --dport 22 -j ACCEPT\nCOMMIT\n"}
	backupFindHook(m, "root", "root", "600")
	if err := DisableConflicts(m, activeUFW, detect.PanelNone, newTestLogger()); err != nil {
		t.Fatalf("takeover: %v", err)
	}
	dir := TakeoverBackupDir
	if !strings.HasPrefix(dir, ConflictsBackupBase+"/conflicts_fix_") || !strings.HasSuffix(dir, "_takeover") {
		t.Fatalf("backup dir %q", dir)
	}
	if got := string(m.WrittenFiles[dir+"/iptables-save.rules"]); !strings.Contains(got, "ufw-user-input") {
		t.Fatalf("kernel rules not saved: %q", got)
	}
	man, rst := string(m.WrittenFiles[dir+"/MANIFEST"]), string(m.WrittenFiles[dir+"/RESTORE"])
	if !strings.Contains(man, "unit (UFW): ufw.service enabled=enabled active=active") || !strings.Contains(rst, "systemctl enable --now ufw.service") ||
		!strings.Contains(rst, "iptables-restore < "+dir+"/iptables-save.rules") {
		t.Fatalf("MANIFEST %q RESTORE %q", man, rst)
	}
	// order: every backup command (save, cp) before the first stop/disable/mask
	firstUnit := -1
	for i, c := range m.Commands {
		if c.Name == "systemctl" && len(c.Args) > 0 && (c.Args[0] == "stop" || c.Args[0] == "disable" || c.Args[0] == "mask") {
			firstUnit = i
			break
		}
	}
	if firstUnit < 0 {
		t.Fatalf("ufw.service not stopped/disabled/masked: %+v", m.Commands)
	}
	for i, c := range m.Commands {
		if (c.Name == "env" || c.Name == "iptables-save" || c.Name == "find") && i > firstUnit {
			t.Fatalf("backup step %v after the unit change: %+v", c, m.Commands)
		}
	}
	for _, c := range [][]string{{"systemctl", "stop", "ufw.service"}, {"systemctl", "disable", "ufw.service"}, {"systemctl", "mask", "ufw.service"}} {
		if !m.CommandCalled(c...) {
			t.Fatalf("missing %v: %+v", c, m.Commands)
		}
	}
}

func TestTakeoverBackupFailureLeavesActiveFirewallUntouched(t *testing.T) {
	useRealTakeoverBackup(t)
	for name, setup := range map[string]func(*executor.MockExecutor){
		"no backup location": func(*executor.MockExecutor) {},
		"rules save fails": func(m *executor.MockExecutor) {
			m.Dirs[ConflictsBackupBase] = true
			m.ExistingCommands["iptables-save"] = true
			m.RunResults["iptables-save:"] = executor.Result{ExitCode: 1, Stderr: "can't initialize iptables table"}
		},
	} {
		m := executor.NewMockExecutor()
		m.Services["ufw.service"] = true
		setup(m)
		err := DisableConflicts(m, activeUFW, detect.PanelNone, newTestLogger())
		if err == nil || !strings.Contains(err.Error(), "nothing was stopped, disabled or masked") {
			t.Fatalf("%s: want a clear refusal, got %v", name, err)
		}
		for _, c := range m.Commands {
			if c.Name == "systemctl" {
				t.Fatalf("%s: unit touched after a failed backup: %+v", name, m.Commands)
			}
		}
	}
}
