// NFTBan - apply_ruleset input file ownership and mode check
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="nftband_apply_ruleset_owner"
// meta:type="core"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-11-30"
// meta:description="v1.239 apply_ruleset input check. apply_ruleset hands a file to `nft` as root and was restricted by path only, so a file a non-root user can write (EL ships /etc/nftban/suricata/config/profile.conf 664 root:nftban) could be loaded as root. The file must be a regular, root-owned file without group/other write, opened without following a symlink (lstat and fstat must name the same inode), and every directory from the allowed root down to the file must be a real directory (no symlink), root-owned and without group/other write. v1.241 (firewall integrity, RC1): the run-directory exception is gone (/run/nftban is owned by the service account, which could replace a checked name before nft re-opened it), and the content is read from the VERIFIED descriptor and returned: the caller scans and applies those bytes (nft -f - on stdin) and never re-opens the file by name."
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
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// applyRulesetOwnerUID is the required owner of an apply_ruleset file and of its parent
// directories (root). A variable so tests can run unprivileged (same pattern as
// internal/feeds credentialOwnerUID).
var applyRulesetOwnerUID = 0

// applyRulesetMaxBytes bounds the content read from an apply_ruleset file (a geoban
// country list is a few MB).
const applyRulesetMaxBytes = 128 << 20

// verifyApplyRulesetFile checks absPath, which must lie strictly inside root, and returns its
// content read from the SAME descriptor the checks were made on. Every directory from root down,
// root included, must be a real, root-owned directory without group/other write (v1.241: no
// exception for a directory the service account owns). The caller scans and applies the returned
// bytes and must not re-open absPath: a name can be re-pointed after the check, the descriptor
// cannot.
func verifyApplyRulesetFile(absPath, root string) ([]byte, error) {
	root = filepath.Clean(root)
	rel, err := filepath.Rel(root, absPath)
	if err != nil || rel == "." || strings.HasPrefix(rel, "..") {
		return nil, fmt.Errorf("%s is not inside %s", absPath, root)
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
			return nil, fmt.Errorf("directory %s: %v", dir, err)
		}
		if fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
			return nil, fmt.Errorf("directory %s is a symbolic link or not a directory", dir)
		}
		st, ok := fi.Sys().(*syscall.Stat_t)
		if !ok {
			return nil, fmt.Errorf("directory %s: cannot read owner", dir)
		}
		if int(st.Uid) != applyRulesetOwnerUID {
			return nil, fmt.Errorf("directory %s is owned by uid %d, must be root", dir, st.Uid)
		}
		if fi.Mode().Perm()&0o022 != 0 {
			return nil, fmt.Errorf("directory %s has mode %04o, must not be group/other writable", dir, fi.Mode().Perm())
		}
	}

	// The file: lstat, open without following a symlink, and confirm both name the same inode.
	lfi, err := os.Lstat(absPath)
	if err != nil {
		return nil, err
	}
	if lfi.Mode()&os.ModeSymlink != 0 {
		return nil, fmt.Errorf("%s is a symbolic link", absPath)
	}
	fd, err := syscall.Open(absPath, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("open %s: %v", absPath, err)
	}
	f := os.NewFile(uintptr(fd), absPath) // owns fd from here on
	if f == nil {
		_ = syscall.Close(fd)
		return nil, fmt.Errorf("open %s: invalid descriptor", absPath)
	}
	defer func() { _ = f.Close() }()
	var st syscall.Stat_t
	if err := syscall.Fstat(fd, &st); err != nil {
		return nil, fmt.Errorf("fstat %s: %v", absPath, err)
	}
	lst, ok := lfi.Sys().(*syscall.Stat_t)
	if !ok || lst.Ino != st.Ino || lst.Dev != st.Dev {
		return nil, fmt.Errorf("%s changed while it was checked", absPath)
	}
	if st.Mode&syscall.S_IFMT != syscall.S_IFREG {
		return nil, fmt.Errorf("%s is not a regular file", absPath)
	}
	if int(st.Uid) != applyRulesetOwnerUID {
		return nil, fmt.Errorf("%s is owned by uid %d, must be root", absPath, st.Uid)
	}
	if st.Mode&0o022 != 0 {
		return nil, fmt.Errorf("%s has mode %04o, must not be group/other writable", absPath, st.Mode&0o7777)
	}
	// The content comes from the checked descriptor, never from the name.
	content, err := io.ReadAll(io.LimitReader(f, applyRulesetMaxBytes+1))
	if err != nil {
		return nil, fmt.Errorf("read %s: %v", absPath, err)
	}
	if len(content) > applyRulesetMaxBytes {
		return nil, fmt.Errorf("%s is larger than %d bytes", absPath, applyRulesetMaxBytes)
	}
	return content, nil
}
