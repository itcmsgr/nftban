// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-executor-setdir"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="Create a directory and set its owner and mode through a descriptor; a link or a non-directory in the path is refused"
// meta:inventory.files="internal/installer/executor/setdir_v1241.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package executor

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

// ErrNotPlainDirectory: a component of the path is a link or is not a directory.
var ErrNotPlainDirectory = errors.New("a path component is a link or not a directory; not changed")

// setDirBases are the system directories SetDir starts from. They are opened by name (a host
// may relocate them) and must belong to root. Every component below them is opened from its
// parent's descriptor and must be a real directory.
var setDirBases = []string{"/etc", "/usr/lib", "/usr/sbin", "/usr/share", "/var/lib", "/var/log", "/var/cache", "/run"}

// SetDir sets owner ("user:group") and mode (chmod bits, setgid included) of the directory at
// path, through a descriptor of that directory. With create, missing components are created;
// without it a missing directory returns an error matching fs.ErrNotExist.
func (r *RealExecutor) SetDir(path, owner string, mode uint32, create bool) error {
	uid, gid, err := lookupOwner(owner)
	if err != nil {
		return err
	}
	clean := filepath.Clean(path)
	for _, base := range setDirBases {
		if rel, ok := strings.CutPrefix(clean, base+"/"); ok {
			fd, err := openDirBelow(base, 0, rel, mode, create)
			if err != nil {
				return err
			}
			defer func() { _ = unix.Close(fd) }()
			return setOwnerMode(fd, clean, uid, gid, mode)
		}
	}
	return fmt.Errorf("%s: not below a known system directory; not changed", path)
}

// openDirBelow walks rel from base, which must be owned by baseUID, and returns a descriptor
// of the last directory; with rel empty, a path-only descriptor of base.
func openDirBelow(base string, baseUID uint32, rel string, mode uint32, create bool) (int, error) {
	fd, err := unix.Open(base, unix.O_PATH|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return -1, &os.PathError{Op: "open", Path: base, Err: err}
	}
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		_ = unix.Close(fd)
		return -1, &os.PathError{Op: "stat", Path: base, Err: err}
	}
	if st.Uid != baseUID {
		_ = unix.Close(fd)
		return -1, fmt.Errorf("%s: owned by uid %d, expected %d; nothing below it changed", base, st.Uid, baseUID)
	}

	if rel == "" {
		return fd, nil
	}
	names := strings.Split(rel, "/")
	at := base
	for i, name := range names {
		at = filepath.Join(at, name)
		flags := unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC
		if i == len(names)-1 {
			flags |= unix.O_RDONLY // fchown/fchmod need a real descriptor, not O_PATH
		} else {
			flags |= unix.O_PATH
		}
		next, err := unix.Openat(fd, name, flags, 0)
		if errors.Is(err, unix.ENOENT) && create {
			if mkErr := unix.Mkdirat(fd, name, mode&0o777); mkErr != nil && !errors.Is(mkErr, unix.EEXIST) {
				_ = unix.Close(fd)
				return -1, &os.PathError{Op: "mkdir", Path: at, Err: mkErr}
			}
			next, err = unix.Openat(fd, name, flags, 0)
		}
		_ = unix.Close(fd)
		if errors.Is(err, unix.ENOTDIR) || errors.Is(err, unix.ELOOP) {
			return -1, fmt.Errorf("%s: %w", at, ErrNotPlainDirectory)
		}
		if err != nil {
			return -1, &os.PathError{Op: "open", Path: at, Err: err}
		}
		fd = next
	}
	return fd, nil
}

// setOwnerMode changes only what differs: an unconditional change moves the ctime every run.
func setOwnerMode(fd int, at string, uid, gid int, mode uint32) error {
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return &os.PathError{Op: "stat", Path: at, Err: err}
	}
	if int64(st.Uid) != int64(uid) || int64(st.Gid) != int64(gid) {
		if err := unix.Fchown(fd, uid, gid); err != nil {
			return &os.PathError{Op: "chown", Path: at, Err: err}
		}
	}
	if st.Mode&0o7777 != mode {
		if err := unix.Fchmod(fd, mode); err != nil {
			return &os.PathError{Op: "chmod", Path: at, Err: err}
		}
	}
	return nil
}

// lookupOwner resolves "user:group" to numeric ids.
func lookupOwner(owner string) (uid, gid int, err error) {
	name, group, ok := strings.Cut(owner, ":")
	if !ok {
		return 0, 0, fmt.Errorf("owner %q is not user:group", owner)
	}
	u, err := user.Lookup(name)
	if err != nil {
		return 0, 0, err
	}
	g, err := user.LookupGroup(group)
	if err != nil {
		return 0, 0, err
	}
	if uid, err = strconv.Atoi(u.Uid); err != nil {
		return 0, 0, fmt.Errorf("uid of %s: %w", name, err)
	}
	if gid, err = strconv.Atoi(g.Gid); err != nil {
		return 0, 0, fmt.Errorf("gid of %s: %w", group, err)
	}
	return uid, gid, nil
}

