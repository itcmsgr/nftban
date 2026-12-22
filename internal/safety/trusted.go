// =============================================================================
// NFTBan v1.241 - Trusted-directory primitives (FS-NOFOLLOW-001)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="trusted"
// meta:type="lib"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="Descriptor-based directory walk and target open used by every internal/safety writer (v1.241 FS-NOFOLLOW-001, owner Phase 0 B). The parent directory is reached one component at a time with O_NOFOLLOW, so no symlink is ever traversed, and the checks are made on the descriptors that the write then uses (no check-then-use by path). Rules: every ancestor is owned by root (or, for a non-root writer, by root or the writer itself) and is not world-writable unless sticky; the directory written into is owned by root (or by the non-root writer), is neither group- nor world-writable (with a POSIX ACL the group bits are the mask, the most any named entry can have), and is not a symlink. A target is opened relative to that descriptor with O_NOFOLLOW|O_NONBLOCK and refused unless it is a regular file with one link, owned by the writer (or root), and not world-writable; O_TRUNC is applied only after those checks. Anything else is REFUSED with a specific reason; nothing is repaired."
// meta:depends="golang.org/x/sys/unix"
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
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

// ErrUnsafeTarget is returned when the entry a writer would open is not a plain,
// single-link regular file the writer may trust (a symlink, a hardlink, a FIFO or
// device, a file owned by another account, a world-writable file).
var ErrUnsafeTarget = errors.New("unsafe write target")

// dirOwnerOK reports whether a directory owned by uid may be on a writer's path.
func dirOwnerOK(uid uint32, euid int) bool {
	if euid == 0 {
		return uid == 0
	}
	return uid == 0 || int(uid) == euid
}

func ownerRule(euid int) string {
	if euid == 0 {
		return "root"
	}
	return fmt.Sprintf("root or uid %d", euid)
}

// openTrustedDir opens dir for writing into it. It walks from "/" one component at a
// time with O_NOFOLLOW and applies the ancestor rule to every component and the leaf
// rule to the last one. The returned descriptor (O_RDONLY|O_DIRECTORY) is the one the
// caller must create, open and rename relative to.
func openTrustedDir(dir string) (*os.File, error) { return walkDir(dir, true) }

// openTrustedDirAncestor opens dir under the ancestor rule only (used before creating
// a child directory in it). The descriptor is O_PATH: usable as a *at dirfd only.
func openTrustedDirAncestor(dir string) (*os.File, error) { return walkDir(dir, false) }

