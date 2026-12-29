// =============================================================================
// NFTBan v1.73 - Installer Real Executor
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-executor-real"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-04"
// meta:description="Production executor using os/exec and syscalls"
// meta:inventory.files="internal/installer/executor/real.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package executor

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/itcmsgr/nftban/internal/safety"
)

// defaultTimeout for commands without an explicit timeout.
const defaultTimeout = 30 * time.Second

// RealExecutor implements Executor using real system calls.
type RealExecutor struct{}

var _ Executor = (*RealExecutor)(nil)

func (r *RealExecutor) Run(name string, args ...string) Result {
	return r.RunTimeout(defaultTimeout, name, args...)
}

func (r *RealExecutor) RunContext(ctx context.Context, name string, args ...string) Result {
	return r.runInput(ctx, nil, name, args...)
}

// runInput is RunContext with input on the command's stdin (nil: no stdin).
func (r *RealExecutor) runInput(ctx context.Context, input []byte, name string, args ...string) Result {
	cmd := exec.CommandContext(ctx, name, args...)
	if input != nil {
		cmd.Stdin = bytes.NewReader(input)
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	err := cmd.Run()
	// ⛔ Ask the CONTEXT, not the exit code. A process killed on deadline reports
	// ExitCode -1, which is also what "binary not found" reports — the exit code
	// alone cannot tell those apart, and collapsing them is how a killed
	// convergence came to look like a completed one.
	timedOut := errors.Is(ctx.Err(), context.DeadlineExceeded)
	exitCode := 0
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			exitCode = exitErr.ExitCode()
		} else {
			// Command not found, permission denied, etc.
			return Result{ExitCode: -1, Stdout: stdout.String(), Stderr: err.Error(), TimedOut: timedOut}
		}
	}
	return Result{ExitCode: exitCode, Stdout: stdout.String(), Stderr: stderr.String(), TimedOut: timedOut}
}

func (r *RealExecutor) RunTimeout(timeout time.Duration, name string, args ...string) Result {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	return r.RunContext(ctx, name, args...)
}

func (r *RealExecutor) ReadFile(path string) ([]byte, error) {
	return os.ReadFile(path)
}

// v1.241 FS-NOFOLLOW-001: the mutating primitives split by TARGET CLASS (inventory v4).
//
//   R  root-owned target directory (not group/world-writable): through internal/safety
//      (descriptor walk, O_NOFOLLOW, O_EXCL temp, fsync; a planted link or an unsafe
//      directory is refused with the path and the reason, never repaired).
//   N  nftban-owned (or group-writable) directory: unchanged code, pending owner decision D13.
//   T  third-party or world-writable directory: unchanged code, pending its own decision.
//
// N and T are listed by exact path below, so nothing new joins the unchanged code
// silently: any other target takes the R path and is refused if it is not root-owned.

// polkitRulesDir is class T: on EL9 the polkit package owns it as polkitd:root 0700, so the
// R path would refuse the two rule files a source install places there. Trust boundary: the
// polkitd account, which already controls every rule in this directory.
const polkitRulesDir = "/etc/polkit-1/rules.d"

// WriteFileAtomic writes path through safety.WriteFileDurable, except the exact
// N/T targets below, which keep the unchanged temp+rename (writeFileByName).
func (r *RealExecutor) WriteFileAtomic(path string, data []byte, perm os.FileMode) error {
	switch filepath.Clean(path) {
	case "/run/nftban/install_failed": // N: fhs.InstallFailedMarker (/run/nftban nftban:nftban), D13
		return writeFileByName("/run/nftban/install_failed", data, perm)
	case "/usr/local/directadmin/data/admin/services.status": // T: DirectAdmin-owned directory
		return writeFileByName("/usr/local/directadmin/data/admin/services.status", data, perm)
	case polkitRulesDir + "/10-nftban-systemd.rules": // T
		return writeFileByName(polkitRulesDir+"/10-nftban-systemd.rules", data, perm)
	case polkitRulesDir + "/20-nftban-auditor.rules": // T
		return writeFileByName(polkitRulesDir+"/20-nftban-auditor.rules", data, perm)
	}
	return safety.WriteFileDurable(path, data, perm)
}

