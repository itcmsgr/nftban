// =============================================================================
// NFTBan v1.242 - ssh_peer
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ssh_peer"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-24"
// meta:description="Finds the SSH client address of the login this process runs under when sudo removed SSH_CLIENT: walks up to the sshd process that root runs for the login and reads the peer of its TCP connection. Gives nothing unless there is exactly one address."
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
	"bufio"
	"encoding/hex"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// procRoot is a var so that tests can use a prepared directory.
var procRoot = "/proc"

// sshPeerOfProcess returns the client address of the SSH login that process pid belongs to, or "".
// The same rule in shell: cli/lib/nftban/lib/ssh_admin_port_guard.sh _nftban_ssh_peer_of_process.
func sshPeerOfProcess(pid int) string {
	for hop := 0; hop < 64 && pid > 1; hop++ {
		dir := filepath.Join(procRoot, strconv.Itoa(pid))
		ppid, isRoot, ok := procParent(filepath.Join(dir, "status"))
		if !ok {
			return ""
		}
		exe, _ := os.Readlink(filepath.Join(dir, "exe"))
		name := filepath.Base(strings.TrimSuffix(exe, " (deleted)"))
		if isRoot && (name == "sshd" || name == "sshd-session") {
			return onlyPeer(dir)
		}
		pid = ppid
	}
	return ""
}

// procParent reads the parent pid and whether the real and effective user is root.
func procParent(path string) (ppid int, isRoot, ok bool) {
	data, err := os.ReadFile(filepath.Clean(path))
	if err != nil {
		return 0, false, false
	}
	for _, line := range strings.Split(string(data), "\n") {
		f := strings.Fields(line)
		if len(f) >= 2 && f[0] == "PPid:" {
			ppid, err = strconv.Atoi(f[1])
			ok = err == nil
		}
		if len(f) >= 3 && f[0] == "Uid:" {
			isRoot = f[1] == "0" && f[2] == "0"
		}
	}
	return ppid, isRoot, ok
}

// onlyPeer returns the remote address of the established TCP connections of one process when they
// all have the same one. More than one address is not certain, so it gives nothing.
func onlyPeer(dir string) string {
	inodes := map[string]bool{}
	fds, err := os.ReadDir(filepath.Join(dir, "fd"))
	if err != nil {
		return ""
	}
	for _, fd := range fds {
		if t, err := os.Readlink(filepath.Join(dir, "fd", fd.Name())); err == nil && strings.HasPrefix(t, "socket:[") {
			inodes[strings.TrimSuffix(strings.TrimPrefix(t, "socket:["), "]")] = true
		}
	}
	peer := ""
	for _, table := range []string{"tcp", "tcp6"} {
		f, err := os.Open(filepath.Join(dir, "net", table)) // #nosec G304 -- fixed names below /proc/<pid>
		if err != nil {
			continue
		}
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			// sl local rem st tx:rx tr:when retrnsmt uid timeout inode ...; st 01 = established
			c := strings.Fields(sc.Text())
			if len(c) < 10 || c[3] != "01" || !inodes[c[9]] {
				continue
			}
			ip := procNetIP(c[2])
			if ip == "" || (peer != "" && peer != ip) {
				_ = f.Close()
				return ""
			}
			peer = ip
		}
		_ = f.Close()
	}
	return peer
}

// procNetIP decodes the address of a /proc/net/tcp{,6} column: 32-bit words in host byte order
// (little endian on every architecture NFTBan is built for). IPv4-mapped addresses become IPv4.
func procNetIP(col string) string {
	host, _, found := strings.Cut(col, ":")
	raw, err := hex.DecodeString(host)
	if !found || err != nil || (len(raw) != net.IPv4len && len(raw) != net.IPv6len) {
		return ""
	}
	for i := 0; i < len(raw); i += 4 {
		raw[i], raw[i+1], raw[i+2], raw[i+3] = raw[i+3], raw[i+2], raw[i+1], raw[i]
	}
	return net.IP(raw).String()
}
