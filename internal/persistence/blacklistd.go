// =============================================================================
// NFTBan v1.0 - Persistence Package
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="blacklistd"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Persistent ban storage in /etc/nftban/blacklist.d/"
// meta:inventory.files="/etc/nftban/blacklist.d"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package persistence

import (
	"bufio"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/itcmsgr/nftban/internal/netutil"
	"github.com/itcmsgr/nftban/internal/safety"
)

// Result indicates the outcome of a persistence operation
type Result string

const (
	Created        Result = "created"
	AlreadyPresent Result = "already_present"
)

// fileMapping maps source to filename and header
var fileMapping = map[string]struct {
	filename string
	header   string
}{
	"login": {
		filename: "login-auto.conf",
		header:   "# Login Monitor Auto-Ban Entries\n# Added automatically by nftban-login-monitor\n# Format: IP  # reason\n\n",
	},
	"portscan": {
		filename: "portscan-auto.conf",
		header:   "# Port Scan Auto-Ban Entries\n# Added automatically by nftban-portscan\n# Format: IP  # reason\n\n",
	},
	"ddos": {
		filename: "ddos-auto.conf",
		header:   "# DDoS Auto-Ban Entries\n# Added automatically by nftban-ddos\n# Format: IP  # reason\n\n",
	},
	"persistent": {
		filename: "30-persistent-offenders.conf",
		header:   "# Persistent Offenders - Permanent Bans\n# IPs that exceeded ban thresholds and were escalated\n# Format: IP  # reason\n\n",
	},
	"manual": {
		filename: "99-manual.conf",
		header:   "# Manual Blacklist Entries\n# Added via nftban ban command\n# Format: IP  # reason\n\n",
	},
}

// PersistBan adds an IP to the persistent blacklist files.
// Uses flock for safe concurrent access.
//
// Parameters:
//   - configDir: base config directory (e.g., /etc/nftban)
//   - ip: normalized IP address (must be valid)
//   - reason: ban reason (optional)
//   - source: determines target file (login/portscan/ddos/persistent/manual)
//
// Returns:
//   - Result: Created or AlreadyPresent
//   - string: filename that was written to
//   - error: on I/O failure or invalid input
func PersistBan(configDir, ip, reason, source string) (Result, string, error) {
	// Validate IP format (basic check - daemon should pass normalized IP)
	if net.ParseIP(ip) == nil {
		// Check CIDR
		_, _, err := net.ParseCIDR(ip)
		if err != nil {
			return "", "", fmt.Errorf("invalid IP address: %s", ip)
		}
	}

	// v1.220.2 F2: never persist a non-public / absolute-non-bannable address into a
	// blacklist file. Loopback/unspecified/multicast (and by-default RFC1918/ULA/
	// link-local/CGNAT/doc/reserved) have no hostile-source meaning; persisting them
	// lets the file->kernel full-sync re-materialize them into a drop set. Bare IPs
	// only — public feed CIDRs pass (EnforcementClassReject returns false for CIDR).
	if reject, reason := netutil.EnforcementClassReject(ip); reject {
		return "", "", fmt.Errorf("refusing to persist non-public/non-bannable address %s to blacklist (%s)", ip, reason)
	}

	// Determine target file
	mapping, ok := fileMapping[source]
	if !ok {
		mapping = fileMapping["manual"]
	}

	blacklistDir := filepath.Join(configDir, "blacklist.d")
	targetFile := filepath.Join(blacklistDir, mapping.filename)

	// Ensure directory exists (should already exist, but be safe). v1.241 FS-NOFOLLOW-001:
	// every file operation below goes through internal/safety, which refuses (never repairs)
	// a blacklist.d that is a symlink, not owned by root, group/world-writable or has an ACL,
	// and a planted symlink or hardlink at any name it writes.
	if err := safety.SafeMkdirAll(blacklistDir, 0750); err != nil {
		return "", "", fmt.Errorf("failed to create blacklist.d: %w", err)
	}

	// D-UXV-17: serialize the entire read-modify-rename on a STABLE sibling
	// lockfile that is NEVER renamed. Flocking targetFile's own fd is unsafe
	// here because the atomic rename below replaces the inode — a concurrent
	// writer that opens+flocks the new inode is not excluded and can clobber
	// this write (e.g. the old unlocked AddToPersistentOffenders append, now
	// also routed through PersistBan). The ".lock" suffix is not "*.conf" so
	// the blacklist loaders (internal/blacklist/loader.go, shell *.conf globs)
	// never parse it as IPs.
	lockPath := targetFile + ".lock"
	// 0600 + filepath.Clean: the gosec gate runs with -nosec (inline #nosec is
	// ignored), so the G302/G304 findings must be eliminated in code, not suppressed.
	lockF, err := safety.SafeOpenFile(lockPath, os.O_RDONLY|os.O_CREATE, 0600) // flock only: read-only, so a lock owned by another account still works
	if err != nil {
		return "", "", fmt.Errorf("failed to open lock %s: %w", lockPath, err)
	}
	defer lockF.Close()
	if err := flockExclusiveBounded(lockF, lockPath); err != nil {
		return "", "", err
	}
	defer func() { _ = syscall.Flock(int(lockF.Fd()), syscall.LOCK_UN) }() // #nosec G115

	// Open the target read-only for the dedup scan (create if missing). The
	// lockfile above — not this fd — provides mutual exclusion across the rename.
	f, err := safety.SafeOpenFile(targetFile, os.O_RDONLY|os.O_CREATE, 0600)
	if err != nil {
		return "", "", fmt.Errorf("failed to open %s: %w", targetFile, err)
	}
	defer f.Close()

	// Read all existing lines, checking for duplicate IP
	var lines []string
	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		line := scanner.Text()
		lines = append(lines, line)
		trimmed := strings.TrimSpace(line)
		// Skip empty lines and comments
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		// Extract IP (before any comment)
		fields := strings.Fields(trimmed)
		if len(fields) > 0 && fields[0] == ip {
			return AlreadyPresent, mapping.filename, nil
		}
	}
	if err := scanner.Err(); err != nil {
		return "", "", fmt.Errorf("failed to scan %s: %w", targetFile, err)
	}

	// Build new entry
	var entry string
	if reason != "" {
		entry = fmt.Sprintf("%s  # %s", ip, reason)
	} else {
		entry = ip
	}

	// Publish atomically and durably: temp created O_EXCL|O_NOFOLLOW in the trusted
	// directory, fsync, rename, directory fsync (publishReasonFile: spec mode 0640).
	var buf strings.Builder
	if len(lines) == 0 {
		buf.WriteString(mapping.header)
	} else {
		for _, line := range lines {
			buf.WriteString(line + "\n")
		}
	}
	buf.WriteString(entry + "\n")
	if err := publishReasonFile(targetFile, buf.String()); err != nil {
		return "", "", fmt.Errorf("failed to write %s: %w", targetFile, err)
	}

	return Created, mapping.filename, nil
}