// writeFileByName is the pre-v1.241 WriteFileAtomic body, kept only for the N/T targets.
func writeFileByName(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".nftban-installer-*.tmp")
	if err != nil {
		return fmt.Errorf("create temp for %s: %w", path, err)
	}
	tmpName := tmp.Name()

	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		os.Remove(tmpName)
		return fmt.Errorf("write temp for %s: %w", path, err)
	}
	if err := tmp.Chmod(perm); err != nil {
		tmp.Close()
		os.Remove(tmpName)
		return fmt.Errorf("chmod temp for %s: %w", path, err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return fmt.Errorf("sync temp for %s: %w", path, err)
	}
	if err := tmp.Close(); err != nil {
		os.Remove(tmpName)
		return fmt.Errorf("close temp for %s: %w", path, err)
	}
	return os.Rename(tmpName, path)
}

func (r *RealExecutor) FileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// PendingD13Dirs are the fhs.RequiredDirs entries that are nftban-owned or group-writable
// (class N): fhs.EnsureDirectories creates them by name until D13 decides how root writes
// there (installer owner/mode calls: lane/v1241-fhs-dirs-nofollow). A parity test keeps this list equal to that subset of fhs.RequiredDirs.
var PendingD13Dirs = []string{
	"/var/lib/nftban/banned",
	"/var/lib/nftban/whitelist",
	"/var/lib/nftban/reports",
	"/var/lib/nftban/reports/baseline",
	"/var/lib/nftban/reports/auditors",
	"/var/lib/nftban/reports/watchdog",
	"/var/lib/nftban/reports/archive",
	"/var/lib/nftban/community",
	"/var/lib/nftban/config",
	"/var/lib/nftban/metrics",
	"/var/lib/nftban/snapshots",
	"/var/lib/nftban/queue",
	"/var/lib/nftban/queue/pending",
	"/var/lib/nftban/queue/work",
	"/var/lib/nftban/queue/dlq",
	"/var/lib/nftban/mailspool",
	"/var/lib/nftban/botguard",
	"/var/lib/nftban/tunnel",
	"/var/lib/nftban/login",
	"/var/lib/nftban/portscan",
	"/var/lib/nftban/staging",
	"/var/lib/nftban/watchdog",
	"/var/log/nftban",
	"/var/log/nftban/reports",
	"/var/log/nftban/watchdog",
	"/var/log/nftban/rbl",
	"/var/log/nftban/botguard",
	"/var/log/nftban/metrics",
	"/var/log/nftban/soak",
	"/var/cache/nftban",
	"/var/cache/nftban/health",
	"/run/nftban",
	"/var/lib/node_exporter/textfile_collector",
}

// MkdirAll creates path through safety.SafeMkdirAll (by descriptor, never through a
// symlink; the result must be root-owned and not group/world-writable), except the
// exact class-N directories and polkitRulesDir, which keep os.MkdirAll (D13).
func (r *RealExecutor) MkdirAll(path string, perm os.FileMode) error {
	clean := filepath.Clean(path)
	for _, d := range PendingD13Dirs {
		if clean == d {
			return os.MkdirAll(clean, perm)
		}
	}
	if clean == polkitRulesDir {
		return os.MkdirAll(polkitRulesDir, perm)
	}
	return safety.SafeMkdirAll(path, perm)
}

// openNoFollow opens path for a metadata change: the parent must pass
// safety.ValidateDirectory (root-owned chain, no symlink, not group/world-writable) and
// the last component is opened O_NOFOLLOW, so the change lands on that inode only.
func openNoFollow(path string) (*os.File, error) {
	if err := safety.ValidateDirectory(filepath.Dir(path)); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(filepath.Clean(path), os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0) // #nosec G304 -- parent validated; read-only open for fchown/fchmod
	if err != nil {
		if errors.Is(err, syscall.ELOOP) {
			return nil, fmt.Errorf("%w: %s is a symlink", safety.ErrSymlinkDetected, path)
		}
		return nil, err
	}
	return f, nil
}

// Chown changes the owner of path by descriptor (fchown) after openNoFollow.
func (r *RealExecutor) Chown(path string, uid, gid int) error {
	f, err := openNoFollow(path)
	if err != nil {
		return err
	}
	defer f.Close()
	return f.Chown(uid, gid)
}