func walkDir(dir string, leafRule bool) (*os.File, error) {
	abs, err := filepath.Abs(dir)
	if err != nil {
		return nil, fmt.Errorf("failed to resolve directory %s: %w", dir, err)
	}
	euid := os.Geteuid()
	comps := []string{}
	if abs != "/" {
		comps = strings.Split(strings.TrimPrefix(abs, "/"), "/")
	}
	// Ancestors are opened O_PATH (search permission is enough, as for path lookup);
	// the leaf is opened O_RDONLY so it can be fsync'd.
	dirFlags := func(leaf bool) int {
		if leaf && leafRule {
			return unix.O_RDONLY | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC
		}
		return unix.O_PATH | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC
	}
	fd, err := unix.Open("/", dirFlags(len(comps) == 0), 0)
	if err != nil {
		return nil, &os.PathError{Op: "open", Path: "/", Err: err}
	}
	cur := "/"
	for i := 0; ; i++ {
		var st unix.Stat_t
		if err := unix.Fstat(fd, &st); err != nil {
			_ = unix.Close(fd)
			return nil, &os.PathError{Op: "fstat", Path: cur, Err: err}
		}
		last := i == len(comps)
		if last && !leafRule {
			if !dirOwnerOK(st.Uid, euid) {
				_ = unix.Close(fd)
				return nil, fmt.Errorf("%w: %s is not owned by %s (uid %d)", ErrInsecureDirectory, cur, ownerRule(euid), st.Uid)
			}
			if m := st.Mode & 0o7777; m&0o002 != 0 && m&unix.S_ISVTX == 0 {
				_ = unix.Close(fd)
				return nil, fmt.Errorf("%w: ancestor %s is world-writable without the sticky bit (mode %04o)", ErrInsecureDirectory, cur, m)
			}
			return os.NewFile(uintptr(fd), abs), nil
		}
		if !dirOwnerOK(st.Uid, euid) {
			_ = unix.Close(fd)
			return nil, fmt.Errorf("%w: %s is not owned by %s (uid %d)", ErrInsecureDirectory, cur, ownerRule(euid), st.Uid)
		}
		mode := st.Mode & 0o7777
		if last {
			if mode&0o002 != 0 {
				_ = unix.Close(fd)
				return nil, fmt.Errorf("%w: %s is world-writable (mode %04o)", ErrInsecureDirectory, cur, mode)
			}
			// With a POSIX ACL these bits are the mask: no named user or group has more, so an
			// ACL that lets another account write is refused here, and a read-only one (the
			// auditor access that health fix sets on /etc/nftban) is not.
			if mode&0o020 != 0 {
				_ = unix.Close(fd)
				return nil, fmt.Errorf("%w: %s is group-writable (mode %04o)", ErrInsecureDirectory, cur, mode)
			}
			return os.NewFile(uintptr(fd), abs), nil
		}
		// An ancestor another account can rename entries in (o+w without the sticky
		// bit) can swap the rest of the path.
		if mode&0o002 != 0 && mode&unix.S_ISVTX == 0 {
			_ = unix.Close(fd)
			return nil, fmt.Errorf("%w: ancestor %s is world-writable without the sticky bit (mode %04o)", ErrInsecureDirectory, cur, mode)
		}
		c := comps[i]
		next := filepath.Join(cur, c)
		nfd, oerr := unix.Openat(fd, c, dirFlags(i == len(comps)-1), 0)
		if oerr != nil {
			var lst unix.Stat_t
			serr := unix.Fstatat(fd, c, &lst, unix.AT_SYMLINK_NOFOLLOW)
			_ = unix.Close(fd)
			if serr == nil && lst.Mode&unix.S_IFMT == unix.S_IFLNK {
				return nil, fmt.Errorf("%w: %w: %s is a symlink", ErrInsecureDirectory, ErrSymlinkDetected, next)
			}
			if serr == nil && lst.Mode&unix.S_IFMT != unix.S_IFDIR {
				return nil, fmt.Errorf("%w: %s is not a directory", ErrInsecureDirectory, next)
			}
			return nil, &os.PathError{Op: "open", Path: next, Err: oerr}
		}
		_ = unix.Close(fd)
		fd = nfd
		cur = next
	}
}

// checkName rejects names that are not a single path component.
func checkName(base string) error {
	if base == "" || base == "." || base == ".." || strings.ContainsRune(base, '/') {
		return fmt.Errorf("%w: invalid file name %q", ErrPathTraversal, base)
	}
	return nil
}

// refuseSymlinkAt refuses when name inside dirfd is a symlink (rename-style writers
// never replace a planted link; they report it).
func refuseSymlinkAt(dirfd int, dirPath, name string) error {
	var st unix.Stat_t
	if err := unix.Fstatat(dirfd, name, &st, unix.AT_SYMLINK_NOFOLLOW); err == nil && st.Mode&unix.S_IFMT == unix.S_IFLNK {
		return fmt.Errorf("%w: %w: %s is a symlink", ErrUnsafeTarget, ErrSymlinkDetected, filepath.Join(dirPath, name))
	}
	return nil
}

