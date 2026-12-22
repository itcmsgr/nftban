// =============================================================================
// NFTBan v1.241 - FS-NOFOLLOW-001 contract of the internal/safety writers
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="fs_nofollow_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="Regression harness for the internal/safety writers (v1.241 FS-NOFOLLOW-001, owner Phase 0 B + harness C). Every writer (replace, create, append, stage, rename) is run against the same scenarios in isolated fixture directories only: a regular file is written; a planted symlink is never followed; a hardlinked victim is never modified; an unsafe parent (symlink, group- or world-writable, an ACL that lets another account write, owned by another account, unsafe ancestor) is refused with a specific reason and nothing is created; an ACL without effective write is accepted; an existing target with the wrong owner or mode is refused; a refused or failed write keeps the previous content; nothing partial is published; a repeated write is idempotent. Cases that need another account (chown to 65534) run only as root and skip otherwise."
// meta:input="temp dirs"
// meta:output="t.Fatal on contract violation"
// meta:depends="testing,os,path/filepath,errors,strings,golang.org/x/sys/unix"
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
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

// fsWriter is one write mechanism of the package, as the inventory classifies them.
type fsWriter struct {
	name string
	// write writes data to target and returns the error of the helper.
	write func(target string, data []byte) error
	// replaces: the mechanism publishes by rename instead of opening the final name, so
	// a hardlink at the final name is replaced (the linked inode is never written).
	replaces bool
}

func fsWriters() []fsWriter {
	return []fsWriter{
		{name: "WriteFileDurable", replaces: true, write: func(p string, d []byte) error { return WriteFileDurable(p, d, 0o640) }},
		{name: "SafeWriteFile", replaces: true, write: func(p string, d []byte) error { return SafeWriteFile(p, d, 0o640) }},
		{name: "SafeCreate", write: func(p string, d []byte) error {
			f, err := SafeCreate(p, 0o640)
			if err != nil {
				return err
			}
			_, werr := f.Write(d)
			cerr := f.Close()
			if werr != nil {
				return werr
			}
			return cerr
		}},
		{name: "SafeOpenFile(O_TRUNC)", write: func(p string, d []byte) error {
			f, err := SafeOpenFile(p, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o640)
			if err != nil {
				return err
			}
			_, werr := f.Write(d)
			cerr := f.Close()
			if werr != nil {
				return werr
			}
			return cerr
		}},
		{name: "SafeAppendFile", write: func(p string, d []byte) error { return SafeAppendFile(p, d, 0o640) }},
		{name: "StageFile+DurableRename", replaces: true, write: func(p string, d []byte) error {
			name, err := StageFile(filepath.Dir(p), "."+filepath.Base(p)+".stage-*", d, 0o640)
			if err != nil {
				return err
			}
			return DurableRename(name, p)
		}},
	}
}

// fixtureDir returns a fresh private directory (0700, owned by the test's euid).
func fixtureDir(t *testing.T) string {
	t.Helper()
	d := filepath.Join(t.TempDir(), "fx")
	if err := os.Mkdir(d, 0o700); err != nil {
		t.Fatalf("mkdir fixture: %v", err)
	}
	return d
}

func readOrEmpty(p string) string {
	b, err := os.ReadFile(p)
	if err != nil {
		return ""
	}
	return string(b)
}

func entries(t *testing.T, dir string) []string {
	t.Helper()
	ents, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("ReadDir %s: %v", dir, err)
	}
	var n []string
	for _, e := range ents {
		n = append(n, e.Name())
	}
	return n
}

func requireRefusal(t *testing.T, err error, sentinel error, reason string) {
	t.Helper()
	if err == nil {
		t.Fatalf("expected a refusal (%v: %s), got success", sentinel, reason)
	}
	if !errors.Is(err, sentinel) {
		t.Fatalf("refusal must wrap %v; got %v", sentinel, err)
	}
	if !strings.Contains(err.Error(), reason) {
		t.Fatalf("refusal must name the reason %q; got %v", reason, err)
	}
}