// Chmod changes the mode of path by descriptor (fchmod) after openNoFollow.
func (r *RealExecutor) Chmod(path string, perm os.FileMode) error {
	f, err := openNoFollow(path)
	if err != nil {
		return err
	}
	defer f.Close()
	return f.Chmod(perm)
}

func (r *RealExecutor) Remove(path string) error {
	return os.Remove(path)
}

// Rename atomically renames oldpath to newpath via safety.DurableRename (v1.241; was os.Rename). Same-
// filesystem semantics; cross-filesystem renames will return an error
// per the os.Rename contract (the caller must ensure same-FS).
//
// Added in PR-26-code-B per §43.2: replaces the prior Run("mv", ...)
// indirection used by restore_deps_csf.go's A.3 step. Routing through
// os.Rename (rather than shelling to mv) avoids a process spawn and
// gives a typed error path consistent with WriteFileAtomic.
func (r *RealExecutor) Rename(oldpath, newpath string) error {
	// v1.241: both parents opened by descriptor under the ValidateDirectory rules; a
	// symlink at newpath is refused; the destination directory is fsync'd.
	return safety.DurableRename(oldpath, newpath)
}

// Stat returns FileMeta (mode/uid/gid/size) via os.Stat +
// syscall.Stat_t. Read-only introspection. Added in PR-26-code-C
// for the CSF cron-backup manifest writer + reader.
//
// On non-POSIX hosts (Windows), uid/gid extraction would not work as
// written; the production target is Linux only, so this is acceptable.
func (r *RealExecutor) Stat(path string) (FileMeta, error) {
	fi, err := os.Stat(path)
	if err != nil {
		return FileMeta{}, err
	}
	meta := FileMeta{
		Mode: fi.Mode().Perm(),
		Size: fi.Size(),
	}
	if sys, ok := fi.Sys().(*syscall.Stat_t); ok {
		meta.UID = int(sys.Uid)
		meta.GID = int(sys.Gid)
	}
	return meta, nil
}

// --- nftables ---

func (r *RealExecutor) NftTableExists(family, table string) bool {
	res := r.Run("nft", "list", "table", family, table)
	return res.ExitCode == 0
}

func (r *RealExecutor) NftListSet(family, table, set string) (string, error) {
	res := r.Run("nft", "list", "set", family, table, set)
	if res.ExitCode != 0 {
		return "", fmt.Errorf("nft list set %s %s %s: %s", family, table, set, strings.TrimSpace(res.Stderr))
	}
	return res.Stdout, nil
}

func (r *RealExecutor) NftAddElement(family, table, set string, element string) error {
	res := r.Run("nft", "add", "element", family, table, set, "{ "+element+" }")
	if res.ExitCode != 0 {
		return fmt.Errorf("nft add element: %s", strings.TrimSpace(res.Stderr))
	}
	return nil
}

func (r *RealExecutor) NftDeleteTable(family, table string) error {
	res := r.Run("nft", "delete", "table", family, table)
	if res.ExitCode != 0 {
		// Ignore "no such table" — expected for cleanup
		if strings.Contains(res.Stderr, "No such") || strings.Contains(res.Stderr, "does not exist") {
			return nil
		}
		return fmt.Errorf("nft delete table %s %s: %s", family, table, strings.TrimSpace(res.Stderr))
	}
	return nil
}

// NftCheck validates configContent with `nft -c -f -` (the text on stdin). v1.241 (D21):
// it no longer writes the text to a temporary .nft file in /tmp first.
func (r *RealExecutor) NftCheck(configContent string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	res := r.runInput(ctx, []byte(configContent), "nft", "-c", "-f", "-")
	if res.ExitCode != 0 {
		return fmt.Errorf("nft syntax check failed: %s", strings.TrimSpace(res.Stderr))
	}
	return nil
}

// NftLoad loads content into the kernel with `nft -f -` (the text on stdin, one nft
// transaction). No file is written, so no name can be planted or re-pointed before nft
// reads it as root.
func (r *RealExecutor) NftLoad(content string) error {
	ctx, cancel := context.WithTimeout(context.Background(), defaultTimeout)
	defer cancel()
	res := r.runInput(ctx, []byte(content), "nft", "-f", "-")
	if res.ExitCode != 0 {
		return fmt.Errorf("nft load failed: %s", strings.TrimSpace(res.Stderr))
	}
	return nil
}

// --- systemd ---