// SetDirFiles sets owner and mode of the regular files directly in the directory at path, each
// through its own descriptor. Links, files with more than one name and anything else that is not
// a regular file are left as they are. A missing directory returns fs.ErrNotExist.
func (r *RealExecutor) SetDirFiles(path, owner string, mode uint32) error {
	uid, gid, err := lookupOwner(owner)
	if err != nil {
		return err
	}
	clean := filepath.Clean(path)
	for _, base := range setDirBases {
		if rel, ok := strings.CutPrefix(clean, base+"/"); ok {
			fd, err := openDirBelow(base, 0, rel, 0, false)
			if err != nil {
				return err
			}
			return setFilesOwnerMode(fd, clean, uid, gid, mode)
		}
	}
	return fmt.Errorf("%s: not below a known system directory; not changed", path)
}

// SetFile sets owner and mode of one regular file through its descriptor, only where they differ
// (changing the owner removes a file capability). A missing file returns fs.ErrNotExist.
func (r *RealExecutor) SetFile(path, owner string, mode uint32) error {
	uid, gid, err := lookupOwner(owner)
	if err != nil {
		return err
	}
	clean := filepath.Clean(path)
	for _, base := range setDirBases {
		if rel, ok := strings.CutPrefix(clean, base+"/"); ok {
			dir, name := filepath.Split(rel)
			dirfd, err := openDirBelow(base, 0, strings.TrimSuffix(dir, "/"), 0, false)
			if err != nil {
				return err
			}
			defer func() { _ = unix.Close(dirfd) }()
			return setFileOwnerMode(dirfd, name, clean, uid, gid, mode)
		}
	}
	return fmt.Errorf("%s: not below a known system directory; not changed", path)
}

func setFileOwnerMode(dirfd int, name, at string, uid, gid int, mode uint32) error {
	fd, err := unix.Openat(dirfd, name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return &os.PathError{Op: "open", Path: at, Err: err}
	}
	defer func() { _ = unix.Close(fd) }()
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return &os.PathError{Op: "stat", Path: at, Err: err}
	}
	if st.Mode&unix.S_IFMT != unix.S_IFREG {
		return fmt.Errorf("%s: not a regular file; not changed", at)
	}
	return setOwnerMode(fd, at, uid, gid, mode)
}

// setFilesOwnerMode takes ownership of dirfd and closes it.
func setFilesOwnerMode(dirfd int, at string, uid, gid int, mode uint32) error {
	dir := os.NewFile(uintptr(dirfd), at)
	defer func() { _ = dir.Close() }()
	names, err := dir.Readdirnames(-1)
	if err != nil {
		return err
	}
	var errs []error
	for _, name := range names {
		// O_NONBLOCK: a FIFO must not block the open.
		fd, err := unix.Openat(dirfd, name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
		if err != nil {
			if !errors.Is(err, unix.ELOOP) && !errors.Is(err, unix.ENXIO) && !errors.Is(err, unix.ENOENT) {
				errs = append(errs, &os.PathError{Op: "open", Path: filepath.Join(at, name), Err: err})
			}
			continue
		}
		var st unix.Stat_t
		if err = unix.Fstat(fd, &st); err == nil && st.Mode&unix.S_IFMT == unix.S_IFREG && st.Nlink == 1 {
			err = setOwnerMode(fd, filepath.Join(at, name), uid, gid, mode)
		}
		_ = unix.Close(fd)
		if err != nil {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

// SetDirFiles (mock) records one "setdirfiles" command.
func (m *MockExecutor) SetDirFiles(path, owner string, mode uint32) error {
	if !m.FileExists(path) {
		return &os.PathError{Op: "open", Path: path, Err: fs.ErrNotExist}
	}
	if res := m.Run("setdirfiles", owner, fmt.Sprintf("%04o", mode), path); res.ExitCode != 0 {
		return fmt.Errorf("setdirfiles %s: %s", path, res.Stderr)
	}
	return nil
}

// SetDir (mock) records the directory and one chown and one chmod command, so tests can assert
// the owner and mode requested for each path.
func (m *MockExecutor) SetDir(path, owner string, mode uint32, create bool) error {
	if create {
		if err := m.MkdirAll(path, os.FileMode(mode)); err != nil {
			return err
		}
	} else if !m.FileExists(path) {
		return &os.PathError{Op: "open", Path: path, Err: fs.ErrNotExist}
	}
	return m.recordOwnerMode(path, owner, mode)
}

// SetFile (mock) records the same two commands for a file that exists.
func (m *MockExecutor) SetFile(path, owner string, mode uint32) error {
	if !m.FileExists(path) {
		return &os.PathError{Op: "open", Path: path, Err: fs.ErrNotExist}
	}
	return m.recordOwnerMode(path, owner, mode)
}

func (m *MockExecutor) recordOwnerMode(path, owner string, mode uint32) error {
	for _, args := range [][]string{{"chown", owner, path}, {"chmod", fmt.Sprintf("%04o", mode), path}} {
		if res := m.Run(args[0], args[1:]...); res.ExitCode != 0 {
			return fmt.Errorf("%s %s: %s", args[0], path, res.Stderr)
		}
	}
	return nil
}