// reasonFileMode is the fhs-spec file_permissions mode of /etc/nftban *.conf (0640).
// The owner is the writer's: nftband runs as root WITHOUT CAP_CHOWN and without the nftban
// group (nftband.service: CapabilityBoundingSet=cap_dac_override cap_net_admin), so it cannot
// give the file the spec group nftban; an fchown here fails EPERM and would lose the ban.
// The group is an open owner decision (BUG-UNBAN-REWRITES-99-MANUAL-CONF-0600).
const reasonFileMode = 0o640

// publishReasonFile publishes a reason file through safety.WriteFileDurable with the spec mode.
func publishReasonFile(path, content string) error {
	return safety.WriteFileDurable(path, []byte(content), reasonFileMode)
}

// UnpersistBan removes an IP from all blacklist files.
// Uses flock for safe concurrent access.
//
// Returns the number of files modified and any error.
func UnpersistBan(configDir, ip string) (int, error) {
	modified, _, err := UnpersistBanWithUndo(configDir, ip)
	return modified, err
}

// UnpersistBanWithUndo is UnpersistBan for a caller whose next step can fail: undo puts the removed
// lines back as they were, with comment and expiry (v1.241). It is never nil and also covers the
// files changed before an error.
func UnpersistBanWithUndo(configDir, ip string) (modified int, undo func() error, err error) {
	var cuts []*cutLines
	undo = func() error {
		var errs []error
		for _, c := range cuts {
			if err := c.putBack(ip); err != nil {
				errs = append(errs, fmt.Errorf("%s: %w; removed: %s", c.path, err, strings.Join(c.lines, " | ")))
			}
		}
		return errors.Join(errs...)
	}
	// Validate IP format
	if net.ParseIP(ip) == nil {
		_, _, err := net.ParseCIDR(ip)
		if err != nil {
			return 0, undo, fmt.Errorf("invalid IP address: %s", ip)
		}
	}

	blacklistDir := filepath.Join(configDir, "blacklist.d")

	// Find all .conf files
	entries, err := os.ReadDir(blacklistDir)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, undo, nil // No blacklist.d = nothing to remove
		}
		return 0, undo, fmt.Errorf("failed to read blacklist.d: %w", err)
	}

	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".conf") {
			continue
		}

		filePath := filepath.Join(blacklistDir, entry.Name())
		cut := &cutLines{}
		removed, err := removeIPFromFile(filePath, ip, cut)
		if err != nil {
			return len(cuts), undo, fmt.Errorf("failed to process %s: %w", entry.Name(), err)
		}
		if removed {
			cuts = append(cuts, cut)
		}
	}

	return len(cuts), undo, nil
}

// cutLines is one file before and after the removal of an entry.
type cutLines struct {
	path, before, after string
	lines               []string // the removed lines
}

// putBack restores the file. When it was changed since the removal, that change is kept and the
// removed lines are added at the end, unless the entry is there again.
func (c *cutLines) putBack(ip string) error {
	unlock, err := lockSibling(c.path)
	if err != nil {
		return err
	}
	defer unlock()
	now, err := os.ReadFile(filepath.Clean(c.path))
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	content := c.before
	if string(now) != c.after {
		content = string(now)
		for _, line := range strings.Split(content, "\n") {
			if f := strings.Fields(line); len(f) > 0 && f[0] == ip {
				return nil
			}
		}
		if content != "" && !strings.HasSuffix(content, "\n") {
			content += "\n"
		}
		content += strings.Join(c.lines, "\n") + "\n"
	}
	return publishReasonFile(c.path, content)
}

