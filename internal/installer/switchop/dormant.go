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
// meta:inventory.binaries="cp,env"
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
	"sort"
	"strconv"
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

// backupEntry is one competing firewall to back up: its unit and its configuration paths.
type backupEntry struct {
	Name   string
	Unit   string // "" = no unit (e.g. CSF seen only by its config file)
	Paths  []string
	Detail string
}

// writeConflictsBackup writes the backup BEFORE any unit is changed (owner rule: backup before
// disabling any other firewall), in the layout `nftban conflicts --fix` writes:
//
//	<ConflictsBackupBase>/conflicts_fix_<UTC>_<suffix>/   (0700)
//	  iptables-save.rules / ip6tables-save.rules   (withRules: the kernel rules, all tables)
//	  files/      each firewall's configuration (cp -a --parents)
//	  MANIFEST    unit states and copied paths
//	  RESTORE     the commands that undo the change
//
// Any failure returns an error and the caller must change nothing.
func writeConflictsBackup(exec executor.Executor, entries []backupEntry, suffix string, withRules bool, now time.Time) (string, error) {
	base := ConflictsBackupBase
	if !exec.FileExists(base) {
		if !withRules {
			return "", fmt.Errorf("backup location %s does not exist (check: nftban fhs)", base)
		}
		base = "/root" // a new installation from source: NFTBan's data folder is not there yet
	}
	dir := fmt.Sprintf("%s/conflicts_fix_%s_%s", base, now.UTC().Format("20060102_150405"), suffix)
	if err := exec.MkdirAll(dir, 0o700); err != nil {
		return "", fmt.Errorf("cannot create %s: %w", dir, err)
	}
	if err := exec.Chmod(dir, 0o700); err != nil {
		return "", fmt.Errorf("cannot set 0700 on %s: %w", dir, err)
	}
	var manifest, restore []string
	if withRules {
		for _, p := range []struct{ save, restore string }{{"iptables-save", "iptables-restore"}, {"ip6tables-save", "ip6tables-restore"}} {
			if !exec.CommandExists(p.save) {
				manifest = append(manifest, p.save+": not installed")
				continue
			}
			r := exec.Run(p.save)
			if r.ExitCode != 0 {
				return "", fmt.Errorf("%s failed (exit %d): %s", p.save, r.ExitCode, strings.TrimSpace(r.Stderr))
			}
			f := dir + "/" + p.save + ".rules"
			if err := exec.WriteFileAtomic(f, []byte(r.Stdout), 0o600); err != nil {
				return "", fmt.Errorf("cannot write %s: %w", f, err)
			}
			manifest = append(manifest, p.save+": "+f)
			restore = append(restore, p.restore+" < "+f)
		}
	}
	if withRules && exec.CommandExists("nft") {
		r := exec.Run("nft", "list", "ruleset")
		if r.ExitCode != 0 {
			return "", fmt.Errorf("nft list ruleset failed (exit %d): %s", r.ExitCode, strings.TrimSpace(r.Stderr))
		}
		if err := exec.WriteFileAtomic(dir+"/nft-ruleset.txt", []byte(r.Stdout), 0o600); err != nil {
			return "", fmt.Errorf("cannot write %s/nft-ruleset.txt: %w", dir, err)
		}
		manifest = append(manifest, "nft rules (for reading): "+dir+"/nft-ruleset.txt")
	}
	for _, e := range entries {
		for _, p := range e.Paths {
			if !exec.FileExists(p) {
				continue
			}
			if err := exec.MkdirAll(dir+"/files", 0o700); err != nil {
				return "", fmt.Errorf("cannot create %s/files: %w", dir, err)
			}
			// Relative to /: cp of coreutils 9.1 (Debian 12) ends with 1 for the first absolute path
			// with -a --parents. The parent directories keep the mode of the originals.
			if r := exec.Run("env", "-C", "/", "cp", "-a", "--parents", "--", strings.TrimPrefix(p, "/"), dir+"/files/"); r.ExitCode != 0 {
				return "", fmt.Errorf("cannot copy %s into %s/files (exit %d): %s", p, dir, r.ExitCode, strings.TrimSpace(r.Stderr))
			}
			manifest = append(manifest, fmt.Sprintf("file (%s): %s", e.Name, p))
			restore = append(restore, fmt.Sprintf("cp -a %s/files%s %s/", dir, p, parentDir(p)))
		}
		if e.Unit == "" {
			continue
		}
		en, act := exec.ServiceEnabled(e.Unit), exec.ServiceActive(e.Unit)
		manifest = append(manifest, fmt.Sprintf("unit (%s): %s enabled=%s active=%s (%s)", e.Name, e.Unit, yesNo(en, "enabled", "disabled"), yesNo(act, "active", "inactive"), e.Detail))
		restore = append(restore, "systemctl unmask "+e.Unit)
		switch {
		case en && act:
			restore = append(restore, "systemctl enable --now "+e.Unit)
		case en:
			restore = append(restore, "systemctl enable "+e.Unit)
		case act:
			restore = append(restore, "systemctl start "+e.Unit)
		}
	}
	if err := exec.WriteFileAtomic(dir+"/MANIFEST", []byte(strings.Join(manifest, "\n")+"\n"), 0o600); err != nil {
		return "", fmt.Errorf("cannot write %s/MANIFEST: %w", dir, err)
	}
	if err := exec.WriteFileAtomic(dir+"/RESTORE", []byte(strings.Join(restore, "\n")+"\n"), 0o600); err != nil {
		return "", fmt.Errorf("cannot write %s/RESTORE: %w", dir, err)
	}
	// v1.240 (owner 2026-12-07): the checksum list is the backup's provenance record; a backup
	// without a matching SHA256SUMS is reported "provenance unverified" (nftban health, RESTORE).
	sums := exec.Run("find", dir, "-type", "f", "!", "-name", "SHA256SUMS", "-exec", "sha256sum", "{}", "+")
	if sums.ExitCode != 0 {
		return "", fmt.Errorf("cannot checksum %s (exit %d): %s", dir, sums.ExitCode, strings.TrimSpace(sums.Stderr))
	}
	if err := exec.WriteFileAtomic(dir+"/SHA256SUMS", []byte(sums.Stdout), 0o600); err != nil {
		return "", fmt.Errorf("cannot write %s/SHA256SUMS: %w", dir, err)
	}
	if err := VerifyBackup(exec, dir); err != nil {
		return "", err
	}
	return dir, nil
}

