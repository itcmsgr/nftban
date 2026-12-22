// =============================================================================
// NFTBan v1.241 - set_counts.json writer that never follows a name (FS-RUN-ROOT (e))
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="stats_cache_write"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="Root writer for the set_counts.json cache in /run/nftban (a directory the nftban service account owns): parent must be a real directory (not a symlink), O_EXCL temp, chmod/write/fsync on the descriptor, renameat over the name on the directory descriptor (rename never follows a link). The shared internal/safety writers are not used here: for a root process they accept only root-owned directories."
// meta:inventory.files="/run/nftban/set_counts.json"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package stats

import (
	"fmt"
	"os"
	"path/filepath"

	"golang.org/x/sys/unix"
)

// writeCacheNoFollow writes data to path atomically without ever resolving a name the
// directory owner could have swapped:
//   - the parent is checked with Lstat and opened with O_NOFOLLOW: it must be a directory,
//     not a symlink;
//   - the temp is created with O_EXCL (os.CreateTemp) — a planted name is never opened;
//   - mode, content and fsync go through that descriptor (no chmod by name);
//   - renameat(2) on the directory descriptor replaces the destination entry; it never
//     follows a symlink there. The directory is fsync'd after it.
//
// internal/safety is not used for the rename: its writers accept only a root-owned directory
// and refuse a symlink at the destination, and /run/nftban belongs to the service account.
//
// A swap of the temp name after Close can only make the rename move the attacker's own entry
// into place: a cache value, never a write or chmod through a link.
func writeCacheNoFollow(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(filepath.Clean(path))
	fi, err := os.Lstat(dir)
	if err != nil {
		return err
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.IsDir() {
		return fmt.Errorf("parent %s is not a directory (symlink or other type): not written", dir)
	}
	dfd, err := unix.Open(dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return &os.PathError{Op: "open", Path: dir, Err: err}
	}
	d := os.NewFile(uintptr(dfd), dir)
	defer func() { _ = d.Close() }()
	tmp, err := os.CreateTemp(dir, ".set_counts.json.*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	ok := false
	defer func() {
		if !ok {
			_ = tmp.Close()
			_ = os.Remove(tmpPath)
		}
	}()
	if err := tmp.Chmod(perm); err != nil {
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		return err
	}
	if err := tmp.Sync(); err != nil {
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := unix.Renameat(dfd, filepath.Base(tmpPath), dfd, filepath.Base(path)); err != nil {
		return &os.LinkError{Op: "rename", Old: tmpPath, New: path, Err: err}
	}
	ok = true // the temp is now the destination entry: nothing to remove
	return d.Sync()
}