// openTargetAt opens name relative to the trusted directory descriptor dir. O_TRUNC
// is applied only after the target checks pass.
func openTargetAt(dir *os.File, name string, flag int, perm os.FileMode) (*os.File, error) {
	if err := checkName(name); err != nil {
		return nil, err
	}
	dirfd := int(dir.Fd())
	full := filepath.Join(dir.Name(), name)
	trunc := flag&os.O_TRUNC != 0
	flag &^= os.O_TRUNC
	fd, err := unix.Openat(dirfd, name, flag|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, uint32(perm.Perm()))
	if err != nil {
		if rerr := refuseSymlinkAt(dirfd, dir.Name(), name); rerr != nil {
			return nil, rerr
		}
		if errors.Is(err, unix.ENXIO) {
			return nil, fmt.Errorf("%w: %s is not a regular file (FIFO or socket)", ErrUnsafeTarget, full)
		}
		return nil, &os.PathError{Op: "open", Path: full, Err: err}
	}
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		_ = unix.Close(fd)
		return nil, &os.PathError{Op: "fstat", Path: full, Err: err}
	}
	if st.Mode&unix.S_IFMT != unix.S_IFREG {
		_ = unix.Close(fd)
		return nil, fmt.Errorf("%w: %s is not a regular file", ErrUnsafeTarget, full)
	}
	if flag&(os.O_WRONLY|os.O_RDWR) != 0 {
		euid := os.Geteuid()
		if st.Nlink > 1 {
			_ = unix.Close(fd)
			return nil, fmt.Errorf("%w: %s has %d hard links", ErrUnsafeTarget, full, st.Nlink)
		}
		if !dirOwnerOK(st.Uid, euid) {
			_ = unix.Close(fd)
			return nil, fmt.Errorf("%w: %s is owned by uid %d, not by %s", ErrUnsafeTarget, full, st.Uid, ownerRule(euid))
		}
		if st.Mode&0o002 != 0 {
			_ = unix.Close(fd)
			return nil, fmt.Errorf("%w: %s is world-writable (mode %04o)", ErrUnsafeTarget, full, st.Mode&0o7777)
		}
	}
	if fl, ferr := unix.FcntlInt(uintptr(fd), unix.F_GETFL, 0); ferr == nil {
		_, _ = unix.FcntlInt(uintptr(fd), unix.F_SETFL, fl&^unix.O_NONBLOCK)
	}
	if trunc {
		if err := unix.Ftruncate(fd, 0); err != nil {
			_ = unix.Close(fd)
			return nil, &os.PathError{Op: "truncate", Path: full, Err: err}
		}
	}
	return os.NewFile(uintptr(fd), full), nil
}

// tempName expands a CreateTemp-style pattern (the last '*' is replaced by a random
// string; without '*' the random string is appended).
func tempName(pattern string) (string, error) {
	var b [8]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	r := hex.EncodeToString(b[:])
	if i := strings.LastIndex(pattern, "*"); i >= 0 {
		return pattern[:i] + r + pattern[i+1:], nil
	}
	return pattern + r, nil
}

// createTempAt creates a new file (O_EXCL|O_NOFOLLOW, mode 0600) in the trusted
// directory, writes data, applies the owner (uid/gid < 0 = unchanged) and perm on
// the descriptor, and fsyncs it. On any failure the temp is unlinked.
func createTempAt(dir *os.File, pattern string, data []byte, perm os.FileMode, uid, gid int) (string, error) {
	dirfd := int(dir.Fd())
	for attempt := 0; ; attempt++ {
		name, err := tempName(pattern)
		if err != nil {
			return "", fmt.Errorf("temp name: %w", err)
		}
		if err := checkName(name); err != nil {
			return "", err
		}
		fd, err := unix.Openat(dirfd, name, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
		if errors.Is(err, unix.EEXIST) && attempt < 10 {
			continue
		}
		if err != nil {
			return "", fmt.Errorf("failed to create temp file in %s: %w", dir.Name(), err)
		}
		f := os.NewFile(uintptr(fd), filepath.Join(dir.Name(), name))
		fail := func(e error) (string, error) {
			_ = f.Close()
			_ = unix.Unlinkat(dirfd, name, 0)
			return "", e
		}
		if _, err := f.Write(data); err != nil {
			return fail(fmt.Errorf("failed to write data: %w", err))
		}
		if uid >= 0 || gid >= 0 {
			if err := f.Chown(uid, gid); err != nil {
				return fail(fmt.Errorf("failed to set owner: %w", err))
			}
		}
		if err := f.Chmod(perm); err != nil {
			return fail(fmt.Errorf("failed to chmod: %w", err))
		}
		if err := f.Sync(); err != nil {
			return fail(fmt.Errorf("failed to sync: %w", err))
		}
		if err := f.Close(); err != nil {
			_ = unix.Unlinkat(dirfd, name, 0)
			return "", fmt.Errorf("failed to close: %w", err)
		}
		return name, nil
	}
}

// syncDirFile fsyncs an open directory; EINVAL (no directory fsync on this
// filesystem) is not a durability failure.
func syncDirFile(d *os.File) error {
	if err := d.Sync(); err != nil && !errors.Is(err, unix.EINVAL) {
		return fmt.Errorf("fsync dir %s: %w", d.Name(), err)
	}
	return nil
}