func (r *RealExecutor) ServiceActive(unit string) bool {
	// In a chroot systemctl ignores is-active: it prints nothing and exits 0 for every unit.
	res := r.Run("systemctl", "is-active", unit)
	return res.ExitCode == 0 && strings.TrimSpace(res.Stdout) != ""
}

func (r *RealExecutor) ServiceEnabled(unit string) bool {
	res := r.Run("systemctl", "is-enabled", "--quiet", unit)
	return res.ExitCode == 0
}

func (r *RealExecutor) ServiceEnable(unit string) error {
	res := r.Run("systemctl", "enable", unit)
	if res.ExitCode != 0 {
		return fmt.Errorf("systemctl enable %s: %s", unit, strings.TrimSpace(res.Stderr))
	}
	return nil
}

func (r *RealExecutor) ServiceStart(unit string) error {
	res := r.RunTimeout(60*time.Second, "systemctl", "start", unit)
	if res.ExitCode != 0 {
		return fmt.Errorf("systemctl start %s: %s", unit, strings.TrimSpace(res.Stderr))
	}
	return nil
}

// serviceStopTimeout is longer than the stop limit of every unit we stop (TimeoutStopSec 30 s in
// our units, 90 s by default in systemd). At its limit systemd kills the unit and `systemctl stop`
// returns; giving up earlier reports a failure for a stop that is still under way (UPDATE-12).
const serviceStopTimeout = 120 * time.Second

func (r *RealExecutor) ServiceStop(unit string) error {
	res := r.RunTimeout(serviceStopTimeout, "systemctl", "stop", unit)
	if res.ExitCode != 0 {
		return fmt.Errorf("systemctl stop %s: %s", unit, strings.TrimSpace(res.Stderr))
	}
	return nil
}

// ServiceTryRestart restarts the unit iff it is active (no-op if inactive).
// v1.185 INSTALL-UPGRADE-NO-DAEMON-RESTART: loads the newly-installed binary on an
// upgrade over a live daemon without forcing a start on a deliberately-stopped unit.
func (r *RealExecutor) ServiceTryRestart(unit string) error {
	res := r.RunTimeout(90*time.Second, "systemctl", "try-restart", unit)
	if res.ExitCode != 0 {
		return fmt.Errorf("systemctl try-restart %s: %s", unit, strings.TrimSpace(res.Stderr))
	}
	return nil
}

func (r *RealExecutor) ServiceDisable(unit string) error {
	res := r.Run("systemctl", "disable", unit)
	if res.ExitCode != 0 {
		return fmt.Errorf("systemctl disable %s: %s", unit, strings.TrimSpace(res.Stderr))
	}
	return nil
}

func (r *RealExecutor) ServiceMask(unit string) error {
	res := r.Run("systemctl", "mask", unit)
	if res.ExitCode != 0 {
		return fmt.Errorf("systemctl mask %s: %s", unit, strings.TrimSpace(res.Stderr))
	}
	return nil
}

func (r *RealExecutor) ServiceUnmask(unit string) error {
	res := r.Run("systemctl", "unmask", unit)
	if res.ExitCode != 0 {
		return fmt.Errorf("systemctl unmask %s: %s", unit, strings.TrimSpace(res.Stderr))
	}
	return nil
}

func (r *RealExecutor) ServiceResetFailed(unit string) error {
	res := r.Run("systemctl", "reset-failed", unit)
	if res.ExitCode != 0 {
		return fmt.Errorf("systemctl reset-failed %s: %s", unit, strings.TrimSpace(res.Stderr))
	}
	return nil
}

func (r *RealExecutor) DaemonReload() error {
	res := r.Run("systemctl", "daemon-reload")
	if res.ExitCode != 0 {
		return fmt.Errorf("systemctl daemon-reload: %s", strings.TrimSpace(res.Stderr))
	}
	return nil
}

// --- System ---

func (r *RealExecutor) CommandExists(name string) bool {
	_, err := exec.LookPath(name)
	return err == nil
}

func (r *RealExecutor) UserExists(name string) bool {
	_, err := user.Lookup(name)
	return err == nil
}

func (r *RealExecutor) GroupExists(name string) bool {
	_, err := user.LookupGroup(name)
	return err == nil
}

func (r *RealExecutor) Getenv(key string) string {
	return os.Getenv(key)
}
