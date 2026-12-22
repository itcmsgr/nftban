// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="real_nofollow_v1241_test.go"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 FS-NOFOLLOW-001: RealExecutor mutating primitives split by target class. Fixture dirs under t.TempDir only (no real system path is written). A planted link is refused and its destination untouched (WriteFileAtomic through a linked directory, MkdirAll through a linked component, Chmod/Chown through a linked file, Rename onto a link); a group-writable target directory is refused with the path and the reason; regular operations work; PendingD13Dirs equals the nftban-owned or group-writable subset of fhs.RequiredDirs."
// meta:inventory.files="internal/installer/executor/real_nofollow_v1241_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""

package executor_test

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/fhs"
	"github.com/itcmsgr/nftban/internal/safety"
)

// fixture returns a work dir and a separate victim dir, both 0700 under t.TempDir.
func fixture(t *testing.T) (work, victim string) {
	t.Helper()
	base := t.TempDir()
	work, victim = filepath.Join(base, "work"), filepath.Join(base, "victim")
	for _, d := range []string{work, victim} {
		if err := os.Mkdir(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	return work, victim
}

func TestRealExecNoFollow_WriteThroughLinkedDirRefused(t *testing.T) {
	work, victim := fixture(t)
	if err := os.Symlink(victim, filepath.Join(work, "d")); err != nil {
		t.Fatal(err)
	}
	err := (&executor.RealExecutor{}).WriteFileAtomic(filepath.Join(work, "d", "f.conf"), []byte("x\n"), 0o640)
	if err == nil || !strings.Contains(err.Error(), "symlink") {
		t.Fatalf("want a symlink refusal, got %v", err)
	}
	if _, serr := os.Lstat(filepath.Join(victim, "f.conf")); !os.IsNotExist(serr) {
		t.Fatalf("victim dir was written (stat err %v)", serr)
	}
}

func TestRealExecNoFollow_MkdirThroughLinkedComponentRefused(t *testing.T) {
	work, victim := fixture(t)
	if err := os.Symlink(victim, filepath.Join(work, "a")); err != nil {
		t.Fatal(err)
	}
	err := (&executor.RealExecutor{}).MkdirAll(filepath.Join(work, "a", "b"), 0o750)
	if err == nil || !strings.Contains(err.Error(), "symlink") {
		t.Fatalf("want a symlink refusal, got %v", err)
	}
	if _, serr := os.Lstat(filepath.Join(victim, "b")); !os.IsNotExist(serr) {
		t.Fatalf("directory created inside the victim (stat err %v)", serr)
	}
}

func TestRealExecNoFollow_ChmodChownThroughLinkRefused(t *testing.T) {
	work, victim := fixture(t)
	vf := filepath.Join(victim, "secret")
	if err := os.WriteFile(vf, []byte("v\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(work, "link")
	if err := os.Symlink(vf, link); err != nil {
		t.Fatal(err)
	}
	x := &executor.RealExecutor{}
	if err := x.Chmod(link, 0o644); err == nil || !strings.Contains(err.Error(), "symlink") {
		t.Fatalf("Chmod: want a symlink refusal, got %v", err)
	}
	if fi, _ := os.Stat(vf); fi.Mode().Perm() != 0o600 {
		t.Fatalf("victim mode changed to %o", fi.Mode().Perm())
	}
	if err := x.Chown(link, os.Getuid(), os.Getgid()); err == nil || !strings.Contains(err.Error(), "symlink") {
		t.Fatalf("Chown: want a symlink refusal, got %v", err)
	}
}

func TestRealExecNoFollow_RenameOntoLinkRefused(t *testing.T) {
	work, victim := fixture(t)
	vf := filepath.Join(victim, "keep")
	if err := os.WriteFile(vf, []byte("keep\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(vf, filepath.Join(work, "dst")); err != nil {
		t.Fatal(err)
	}
	src := filepath.Join(work, "src")
	if err := os.WriteFile(src, []byte("new\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := (&executor.RealExecutor{}).Rename(src, filepath.Join(work, "dst")); err == nil || !strings.Contains(err.Error(), "symlink") {
		t.Fatalf("want a symlink refusal, got %v", err)
	}
	if fi, err := os.Lstat(filepath.Join(work, "dst")); err != nil || fi.Mode()&os.ModeSymlink == 0 {
		t.Fatalf("the planted link was replaced (%v)", err)
	}
	if b, _ := os.ReadFile(vf); string(b) != "keep\n" {
		t.Fatalf("victim content changed: %q", b)
	}
}

func TestRealExecNoFollow_GroupWritableDirRefusedWithReason(t *testing.T) {
	work, _ := fixture(t)
	if err := os.Chmod(work, 0o770); err != nil {
		t.Fatal(err)
	}
	err := (&executor.RealExecutor{}).WriteFileAtomic(filepath.Join(work, "f.conf"), []byte("x\n"), 0o640)
	if err == nil || !strings.Contains(err.Error(), work) || !strings.Contains(err.Error(), "group-writable") {
		t.Fatalf("want a refusal naming %s and group-writable, got %v", work, err)
	}
}

func TestRealExecNoFollow_RegularOperationsWork(t *testing.T) {
	work, _ := fixture(t)
	x := &executor.RealExecutor{}
	d := filepath.Join(work, "sub", "dir")
	if err := x.MkdirAll(d, 0o750); err != nil {
		t.Fatal(err)
	}
	f := filepath.Join(d, "f.conf")
	if err := x.WriteFileAtomic(f, []byte("a\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	if err := x.WriteFileAtomic(f, []byte("b\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(f); string(b) != "b\n" {
		t.Fatalf("content %q", b)
	}
	if err := x.Chmod(f, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := x.Chmod(d, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := x.Chown(f, os.Getuid(), os.Getgid()); err != nil {
		t.Fatal(err)
	}
	g := filepath.Join(d, "g.conf")
	if err := x.Rename(f, g); err != nil {
		t.Fatal(err)
	}
	fi, err := os.Stat(g)
	if err != nil || fi.Mode().Perm() != 0o600 {
		t.Fatalf("renamed file: %v %v", fi, err)
	}
	if di, _ := os.Stat(d); di.Mode().Perm() != 0o700 {
		t.Fatalf("dir mode %o", di.Mode().Perm())
	}
}

// PendingD13Dirs must be exactly the RequiredDirs entries whose owner user is not root or
// whose mode is group/world-writable: a new nftban-owned directory cannot reach the
// unchanged MkdirAll without being listed, and a root-owned one cannot hide there.
func TestRealExecPendingD13DirsParity(t *testing.T) {
	var want []string
	for _, d := range fhs.RequiredDirs {
		user := "root"
		if d.Owner != "" {
			user = strings.SplitN(d.Owner, ":", 2)[0]
		}
		if user != "root" || d.Mode&0o022 != 0 {
			want = append(want, d.Path)
		}
	}
	got := append([]string(nil), executor.PendingD13Dirs...)
	sort.Strings(want)
	sort.Strings(got)
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("PendingD13Dirs differs from the N subset of fhs.RequiredDirs\n got: %v\nwant: %v", got, want)
	}
}

const polkitDir = "/etc/polkit-1/rules.d"

var polkitRules = []string{"10-nftban-systemd.rules", "20-nftban-auditor.rules"}

// The EL9 polkit package owns /etc/polkit-1/rules.d as polkitd:root 0700, so the strict writer
// refuses it. The child process runs in a chroot under t.TempDir, so these paths never name the
// host's directory. As root the fixture is foreign-owned 0700 (the EL9 shape); without root it
// runs in a user namespace with a group-writable directory, which the strict writer also refuses.
func TestRealExecPolkitRules_ExactFilesOnly(t *testing.T) {
	if root := os.Getenv("NFTBAN_TEST_POLKIT_ROOT"); root != "" {
		polkitChild(t, root)
		return
	}
	root := t.TempDir()
	if err := os.Chmod(root, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(root+polkitDir, 0o755); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(os.Args[0], "-test.run=^TestRealExecPolkitRules_ExactFilesOnly$", "-test.v")
	cmd.Env = append(os.Environ(), "NFTBAN_TEST_POLKIT_ROOT="+root)
	if os.Geteuid() == 0 {
		if err := os.Chown(root+polkitDir, 65534, 0); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(root+polkitDir, 0o700); err != nil {
			t.Fatal(err)
		}
	} else {
		if err := os.Chmod(root+polkitDir, 0o770); err != nil {
			t.Fatal(err)
		}
		cmd.SysProcAttr = &syscall.SysProcAttr{
			Cloneflags:  syscall.CLONE_NEWUSER,
			UidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: os.Getuid(), Size: 1}},
			GidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: os.Getgid(), Size: 1}},
		}
	}
	out, err := cmd.CombinedOutput()
	if strings.Contains(string(out), "NO_CHROOT") || (err != nil && len(out) == 0) {
		t.Skipf("no root and no usable user namespace here: %v %s", err, out)
	}
	if err != nil {
		t.Fatalf("%v\n%s", err, out)
	}
	t.Logf("%s", out)
}

// Without root nothing can be written to the host's directory; the error shows which writer the
// path was sent to. This arm also runs where user namespaces are restricted.
func TestRealExecPolkitRules_Routing(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root would write to the host; TestRealExecPolkitRules_ExactFilesOnly covers it")
	}
	const byName = "create temp for "
	x := &executor.RealExecutor{}
	for _, name := range polkitRules {
		p := filepath.Join(polkitDir, name)
		if err := x.WriteFileAtomic(p, nil, 0o644); err == nil || !strings.HasPrefix(err.Error(), byName+p) {
			t.Errorf("%s: want the by-name writer, got %v", p, err)
		}
	}
	for _, name := range []string{"99-other.rules", "30-nftban-other.rules", "sub/10-nftban-systemd.rules"} {
		p := filepath.Join(polkitDir, name)
		if err := x.WriteFileAtomic(p, nil, 0o644); err == nil || strings.HasPrefix(err.Error(), byName) {
			t.Errorf("%s: want the strict writer, got %v", p, err)
		}
	}
}

func polkitChild(t *testing.T, root string) {
	if err := syscall.Chroot(root); err != nil {
		t.Fatalf("NO_CHROOT: %v", err)
	}
	if err := os.Chdir("/"); err != nil {
		t.Fatal(err)
	}
	x := &executor.RealExecutor{}
	if err := x.MkdirAll(polkitDir, 0o755); err != nil {
		t.Errorf("MkdirAll %s: %v", polkitDir, err)
	}
	for _, name := range polkitRules {
		p := filepath.Join(polkitDir, name)
		if err := x.WriteFileAtomic(p, []byte("rule\n"), 0o644); err != nil {
			t.Errorf("WriteFileAtomic %s: %v", p, err)
			continue
		}
		if fi, err := os.Lstat(p); err != nil || fi.Mode() != 0o644 {
			t.Errorf("%s: want a regular file 0644, got %v %v", p, fi, err)
		}
	}
	for _, name := range []string{"99-other.rules", "30-nftban-other.rules", "10-nftban-systemd.rules.bak"} {
		p := filepath.Join(polkitDir, name)
		if err := x.WriteFileAtomic(p, []byte("x\n"), 0o644); !errors.Is(err, safety.ErrInsecureDirectory) {
			t.Errorf("%s: want a refusal, got %v", p, err)
		}
		if _, err := os.Lstat(p); !os.IsNotExist(err) {
			t.Errorf("%s was written", p)
		}
	}
	if err := x.MkdirAll(polkitDir+"/sub", 0o755); !errors.Is(err, safety.ErrInsecureDirectory) {
		t.Errorf("MkdirAll below %s: want a refusal, got %v", polkitDir, err)
	}
}
