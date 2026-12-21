// =============================================================================
// NFTBan v1.222 - Durable (power-loss-safe) file primitives
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="durable"
// meta:type="lib"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-07-20"
// meta:description="Power-loss-durable file primitives shared by the durability idioms. A file rename is only durable across a crash once the PARENT DIRECTORY has itself been fsync'd — otherwise the new directory entry may be lost even though the file data was flushed. FsyncDir flushes a directory; WriteFileDurable is SafeWriteFile plus that directory fsync (so the atomic rename survives power loss); DurableRename is os.Rename plus a destination-directory fsync; StageFile writes a candidate into a trusted staging directory (file fsync + directory fsync) without activating any final target. These are the guard-exempt low-level ops the logretention two-file activation transaction routes through so it holds no raw temp+rename writer of its own."
// meta:depends="os,path/filepath"
// meta:inventory.files="internal/safety/durable.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package safety

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"

	"golang.org/x/sys/unix"
)

// FsyncDir flushes a directory's own metadata (its entries) to stable storage so
// that a file created or renamed inside it survives a power loss. Without this,
// an atomic rename can be lost after a crash even though the file's data was
// fsync'd — the directory entry pointing at it was never flushed.
//
// Some filesystems (and every non-directory target) reject fsync on a directory
// with EINVAL; that is not a durability failure on those filesystems, so it is
// reported as success. All other open/sync errors are propagated.
func FsyncDir(dir string) error {
	d, err := os.Open(dir) // #nosec G304 -- caller-owned directory path; opened read-only solely to fsync its entries
	if err != nil {
		return fmt.Errorf("fsync dir: open %s: %w", dir, err)
	}
	syncErr := d.Sync()
	closeErr := d.Close()
	if syncErr != nil {
		// Filesystems that do not implement fsync on a directory return EINVAL —
		// treat that as a no-op rather than a durability failure.
		if errors.Is(syncErr, syscall.EINVAL) {
			return closeErr
		}
		return fmt.Errorf("fsync dir: sync %s: %w", dir, syncErr)
	}
	return closeErr
}

// WriteFileDurable writes data to path atomically AND durably (v1.222 F2) and safely
// (v1.241 FS-NOFOLLOW-001): the parent is opened by descriptor under the
// ValidateDirectory rules; a temp is created O_EXCL|O_NOFOLLOW relative to that
// descriptor; data, mode (fchmod) and fsync are applied on the temp's descriptor; it
// is renamed into place relative to the same descriptor and the directory is fsync'd.
// A symlink at the final name is refused (never followed, never replaced). On any
// failure the previous content is untouched and the temp is removed.
func WriteFileDurable(path string, data []byte, perm os.FileMode) error {
	return WriteFileDurableOwned(path, data, perm, -1, -1)
}

