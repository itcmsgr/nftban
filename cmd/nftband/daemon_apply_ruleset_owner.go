// NFTBan - apply_ruleset input file ownership and mode check
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="nftband_apply_ruleset_owner"
// meta:type="core"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-11-30"
// meta:description="v1.239 apply_ruleset input check. apply_ruleset hands a file to `nft -f` as root and was restricted by path only, so a file a non-root user can write (EL ships /etc/nftban/suricata/config/profile.conf 664 root:nftban) could be loaded as root. The file must now be a regular, root-owned file without group/other write, opened without following a symlink (lstat and fstat must name the same inode), and every directory from the allowed root down to the file must be a real directory (no symlink), root-owned and without group/other write. One exception: the run directory root itself (/run/nftban, nftban:nftban 0755 per fhs-spec.yaml) may be owned by the nftban service account, because the CLI writes its flush/fallback fragments there."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// applyRulesetOwnerUID is the required owner of an apply_ruleset file and of its parent
// directories (root). A variable so tests can run unprivileged (same pattern as
// internal/feeds credentialOwnerUID).
var applyRulesetOwnerUID = 0

// verifyApplyRulesetFile checks absPath, which must lie strictly inside root, before nft reads
// it. runRoot reports that root is the daemon run directory, whose top directory may be owned by
// the nftban service account (fhs-spec.yaml: /run/nftban 0755 nftban:nftban).
func verifyApplyRulesetFile(absPath, root string, runRoot bool) error {
	root = filepath.Clean(root)
	rel, err := filepath.Rel(root, absPath)
	if err != nil || rel == "." || strings.HasPrefix(rel, "..") {
		return fmt.Errorf("%s is not inside %s", absPath, root)
	}

	// Directories: root, then each component below it, without following symlinks.
	dir := root
	comps := strings.Split(filepath.Dir(rel), string(filepath.Separator))
	for i := -1; i < len(comps); i++ {
		if i >= 0 {
			if comps[i] == "." {
				continue
			}
			dir = filepath.Join(dir, comps[i])
		}
		fi, err := os.Lstat(dir)
		if err != nil {
			return fmt.Errorf("directory %s: %v", dir, err)
		}
		if fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
			return fmt.Errorf("directory %s is a symbolic link or not a directory", dir)
		}
		st, ok := fi.Sys().(*syscall.Stat_t)
		if !ok {
			return fmt.Errorf("directory %s: cannot read owner", dir)
		}
		ownerOK := int(st.Uid) == applyRulesetOwnerUID ||
			(i == -1 && runRoot && serviceAccountUID >= 0 && int64(st.Uid) == int64(serviceAccountUID))
		if !ownerOK {
			return fmt.Errorf("directory %s is owned by uid %d, must be root", dir, st.Uid)
		}
		if fi.Mode().Perm()&0o022 != 0 {
			return fmt.Errorf("directory %s has mode %04o, must not be group/other writable", dir, fi.Mode().Perm())
		}
	}

	// The file: lstat, open without following a symlink, and confirm both name the same inode.
	lfi, err := os.Lstat(absPath)
	if err != nil {
		return err
	}
	if lfi.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("%s is a symbolic link", absPath)
	}
	fd, err := syscall.Open(absPath, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	if err != nil {
		return fmt.Errorf("open %s: %v", absPath, err)
	}
	defer func() { _ = syscall.Close(fd) }()
	var st syscall.Stat_t
	if err := syscall.Fstat(fd, &st); err != nil {
		return fmt.Errorf("fstat %s: %v", absPath, err)
	}
	lst, ok := lfi.Sys().(*syscall.Stat_t)
	if !ok || lst.Ino != st.Ino || lst.Dev != st.Dev {
		return fmt.Errorf("%s changed while it was checked", absPath)
	}
	if st.Mode&syscall.S_IFMT != syscall.S_IFREG {
		return fmt.Errorf("%s is not a regular file", absPath)
	}
	if int(st.Uid) != applyRulesetOwnerUID {
		return fmt.Errorf("%s is owned by uid %d, must be root", absPath, st.Uid)
	}
	if st.Mode&0o022 != 0 {
		return fmt.Errorf("%s has mode %04o, must not be group/other writable", absPath, st.Mode&0o7777)
	}
	return nil
}