// reasonLockTimeout bounds the wait for a reason file's sibling lock. A variable only so a test can
// shorten it. v1.240 (RISK-PERSISTBAN-FLOCK-UNBOUNDED-UNDER-BANMUTEX): the daemon's escalation calls
// PersistBan while it holds banMutex; a blocking LOCK_EX meant a holder that never released the lock
// (a stopped process) held banMutex forever and serialized every later escalation behind it. Holders
// keep the lock for one file rewrite or one cleanup item (milliseconds to seconds).
var reasonLockTimeout = 30 * time.Second

// ErrReasonLockTimeout is returned (wrapped) when a reason file's sibling lock stays held past
// reasonLockTimeout. The write is NOT done and the caller reports it as a failed write (the escalation
// logs "[ESCALATE] Failed to add ... to persistent offenders file", IPC persist returns the error).
var ErrReasonLockTimeout = errors.New("reason file lock timeout")

// flockExclusiveBounded takes LOCK_EX on f, polling with LOCK_NB until reasonLockTimeout.
func flockExclusiveBounded(f *os.File, lockPath string) error {
	deadline := time.Now().Add(reasonLockTimeout)
	poll := 10 * time.Millisecond
	for {
		// G115: Fd() returns uintptr, but a file descriptor always fits in int.
		err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) // #nosec G115
		if err == nil {
			return nil
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) && !errors.Is(err, syscall.EINTR) {
			return fmt.Errorf("failed to lock %s: %w", lockPath, err)
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("failed to lock %s: %w after %v", lockPath, ErrReasonLockTimeout, reasonLockTimeout)
		}
		time.Sleep(poll)
		if poll < 200*time.Millisecond {
			poll *= 2
		}
	}
}

// lockSibling takes the exclusive flock on the STABLE sibling lockfile `filePath + ".lock"`, the same
// boundary PersistBan uses (D-UXV-17: the atomic rename replaces the file's inode, so a flock on the
// file's own fd does not exclude a concurrent writer). Returns the unlock function.
func lockSibling(filePath string) (func(), error) {
	lockPath := filePath + ".lock"
	lockF, err := safety.SafeOpenFile(lockPath, os.O_RDONLY|os.O_CREATE, 0600) // flock only: read-only, so a lock owned by another account still works
	if err != nil {
		return nil, fmt.Errorf("failed to open lock %s: %w", lockPath, err)
	}
	if err := flockExclusiveBounded(lockF, lockPath); err != nil {
		_ = lockF.Close()
		return nil, err
	}
	return func() {
		_ = syscall.Flock(int(lockF.Fd()), syscall.LOCK_UN) // #nosec G115
		_ = lockF.Close()
	}, nil
}

// removeIPFromFile removes an IP from a single file using atomic rewrite.
// v1.237 (cleanup repair, design §0.3): serialized on the same sibling lockfile as PersistBan.
// It used to flock the file's own fd, which did not exclude a concurrent PersistBan on that file.
func removeIPFromFile(filePath, ip string, cut ...*cutLines) (bool, error) {
	unlock, err := lockSibling(filePath)
	if err != nil {
		return false, err
	}
	defer unlock()
	return removeIPFromFileLocked(filePath, ip, cut...)
}

// removeIPFromFileLocked does the read-filter-rename of removeIPFromFile. The caller holds the
// file's sibling lock. A cut, when given, is filled with what putBack needs.
func removeIPFromFileLocked(filePath, ip string, cut ...*cutLines) (bool, error) {
	before, err := os.ReadFile(filepath.Clean(filePath))
	if err != nil {
		if os.IsNotExist(err) {
			return false, nil
		}
		return false, err
	}

	// Read all lines, filtering out the target IP
	var lines, gone []string
	scanner := bufio.NewScanner(strings.NewReader(string(before)))
	for scanner.Scan() {
		line := scanner.Text()
		trimmed := strings.TrimSpace(line)

		// Check if this line contains the IP
		if trimmed != "" && !strings.HasPrefix(trimmed, "#") {
			fields := strings.Fields(trimmed)
			if len(fields) > 0 && fields[0] == ip {
				gone = append(gone, line)
				continue // Skip this line
			}
		}
		lines = append(lines, line)
	}
	if err := scanner.Err(); err != nil {
		return false, err
	}

	if len(gone) == 0 {
		return false, nil
	}

	var buf strings.Builder
	for _, line := range lines {
		buf.WriteString(line + "\n")
	}
	for _, c := range cut {
		*c = cutLines{path: filePath, before: string(before), after: buf.String(), lines: gone}
	}
	if err := publishReasonFile(filePath, buf.String()); err != nil {
		return false, fmt.Errorf("failed to write %s: %w", filePath, err)
	}

	return true, nil
}