// WriteFileDurableOwned is WriteFileDurable with an owner applied on the temp's
// descriptor (fchown) before the rename; uid or gid < 0 leaves that id unchanged.
func WriteFileDurableOwned(path string, data []byte, perm os.FileMode, uid, gid int) error {
	if err := checkTraversal(path); err != nil {
		return err
	}
	dir, base := filepath.Dir(path), filepath.Base(path)
	if err := checkName(base); err != nil {
		return err
	}
	d, err := openTrustedDir(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	dirfd := int(d.Fd())
	if err := refuseSymlinkAt(dirfd, d.Name(), base); err != nil {
		return err
	}
	tmp, err := createTempAt(d, ".nftban-safe-*", data, perm, uid, gid)
	if err != nil {
		return err
	}
	if err := unix.Renameat(dirfd, tmp, dirfd, base); err != nil {
		_ = unix.Unlinkat(dirfd, tmp, 0)
		return fmt.Errorf("failed to rename: %w", &os.LinkError{Op: "rename", Old: filepath.Join(dir, tmp), New: path, Err: err})
	}
	// Durability: the rename created a new directory entry; flush the directory so
	// that entry survives a crash. Best-effort on filesystems without dir fsync.
	if err := syncDirFile(d); err != nil {
		return fmt.Errorf("failed to fsync dir after rename: %w", err)
	}
	return nil
}

// RenameOutcome reports precisely what DurableRenameResult achieved, so a caller
// can reconcile a post-rename durability failure without guessing whether the
// rename landed.
type RenameOutcome int

const (
	// RenameFailed: the rename did not happen — src is intact, dst unchanged.
	RenameFailed RenameOutcome = iota
	// RenameLandedNotDurable: the rename happened (dst now holds src's content and
	// src is gone) but the destination-directory fsync failed, so the new
	// directory entry is not yet durable. The returned error is the fsync error.
	RenameLandedNotDurable
	// RenameDurable: the rename happened and the destination directory was fsync'd.
	RenameDurable
)

// DurableRenameResult renames src to dst and fsyncs the destination directory,
// reporting exactly what was achieved. os.Rename+FsyncDir is NOT atomic: the
// rename can land and the subsequent dir fsync still fail. Callers that must
// never lose src's pre-image (e.g. a backup rename inside a transaction) MUST
// inspect the outcome — on RenameLandedNotDurable the file is already at dst, so
// recovering src means moving dst back; the error alone does NOT mean "nothing
// moved". Both paths must be on the same filesystem (rename is atomic only within
// a filesystem). v1.241: both parents are opened by descriptor under the
// ValidateDirectory rules and the rename is made relative to them; a symlink at dst
// is refused.
func DurableRenameResult(src, dst string) (RenameOutcome, error) {
	sd, err := openTrustedDir(filepath.Dir(src))
	if err != nil {
		return RenameFailed, fmt.Errorf("durable rename %s -> %s: %w", src, dst, err)
	}
	defer sd.Close()
	dd, err := openTrustedDir(filepath.Dir(dst))
	if err != nil {
		return RenameFailed, fmt.Errorf("durable rename %s -> %s: %w", src, dst, err)
	}
	defer dd.Close()
	if err := checkName(filepath.Base(src)); err != nil {
		return RenameFailed, err
	}
	if err := checkName(filepath.Base(dst)); err != nil {
		return RenameFailed, err
	}
	if err := refuseSymlinkAt(int(dd.Fd()), dd.Name(), filepath.Base(dst)); err != nil {
		return RenameFailed, fmt.Errorf("durable rename %s -> %s: %w", src, dst, err)
	}
	if err := unix.Renameat(int(sd.Fd()), filepath.Base(src), int(dd.Fd()), filepath.Base(dst)); err != nil {
		return RenameFailed, fmt.Errorf("durable rename %s -> %s: %w", src, dst, &os.LinkError{Op: "rename", Old: src, New: dst, Err: err})
	}
	if err := syncDirFile(dd); err != nil {
		return RenameLandedNotDurable, fmt.Errorf("durable rename: fsync dest dir %s: %w", filepath.Dir(dst), err)
	}
	return RenameDurable, nil
}

// DurableRename renames src to dst and fsyncs the destination directory. It is a
// convenience wrapper over DurableRenameResult for callers where a post-rename
// fsync failure is benign (the content has landed; a later re-run re-fsyncs).
//
// WARNING — non-atomic error semantics: a non-nil error may be returned AFTER the
// rename has already landed (see RenameLandedNotDurable). Callers that must
// preserve src's pre-image on failure MUST use DurableRenameResult and reconcile
// against the reported outcome; DurableRename alone is unsafe for that case.
func DurableRename(src, dst string) error {
	_, err := DurableRenameResult(src, dst)
	return err
}

// StageFile writes data as a fresh candidate file inside dir (a trusted staging
// directory) and returns its path. The candidate's contents are fsync'd and the
// staging directory itself is fsync'd, so the staged file's directory entry is
// durable before it is later activated by a rename. It never touches or activates
// any final target. pattern follows os.CreateTemp semantics (a trailing '*' is
// replaced by a random string). v1.241: dir is opened by descriptor under the
// ValidateDirectory rules; the candidate is created O_EXCL|O_NOFOLLOW and its mode
// is set on the descriptor.
func StageFile(dir, pattern string, data []byte, perm os.FileMode) (string, error) {
	d, err := openTrustedDir(dir)
	if err != nil {
		return "", err
	}
	defer d.Close()
	name, err := createTempAt(d, pattern, data, perm, -1, -1)
	if err != nil {
		return "", fmt.Errorf("stage file in %s: %w", dir, err)
	}
	// Make the staged file's directory entry durable before it becomes an
	// activation source.
	if err := syncDirFile(d); err != nil {
		_ = unix.Unlinkat(int(d.Fd()), name, 0)
		return "", fmt.Errorf("stage file fsync dir: %w", err)
	}
	return filepath.Join(dir, name), nil
}
