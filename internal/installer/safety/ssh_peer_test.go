// =============================================================================
// NFTBan v1.242 - ssh_peer_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ssh_peer_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-24"
// meta:description="Unit tests with a prepared process tree: the SSH client address through sudo, IPv4 and IPv6; no address when it is not certain. In-memory unit test, reserved documentation addresses, no traffic and no firewall change."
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
	"os"
	"path/filepath"
	"strconv"
	"testing"
)

const tcpHead = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"

func tcpRow(local, remote, st, inode string) string {
	return "   0: " + local + " " + remote + " " + st + " 00000000:00000000 00:00000000 00000000     0        0 " + inode + " 1 0\n"
}

// tree builds: this process <- sudo (9002) <- exe (9001), with one socket 777 in 9001.
func tree(t *testing.T, exe, uid, tcp, tcp6 string) {
	t.Helper()
	root := t.TempDir()
	old := procRoot
	procRoot = root
	t.Cleanup(func() { procRoot = old })
	t.Setenv("NFTBAN_OPERATOR_SESSION_IP", "")
	t.Setenv("SSH_CLIENT", "")
	add := func(pid, ppid, exe, uid string) string {
		d := filepath.Join(root, pid)
		for _, sub := range []string{"fd", "net"} {
			if err := os.MkdirAll(filepath.Join(d, sub), 0o755); err != nil {
				t.Fatal(err)
			}
		}
		if err := os.WriteFile(filepath.Join(d, "status"), []byte("Name:\tx\nPPid:\t"+ppid+"\nUid:\t"+uid+"\t"+uid+"\t"+uid+"\t"+uid+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(exe, filepath.Join(d, "exe")); err != nil {
			t.Fatal(err)
		}
		return d
	}
	add(strconv.Itoa(os.Getpid()), "9002", "/usr/bin/nftban-installer", "0")
	add("9002", "9001", "/usr/bin/sudo", "0")
	d := add("9001", "1", exe, uid)
	if err := os.Symlink("socket:[777]", filepath.Join(d, "fd", "4")); err != nil {
		t.Fatal(err)
	}
	for name, body := range map[string]string{"tcp": tcp, "tcp6": tcp6} {
		if err := os.WriteFile(filepath.Join(d, "net", name), []byte(tcpHead+body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

func TestCaptureSSHPeerIPThroughSudo(t *testing.T) {
	const l4, l6 = "0A0200C0:0016", "B80D0120000000000000000001000000:0016"
	peer4 := tcpRow(l4, "0A6433C6:C350", "01", "777") // 198.51.100.10
	for _, c := range []struct{ name, exe, uid, tcp, tcp6, want string }{
		{"IPv4", "/usr/libexec/openssh/sshd-session", "0", peer4 + tcpRow(l4, "0B6433C6:C350", "01", "778"), "", "198.51.100.10"},
		{"replaced sshd", "/usr/sbin/sshd (deleted)", "0", peer4, "", "198.51.100.10"},
		{"IPv6", "/usr/sbin/sshd", "0", "", tcpRow(l6, "B80D0120000000000000000010000000:C350", "01", "777"), "2001:db8::10"},
		{"IPv4 on IPv6 socket", "/usr/sbin/sshd", "0", "", tcpRow(l6, "0000000000000000FFFF00000A6433C6:C350", "01", "777"), "198.51.100.10"},
		{"two peers", "/usr/sbin/sshd", "0", peer4 + tcpRow(l4, "0B6433C6:C350", "01", "777"), "", ""},
		{"listening only", "/usr/sbin/sshd", "0", tcpRow(l4, "00000000:0000", "0A", "777"), "", ""},
		{"loopback", "/usr/sbin/sshd", "0", tcpRow(l4, "0100007F:C350", "01", "777"), "", ""},
		{"sshd of a user", "/usr/sbin/sshd", "1000", peer4, "", ""},
		{"no sshd", "/usr/sbin/crond", "0", peer4, "", ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			tree(t, c.exe, c.uid, c.tcp, c.tcp6)
			if got := CaptureSSHPeerIP(); got != c.want {
				t.Errorf("CaptureSSHPeerIP() = %q, want %q", got, c.want)
			}
		})
	}
}
