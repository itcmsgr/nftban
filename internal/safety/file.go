// =============================================================================
// NFTBan v1.0 - Safe File Operations
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="file"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Safe file operations with symlink and traversal protection"
// meta:inventory.files=""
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
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

// ErrSymlinkDetected is returned when a symlink is detected in the path
var ErrSymlinkDetected = errors.New("symlink detected in path (TOCTOU protection)")

// ErrPathTraversal is returned when path traversal is detected
var ErrPathTraversal = errors.New("path traversal detected")

// ErrInsecureDirectory is returned when a directory on the write path is not safe for
// the writer: a symlink, owned by another account, or group- or world-writable,
// also through a POSIX ACL (v1.241 FS-NOFOLLOW-001). The wrapped message names the reason.
var ErrInsecureDirectory = errors.New("target directory is not safe for this writer")

// SafeFileFlags returns the flags SafeCreate uses (O_NOFOLLOW refuses a symlink at the
// final name). There is no O_EXCL: an existing regular file is reused after the
// target checks of SafeOpenFile.
func SafeFileFlags() int {
	return os.O_CREATE | os.O_WRONLY | os.O_TRUNC | syscall.O_NOFOLLOW
}

// SafeAppendFlags returns secure flags for appending to files
func SafeAppendFlags() int {
	return os.O_CREATE | os.O_WRONLY | os.O_APPEND | syscall.O_NOFOLLOW
}

// IsSymlink checks if a path is a symlink without following it
func IsSymlink(path string) (bool, error) {
	fi, err := os.Lstat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return false, nil // Path doesn't exist, not a symlink
		}
		return false, err
	}
	return fi.Mode()&os.ModeSymlink != 0, nil
}

// ValidatePath performs security checks on a file path
// - Rejects symlinks anywhere in the path
// - Rejects path traversal attempts (../)
// This is a path-based (check-then-use) report; the writers below do not rely on it:
// they walk the path by descriptor (openTrustedDir).
func ValidatePath(path string) error {
	// Clean and make absolute
	absPath, err := filepath.Abs(filepath.Clean(path))
	if err != nil {
		return fmt.Errorf("failed to resolve path: %w", err)
	}

	// Check for path traversal in original path
	if filepath.Clean(path) != path {
		// Path contained .. or similar
		return ErrPathTraversal
	}

	// Walk up the path checking each component
	current := absPath
	for current != "/" && current != "." {
		// Check if current component is a symlink
		isLink, err := IsSymlink(current)
		if err != nil && !os.IsNotExist(err) {
			return fmt.Errorf("failed to check path component %s: %w", current, err)
		}
		if isLink {
			return fmt.Errorf("%w: %s", ErrSymlinkDetected, current)
		}
		current = filepath.Dir(current)
	}

	return nil
}

// checkTraversal rejects a path that is not already clean (contains "..", "//", ...).
func checkTraversal(path string) error {
	if filepath.Clean(path) != path {
		return ErrPathTraversal
	}
	return nil
}

// ValidateDirectory checks that dir is safe to write into (v1.241 FS-NOFOLLOW-001):
// reached without traversing a symlink; every ancestor owned by root (or, for a
// non-root process, by root or the process itself) and not world-writable unless
// sticky; dir itself owned the same way and neither group- nor world-writable (with a
// POSIX ACL the group bits are its mask). The error wraps ErrInsecureDirectory and names the reason.
func ValidateDirectory(dir string) error {
	d, err := openTrustedDir(dir)
	if err != nil {
		return err
	}
	return d.Close()
}

// SafeCreate creates or truncates a file through SafeOpenFile.
func SafeCreate(path string, perm os.FileMode) (*os.File, error) {
	return SafeOpenFile(path, SafeFileFlags(), perm)
}

// SafeOpenFile opens path relative to its trusted parent directory (see
// ValidateDirectory) with O_NOFOLLOW. For a write open the target must be a regular
// file with a single link, owned by the writer (or root), and not world-writable;
// O_TRUNC is applied only after those checks. Refusals wrap ErrInsecureDirectory or
// ErrUnsafeTarget and name the reason.
func SafeOpenFile(path string, flag int, perm os.FileMode) (*os.File, error) {
	if err := checkTraversal(path); err != nil {
		return nil, err
	}
	d, err := openTrustedDir(filepath.Dir(path))
	if err != nil {
		return nil, err
	}
	defer d.Close()
	return openTargetAt(d, filepath.Base(path), flag|syscall.O_NOFOLLOW, perm)
}

// SafeWriteFile writes data to a file with TOCTOU protection using an atomic,
// power-loss-durable write pattern: write to a temp file in the same directory,
// fsync it, chmod, atomically rename into place, then fsync the parent directory
// so the replacement survives a crash. It delegates to WriteFileDurable so every
// caller of SafeWriteFile gets the parent-directory fsync (the v1.222 F2 fix).
func SafeWriteFile(path string, data []byte, perm os.FileMode) error {
	return WriteFileDurable(path, data, perm)
}

// SafeAppendFile appends data to a file with TOCTOU protection
func SafeAppendFile(path string, data []byte, perm os.FileMode) error {
	f, err := SafeOpenFile(path, SafeAppendFlags(), perm)
	if err != nil {
		return err
	}
	defer f.Close()

	if _, err := f.Write(data); err != nil {
		return fmt.Errorf("failed to write: %w", err)
	}

	return f.Sync()
}

// SafeMkdirAll creates path and any missing parents one component at a time by
// descriptor (mkdirat + O_NOFOLLOW open), never traversing a symlink, and then
// requires the result to pass ValidateDirectory. An existing component that breaks
// the rules is refused, not repaired.
func SafeMkdirAll(path string, perm os.FileMode) error {
	abs, err := filepath.Abs(path)
	if err != nil {
		return fmt.Errorf("failed to resolve path: %w", err)
	}
	comps := []string{}
	if abs != "/" {
		comps = strings.Split(strings.TrimPrefix(abs, "/"), "/")
	}
	cur := "/"
	for _, c := range comps {
		next := filepath.Join(cur, c)
		// The parent (cur) must be a trusted ancestor before anything is created in it.
		d, derr := openTrustedDirAncestor(cur)
		if derr != nil {
			return derr
		}
		merr := unix.Mkdirat(int(d.Fd()), c, uint32(perm.Perm()))
		_ = d.Close()
		if merr != nil && !errors.Is(merr, unix.EEXIST) {
			return &os.PathError{Op: "mkdir", Path: next, Err: merr}
		}
		cur = next
	}
	return ValidateDirectory(abs)
}