// VerifyBackup checks, BEFORE any firewall is stopped (owner 2026-12-07), that the backup is
// complete (MANIFEST, RESTORE, SHA256SUMS present and non-empty), that every entry is owned by
// root, that the backup directory has no group/other access (0700), and that no file is writable
// by the nftban account (no other write; no group write when the group is nftban). Same rule as
// lib/nftban_backup_provenance.sh nftban_backup_verify. Any failure returns an error; the caller
// changes nothing.
func VerifyBackup(exec executor.Executor, dir string) error {
	r := exec.Run("find", dir, "-printf", "%u %g %m %y %s %p\n")
	if r.ExitCode != 0 {
		return fmt.Errorf("cannot verify %s (exit %d): %s", dir, r.ExitCode, strings.TrimSpace(r.Stderr))
	}
	need := map[string]bool{dir + "/MANIFEST": false, dir + "/RESTORE": false, dir + "/SHA256SUMS": false}
	var bad []string
	for _, line := range strings.Split(strings.TrimSpace(r.Stdout), "\n") {
		f := strings.SplitN(line, " ", 6)
		if len(f) != 6 {
			continue
		}
		user, group, modeS, typ, size, path := f[0], f[1], f[2], f[3], f[4], f[5]
		mode, err := strconv.ParseUint(modeS, 8, 32)
		if err != nil {
			bad = append(bad, path+": unreadable mode "+modeS)
			continue
		}
		// the top directory: no group/other access at all; inner directories (cp -a --parents keeps
		// the source modes) are unreachable behind it; every FILE: not writable by nftban
		switch {
		case user != "root":
			bad = append(bad, fmt.Sprintf("%s: owned by %s", path, user))
		case path == dir && mode&0o077 != 0:
			bad = append(bad, path+": not 0700")
		case typ == "f" && mode&0o002 != 0:
			bad = append(bad, path+": writable by others")
		case typ == "f" && group == "nftban" && mode&0o020 != 0:
			bad = append(bad, path+": writable by group nftban")
		}
		if _, ok := need[path]; ok && typ == "f" && size != "0" {
			need[path] = true
		}
	}
	for p, ok := range need {
		if !ok {
			bad = append(bad, p+": missing or empty")
		}
	}
	if len(bad) > 0 {
		sort.Strings(bad)
		return fmt.Errorf("backup %s not verified: %s", dir, strings.Join(bad, "; "))
	}
	return nil
}

// DisableDormant backs up, then disables and masks every dormant competing firewall.
// v1.242: kept for later evaluation, not reachable in v1.242. NFTBan never changes another firewall.
// now is injected for tests.
func DisableDormant(exec executor.Executor, dormant []extfw.Dormant, now time.Time, log *logging.Logger) DormantResult {
	var res DormantResult
	if len(dormant) == 0 {
		return res
	}
	entries := make([]backupEntry, 0, len(dormant))
	for _, d := range dormant {
		entries = append(entries, backupEntry{Name: string(d.Name), Unit: d.Unit, Paths: d.Paths, Detail: d.Detail})
	}
	dir, err := writeConflictsBackup(exec, entries, "install", false, now)
	if err != nil {
		for _, d := range dormant {
			res.Failed = append(res.Failed, d.Unit+": "+err.Error())
			log.Warn("competing firewall %s left unchanged: %v", d.Unit, err)
		}
		return res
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

// conflictBackupPaths are the configuration paths backed up per conflict display name
// (detect.Conflict.Name), as `nftban conflicts --fix` (_nftban_conflict_paths).
func conflictBackupPaths(name string) []string {
	switch name {
	case "UFW":
		return []string{"/etc/ufw", "/etc/default/ufw"}
	case "firewalld":
		return []string{"/etc/firewalld"}
	case "CSF":
		return []string{"/etc/csf"}
	case "iptables", "iptables-nft":
		return []string{"/etc/sysconfig/iptables", "/etc/sysconfig/ip6tables", "/etc/iptables/rules.v4", "/etc/iptables/rules.v6"}
	}
	return nil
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