// 1. A regular file in a safe directory is written; repeated writes are idempotent.
func TestFSNoFollow_RegularFileAndIdempotent(t *testing.T) {
	for _, w := range fsWriters() {
		t.Run(w.name, func(t *testing.T) {
			dir := fixtureDir(t)
			target := filepath.Join(dir, "state")
			for i := 0; i < 2; i++ {
				if err := w.write(target, []byte("v1\n")); err != nil {
					t.Fatalf("write %d: %v", i, err)
				}
			}
			got := readOrEmpty(target)
			want := "v1\n"
			if w.name == "SafeAppendFile" {
				want = "v1\nv1\n"
			}
			if got != want {
				t.Fatalf("content = %q, want %q", got, want)
			}
			if n := entries(t, dir); len(n) != 1 {
				t.Fatalf("stray entries after write: %v", n)
			}
		})
	}
}

// 2. A symlink planted at the final name is never followed and never replaced: every
// writer refuses it with the reason, and the link's target keeps its content.
func TestFSNoFollow_PlantedSymlinkRefused(t *testing.T) {
	for _, w := range fsWriters() {
		t.Run(w.name, func(t *testing.T) {
			dir := fixtureDir(t)
			victim := filepath.Join(fixtureDir(t), "victim")
			if err := os.WriteFile(victim, []byte("victim\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			target := filepath.Join(dir, "state")
			if err := os.Symlink(victim, target); err != nil {
				t.Fatal(err)
			}
			err := w.write(target, []byte("ATTACK\n"))
			if got := readOrEmpty(victim); got != "victim\n" {
				t.Fatalf("symlink followed: victim now %q (err=%v)", got, err)
			}
			requireRefusal(t, err, ErrUnsafeTarget, "symlink")
			if fi, lerr := os.Lstat(target); lerr != nil || fi.Mode()&os.ModeSymlink == 0 {
				t.Fatalf("a refused write must leave the entry as it was: %v %v", fi, lerr)
			}
		})
	}
}

// 3. A hardlink to a file outside the directory is never written through.
func TestFSNoFollow_HardlinkVictimUntouched(t *testing.T) {
	for _, w := range fsWriters() {
		t.Run(w.name, func(t *testing.T) {
			dir := fixtureDir(t)
			victim := filepath.Join(fixtureDir(t), "victim")
			if err := os.WriteFile(victim, []byte("victim\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			target := filepath.Join(dir, "state")
			if err := os.Link(victim, target); err != nil {
				t.Skipf("cannot create a hardlink here: %v", err)
			}
			err := w.write(target, []byte("ATTACK\n"))
			if got := readOrEmpty(victim); got != "victim\n" {
				t.Fatalf("hardlink written through: victim now %q (err=%v)", got, err)
			}
			if !w.replaces {
				requireRefusal(t, err, ErrUnsafeTarget, "hard links")
			}
		})
	}
}

// 4. Unsafe parents are refused with a specific reason, nothing is created, and an
// existing target keeps its content.
func TestFSNoFollow_UnsafeParentRefused(t *testing.T) {
	type parentCase struct {
		name   string
		reason string
		root   bool // needs another account
		setup  func(t *testing.T, base string) (dir string, restore func())
	}
	cases := []parentCase{
		{name: "group-writable", reason: "group-writable", setup: func(t *testing.T, base string) (string, func()) {
			mustChmod(t, base, 0o770)
			return base, func() { mustChmod(t, base, 0o700) }
		}},
		{name: "world-writable", reason: "world-writable", setup: func(t *testing.T, base string) (string, func()) {
			mustChmod(t, base, 0o707)
			return base, func() { mustChmod(t, base, 0o700) }
		}},
		{name: "sticky-world-writable", reason: "world-writable", setup: func(t *testing.T, base string) (string, func()) {
			mustChmod(t, base, 0o1777)
			return base, func() { mustChmod(t, base, 0o700) }
		}},
		{name: "symlinked-dir", reason: "symlink", setup: func(t *testing.T, base string) (string, func()) {
			link := base + "-link"
			if err := os.Symlink(base, link); err != nil {
				t.Fatal(err)
			}
			return link, func() {}
		}},
		{name: "symlinked-ancestor", reason: "symlink", setup: func(t *testing.T, base string) (string, func()) {
			sub := filepath.Join(base, "sub")
			if err := os.MkdirAll(sub, 0o700); err != nil {
				t.Fatal(err)
			}
			link := base + "-anc"
			if err := os.Symlink(base, link); err != nil {
				t.Fatal(err)
			}
			return filepath.Join(link, "sub"), func() {}
		}},
		{name: "acl-named-user-write", reason: "group-writable", setup: aclSetup(0x02, 7)},
		{name: "acl-named-group-write", reason: "group-writable", setup: aclSetup(0x08, 7)},
		{name: "owned-by-another-account", reason: "not owned by", root: true, setup: func(t *testing.T, base string) (string, func()) {
			mustChown(t, base, 65534, 65534)
			return base, func() { mustChown(t, base, 0, 0) }
		}},
		{name: "ancestor-owned-by-another-account", reason: "not owned by", root: true, setup: func(t *testing.T, base string) (string, func()) {
			sub := filepath.Join(base, "sub")
			if err := os.MkdirAll(sub, 0o700); err != nil {
				t.Fatal(err)
			}
			mustChown(t, base, 65534, 65534)
			return sub, func() { mustChown(t, base, 0, 0) }
		}},
	}
	for _, pc := range cases {
		for _, w := range fsWriters() {
			t.Run(pc.name+"/"+w.name, func(t *testing.T) {
				if pc.root && os.Geteuid() != 0 {
					t.Skip("needs root to give the fixture to another account")
				}
				base := fixtureDir(t)
				seedDir := base
				if pc.name == "symlinked-ancestor" || pc.name == "ancestor-owned-by-another-account" {
					seedDir = filepath.Join(base, "sub")
					_ = os.Mkdir(seedDir, 0o700)
				}
				if err := os.WriteFile(filepath.Join(seedDir, "state"), []byte("previous\n"), 0o640); err != nil {
					t.Fatal(err)
				}
				dir, restore := pc.setup(t, base)
				defer restore()
				target := filepath.Join(dir, "state")
				err := w.write(target, []byte("NEW\n"))
				requireRefusal(t, err, ErrInsecureDirectory, pc.reason)
				restore()
				if got := readOrEmpty(filepath.Join(seedDir, "state")); got != "previous\n" {
					t.Fatalf("refused write changed the previous content: %q", got)
				}
				if n := entries(t, seedDir); len(n) != 1 {
					t.Fatalf("refused write left entries behind: %v", n)
				}
			})
		}
	}
}

// aclSetup gives uid or gid 65534 (tag 0x02 user, 0x08 group) the permission perm on the directory;
// the mask allows all of it, so an entry with w makes the group bits of the mode show w.
func aclSetup(tag, perm uint32) func(*testing.T, string) (string, func()) {
	return func(t *testing.T, base string) (string, func()) {
		setACL(t, base, tag, perm, perm)
		return base, func() { _ = unix.Removexattr(base, "system.posix_acl_access"); mustChmod(t, base, 0o700) }
	}
}

func setACL(t *testing.T, dir string, tag, perm, mask uint32) {
	t.Helper()
	const none = 0xffffffff
	ents := [][3]uint32{{0x01, 7, none}, {0x04, 5, none}, {0x08, perm, 65534}, {0x10, mask, none}, {0x20, 0, none}}
	if tag == 0x02 {
		ents = [][3]uint32{{0x01, 7, none}, {0x02, perm, 65534}, {0x04, 5, none}, {0x10, mask, none}, {0x20, 0, none}}
	}
	if err := unix.Setxattr(dir, "system.posix_acl_access", posixACL(ents), 0); err != nil {
		t.Skipf("POSIX ACLs not supported on this filesystem: %v", err)
	}
}

// 4b. A POSIX ACL without effective write does not stop a writer. NFTBan sets such an ACL itself:
// health fix gives the nftban-auditor group search permission on /etc/nftban.
func TestFSNoFollow_ACLWithoutWriteAccepted(t *testing.T) {
	for _, c := range []struct {
		name            string
		tag, perm, mask uint32
	}{
		{"named-group-r-x", 0x08, 5, 5},
		{"named-user-r-x", 0x02, 5, 5},
		{"named-group-rwx-mask-r-x", 0x08, 7, 5},
	} {
		for _, w := range fsWriters() {
			t.Run(c.name+"/"+w.name, func(t *testing.T) {
				dir := fixtureDir(t)
				setACL(t, dir, c.tag, c.perm, c.mask)
				target := filepath.Join(dir, "state")
				if err := w.write(target, []byte("NEW\n")); err != nil {
					t.Fatalf("refused: %v", err)
				}
				if got := readOrEmpty(target); got != "NEW\n" {
					t.Fatalf("content %q", got)
				}
			})
		}
	}
}

// 5. An existing target with the wrong owner or mode is refused, with the reason.
func TestFSNoFollow_WrongTargetPermsRefused(t *testing.T) {
	for _, w := range fsWriters() {
		if w.replaces {
			continue // rename-style writers replace the entry; they never open it
		}
		t.Run("world-writable/"+w.name, func(t *testing.T) {
			dir := fixtureDir(t)
			target := filepath.Join(dir, "state")
			if err := os.WriteFile(target, []byte("previous\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			mustChmod(t, target, 0o666)
			err := w.write(target, []byte("NEW\n"))
			requireRefusal(t, err, ErrUnsafeTarget, "world-writable")
			if got := readOrEmpty(target); got != "previous\n" {
				t.Fatalf("refused write changed the content: %q", got)
			}
		})
		t.Run("foreign-owner/"+w.name, func(t *testing.T) {
			if os.Geteuid() != 0 {
				t.Skip("needs root to give the fixture to another account")
			}
			dir := fixtureDir(t)
			target := filepath.Join(dir, "state")
			if err := os.WriteFile(target, []byte("previous\n"), 0o640); err != nil {
				t.Fatal(err)
			}
			mustChown(t, target, 65534, 65534)
			err := w.write(target, []byte("NEW\n"))
			requireRefusal(t, err, ErrUnsafeTarget, "owned by uid 65534")
			if got := readOrEmpty(target); got != "previous\n" {
				t.Fatalf("refused write changed the content: %q", got)
			}
		})
		t.Run("fifo/"+w.name, func(t *testing.T) {
			dir := fixtureDir(t)
			target := filepath.Join(dir, "state")
			if err := unix.Mkfifo(target, 0o600); err != nil {
				t.Skipf("mkfifo: %v", err)
			}
			err := w.write(target, []byte("NEW\n"))
			requireRefusal(t, err, ErrUnsafeTarget, "not a regular file")
		})
	}
}

// 6. The mode is applied on the descriptor and the owner can be set the same way.
func TestFSNoFollow_ModeAndOwnerOnDescriptor(t *testing.T) {
	dir := fixtureDir(t)
	target := filepath.Join(dir, "state")
	if err := WriteFileDurable(target, []byte("x"), 0o604); err != nil {
		t.Fatal(err)
	}
	fi, err := os.Stat(target)
	if err != nil || fi.Mode().Perm() != 0o604 {
		t.Fatalf("mode = %v (%v), want 0604", fi.Mode().Perm(), err)
	}
	if os.Geteuid() != 0 {
		t.Skip("owner change needs root")
	}
	if err := WriteFileDurableOwned(target, []byte("y"), 0o640, 0, 65534); err != nil {
		t.Fatal(err)
	}
	var st unix.Stat_t
	if err := unix.Lstat(target, &st); err != nil || st.Uid != 0 || st.Gid != 65534 || st.Mode&0o777 != 0o640 {
		t.Fatalf("owner/mode = %d:%d %o (%v), want 0:65534 0640", st.Uid, st.Gid, st.Mode&0o777, err)
	}
}

func mustChmod(t *testing.T, p string, m os.FileMode) {
	t.Helper()
	if err := os.Chmod(p, m); err != nil {
		t.Fatalf("chmod %s: %v", p, err)
	}
}

func mustChown(t *testing.T, p string, uid, gid int) {
	t.Helper()
	if err := os.Lchown(p, uid, gid); err != nil {
		t.Fatalf("chown %s: %v", p, err)
	}
}

// posixACL encodes a system.posix_acl_access xattr value (version 2) from
// {tag, perm, id} entries.
func posixACL(ents [][3]uint32) []byte {
	b := []byte{2, 0, 0, 0}
	for _, e := range ents {
		b = append(b, byte(e[0]), byte(e[0]>>8), byte(e[1]), byte(e[1]>>8),
			byte(e[2]), byte(e[2]>>8), byte(e[2]>>16), byte(e[2]>>24))
	}
	return b
}
