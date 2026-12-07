// =============================================================================
// NFTBan v1.240 - Disable installed-but-inactive competing firewalls (backup first)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-switchop-dormant"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-07"
// meta:description="Backs up and disables+masks ufw/firewalld that are installed but not active, so they cannot start at boot (BUG-INSTALL-ABORTS-ON-INSTALLED-BUT-INACTIVE-UFW)"
// meta:inventory.files="internal/installer/switchop/dormant.go"
// meta:inventory.binaries="cp"
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/ufw,/etc/default/ufw,/etc/firewalld"
// meta:inventory.systemd_units="ufw.service,firewalld.service"
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
//
// Owner rule (2026-12-06): NFTBan is the sole firewall authority. A competing firewall that is
// installed but not enforcing (Ubuntu ufw with ENABLED=no, firewalld installed but stopped) is
// not a reason to abort the install, and it is not left able to start at the next boot either:
// it is disabled and masked, after a backup, the same backup layout `nftban conflicts --fix`
// writes (lib nftban_firewall_conflicts.sh _nftban_conflicts_backup):
//
//	/var/lib/nftban/backup/conflicts_fix_<UTC>_install/   (0700)
//	  MANIFEST   unit states and copied paths
//	  RESTORE    the commands that undo the change
//	  files/     the firewall's configuration, copied with cp -a --parents
//
// A failed backup changes nothing (the unit is left as it was) and is reported.
package switchop

import (
	"fmt"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/extfw"
	"github.com/itcmsgr/nftban/internal/installer/logging"
)

// ConflictsBackupBase is the backup root shared with `nftban conflicts --fix`.
var ConflictsBackupBase = "/var/lib/nftban/backup"

// DormantResult is what DisableDormant did, for the install summary.
type DormantResult struct {
	BackupDir string   // "" when no backup was written
	Disabled  []string // units disabled and masked
	Failed    []string // "<unit>: <reason>" for units left as they were
}

// Lines renders the result for the install summary (empty when nothing was found).
func (r DormantResult) Lines() []string {
	var out []string
	if len(r.Disabled) > 0 {
		out = append(out, fmt.Sprintf("Competing firewall installed but not active, disabled and masked so it cannot start at boot: %s", strings.Join(r.Disabled, ", ")))
		out = append(out, fmt.Sprintf("Backup of its state: %s (restore commands in %s/RESTORE)", r.BackupDir, r.BackupDir))
	}
	for _, f := range r.Failed {
		out = append(out, "Competing firewall NOT disabled: "+f)
	}
	return out
}

// DisableDormant backs up, then disables and masks every dormant competing firewall.
// now is injected for tests.
func DisableDormant(exec executor.Executor, dormant []extfw.Dormant, now time.Time, log *logging.Logger) DormantResult {
	var res DormantResult
	if len(dormant) == 0 {
		return res
	}
	fail := func(reason string) DormantResult {
		for _, d := range dormant {
			res.Failed = append(res.Failed, d.Unit+": "+reason)
			log.Warn("competing firewall %s left unchanged: %s", d.Unit, reason)
		}
		return res
	}
	if !exec.FileExists(ConflictsBackupBase) {
		return fail("backup location " + ConflictsBackupBase + " does not exist (check: nftban fhs)")
	}
	dir := fmt.Sprintf("%s/conflicts_fix_%s_install", ConflictsBackupBase, now.UTC().Format("20060102_150405"))
	if err := exec.MkdirAll(dir, 0o700); err != nil {
		return fail("cannot create " + dir + ": " + err.Error())
	}
	if err := exec.Chmod(dir, 0o700); err != nil {
		return fail("cannot set 0700 on " + dir + ": " + err.Error())
	}

	var manifest, restore []string
	for _, d := range dormant {
		for _, p := range d.Paths {
			if !exec.FileExists(p) {
				continue
			}
			if err := exec.MkdirAll(dir+"/files", 0o700); err != nil {
				return fail("cannot create " + dir + "/files: " + err.Error())
			}
			if r := exec.Run("cp", "-a", "--parents", "--", p, dir+"/files/"); r.ExitCode != 0 {
				return fail(fmt.Sprintf("cannot copy %s into %s/files (exit %d): %s", p, dir, r.ExitCode, strings.TrimSpace(r.Stderr)))
			}
			manifest = append(manifest, fmt.Sprintf("file (%s): %s", d.Name, p))
			restore = append(restore, fmt.Sprintf("cp -a %s/files%s %s/", dir, p, parentDir(p)))
		}
		en, act := exec.ServiceEnabled(d.Unit), exec.ServiceActive(d.Unit)
		manifest = append(manifest, fmt.Sprintf("unit (%s): %s enabled=%s active=%s (%s)", d.Name, d.Unit, yesNo(en, "enabled", "disabled"), yesNo(act, "active", "inactive"), d.Detail))
		restore = append(restore, "systemctl unmask "+d.Unit)
		if en {
			restore = append(restore, "systemctl enable "+d.Unit)
		}
	}
	if err := exec.WriteFileAtomic(dir+"/MANIFEST", []byte(strings.Join(manifest, "\n")+"\n"), 0o600); err != nil {
		return fail("cannot write " + dir + "/MANIFEST: " + err.Error())
	}
	if err := exec.WriteFileAtomic(dir+"/RESTORE", []byte(strings.Join(restore, "\n")+"\n"), 0o600); err != nil {
		return fail("cannot write " + dir + "/RESTORE: " + err.Error())
	}
	res.BackupDir = dir
	log.Info("backup of competing firewall state: %s", dir)

	for _, d := range dormant {
		// Not active, so nothing is stopped: a stop of ufw.service would run ufw-init stop.
		if err := exec.ServiceDisable(d.Unit); err != nil {
			res.Failed = append(res.Failed, d.Unit+": disable: "+err.Error())
			log.Warn("disable %s: %v", d.Unit, err)
			continue
		}
		if err := exec.ServiceMask(d.Unit); err != nil {
			res.Failed = append(res.Failed, d.Unit+": mask: "+err.Error())
			log.Warn("mask %s: %v", d.Unit, err)
			continue
		}
		res.Disabled = append(res.Disabled, d.Unit)
		log.Info("competing firewall disabled and masked (installed, not active): %s — %s", d.Unit, d.Detail)
	}
	return res
}

func yesNo(b bool, y, n string) string {
	if b {
		return y
	}
	return n
}

func parentDir(p string) string {
	if i := strings.LastIndexByte(p, '/'); i > 0 {
		return p[:i]
	}
	return "/"
}
