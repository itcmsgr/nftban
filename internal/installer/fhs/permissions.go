// =============================================================================
// NFTBan v1.76 - Installer FHS Permissions
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-fhs-permissions"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-04"
// meta:description="FHS directory creation, permissions, capabilities, ACLs"
// meta:inventory.files="internal/installer/fhs/permissions.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package fhs

import (
	"errors"
	"io/fs"
	"strings"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
)

// EnsureDirectories creates all required FHS directories and sets their owner and mode.
func EnsureDirectories(exec executor.Executor, log *logging.Logger) {
	failed := 0
	for _, d := range RequiredDirs {
		if !setDir(exec, log, d, true) {
			failed++
		}
	}
	EnsureAuditorReports(exec, log)
	if failed > 0 {
		log.Warn("FHS directories: %d of %d not set, named above", failed, len(RequiredDirs))
		return
	}
	log.Debug("FHS directories verified (%d paths)", len(RequiredDirs))
}

// EnsureAuditorReports sets owner and mode of the files in reports/auditors (fhs-spec
// file_permissions: root:nftban-auditor 0660) through descriptors. The installer is the one place
// that sets this mode; it runs on install, upgrade and repair. A failure is logged only.
func EnsureAuditorReports(exec executor.Executor, log *logging.Logger) {
	dir := DataDir + "/reports/auditors"
	if err := exec.SetDirFiles(dir, "root:nftban-auditor", 0660); err != nil && !errors.Is(err, fs.ErrNotExist) {
		log.Warn("files in %s (root:nftban-auditor 0660) not set: %v", dir, err)
	}
}

// setDir applies one DirSpec through the directory's descriptor (executor.SetDir). A path that
// contains a link or is not a directory is refused, logged and left as it is. Without create a
// missing directory is not a failure.
func setDir(exec executor.Executor, log *logging.Logger, d DirSpec, create bool) bool {
	owner := d.Owner
	if owner == "" {
		owner = "root:root"
	}
	err := exec.SetDir(d.Path, owner, d.Mode, create)
	if err == nil || (!create && errors.Is(err, fs.ErrNotExist)) {
		return true
	}
	log.Warn("directory %s (%s %04o) not set: %v", d.Path, owner, d.Mode, err)
	return false
}

// SetPermissions sets owner and mode of the canonical directories and of the NFTBan binaries,
// only where they differ, and reports what it did. The files below /etc/nftban have owner and mode
// from the package, or in a source install from payload staging (root:nftban for each file it
// writes); those below /var/lib/nftban from their writers and from `nftban permissions enforce`, which the
// installer runs in Validate. Changing the owner of nftban-core removes its file capability, so
// SetCapabilities must run after this.
//
// Every tree derives from RequiredDirs, the same canonical authority EnsureDirectories uses and
// the projection build/fhs-spec.yaml generates.
func SetPermissions(exec executor.Executor, log *logging.Logger) {
	failed := 0
	for _, root := range []string{EtcDir, DataDir, CacheDir, RunDir} {
		failed += applyCanonicalTree(exec, log, root)
	}
	dirs := []DirSpec{
		{BinDir, 0755, "root:root"},
		{NodeExporterDir, 0755, "nftban:nftban"}, // optional
	}
	// /var/log/nftban — canonical skeleton only (INV-LOG-OWN-01, v1.228.10).
	for _, dir := range CanonicalLogDirs {
		dirs = append(dirs, DirSpec{dir, 0750, "nftban:nftban"})
	}
	for _, d := range dirs {
		if !setDir(exec, log, d, false) {
			failed++
		}
	}
	// v1.241 row 1286 (fhs-spec): the CLI, nftban-core and nftband are root:nftban 0750.
	for _, bin := range []string{NftbanCLI, NftbanCoreBin, NftbandBin} {
		if err := exec.SetFile(bin, "root:nftban", 0750); err != nil && !errors.Is(err, fs.ErrNotExist) {
			log.Warn("%s (root:nftban 0750) not set: %v", bin, err)
			failed++
		}
	}
	if failed > 0 {
		log.Warn("FHS permissions: %d path(s) not set, named above", failed)
		return
	}
	log.Debug("FHS permissions verified (canonical directories and binaries)")
}

// SetCapabilities sets Linux capabilities on binaries.
//
// v1.241 row 1286 (fhs-spec): only nftban-core carries cap_net_admin+ep (its privilege gate for
// nftban-group members). nftband runs as root under its unit and has no file capability; one
// left by an older release is removed.
func SetCapabilities(exec executor.Executor, log *logging.Logger) {
	if !exec.CommandExists("setcap") {
		log.Debug("setcap not available, skipping capabilities")
		return
	}
	if exec.FileExists(NftbanCoreBin) {
		res := exec.Run("setcap", "cap_net_admin+ep", NftbanCoreBin)
		log.CmdResult("setcap "+NftbanCoreBin, res.ExitCode, res.Stderr)
	}
	if exec.FileExists(NftbandBin) && exec.Run("getcap", NftbandBin).Stdout != "" {
		res := exec.Run("setcap", "-r", NftbandBin)
		log.CmdResult("setcap -r "+NftbandBin, res.ExitCode, res.Stderr)
	}
}

// applyCanonicalTree applies the CANONICAL owner and mode to every directory that
// RequiredDirs declares at or below root. It is bounded by that declaration and is
// never recursive.
//
// A `chown -R` here would be unbounded in three separate ways, all measured:
//  1. It flattens heterogeneous ownership the canonical matrix deliberately declares.
//     `chown -R nftban:nftban /var/lib/nftban` collapses reports/auditors
//     (root:nftban-auditor 0770/0660 — the audit-evidence boundary), plus backup/,
//     update-backups/ and pro/ (root:nftban), into the daemon's own identity. The
//     PRIMARY generated script explicitly excludes the auditor tree from its sweep
//     and re-applies it separately, so the recursive fallback was strictly weaker
//     than the path it stands in for.
//  2. `chown -R nftban:nftban /run/nftban` flattens firewall-validate (root:nftban 2750).
//  3. Recursion CROSSES MOUNT BOUNDARIES (measured: a bind mount under the tree is
//     traversed and the real backing content is chowned). chown has no
//     --one-file-system; only find has -xdev.
//
// Symlink escape was measured and is NOT a vector here: chown -R defaults to -P, so it
// neither traverses symlinked directories nor dereferences symlinked files. That is
// recorded so the constraint is not re-derived as folklore, and so that adding -L or -H
// is understood to be a security change.
//
//	INVARIANT: RECOVERY/FALLBACK MUST NOT BE WEAKER THAN PRIMARY.
//
// Ownership is established on the canonical directory skeleton only. Files take their
// ownership from the writer that creates them, which is where path authority exists —
// the same rule the log tree adopted in v1.228.10.
func applyCanonicalTree(exec executor.Executor, log *logging.Logger, root string) (failed int) {
	for _, d := range RequiredDirs {
		if d.Path != root && !strings.HasPrefix(d.Path, root+"/") {
			continue
		}
		if !setDir(exec, log, d, false) {
			failed++
		}
	}
	return failed
}
