// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="exemption_live_ssh_preauth_v1239_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.239 BUG-NEVER-BAN-LIVE-SSH-EXEMPTION-COVERS-PREAUTH-ATTACKER: the live-SSH never-ban source protects only AUTHENTICATED sessions (ESTABLISHED to an SSH port AND a utmp login from that address); a pre-auth connection is never exempt; utmp unreadable = no live-SSH peer. In-memory unit test on fixture files, reserved documentation IPs only, no traffic or firewall change."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
package exemption

import (
	"errors"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
)

const procNetHeader = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"

// procLine renders one /proc/net/tcp{,6} row: local port 22 (0016), state st.
func procLine(local, remote, st string) string {
	return "   0: " + local + ":0016 " + remote + ":C001 " + st + " 00000000:00000000 00:00000000 00000000     0        0 1 1 ffff\n"
}

// liveSSHFixture points detectActiveSSHPeers at fixture tables with ESTABLISHED SSH
// connections from:
//
//	192.0.2.10    (v4, logged in)            203.0.113.66 (v4, pre-auth attacker)
//	2001:db8::10  (v6, logged in)            2001:db8::66 (v6, pre-auth attacker)
//	198.51.100.7  (v4-mapped on tcp6, logged in)
func liveSSHFixture(t *testing.T, authed func() ([]net.IP, error)) {
	t.Helper()
	dir := t.TempDir()
	v4 := procNetHeader +
		procLine("0100007F", "0A0200C0", "01") + // 192.0.2.10
		procLine("0100007F", "427100CB", "01") // 203.0.113.66
	v6local := "00000000000000000000000000000000"
	v6 := procNetHeader +
		procLine(v6local, "B80D0120000000000000000010000000", "01") + // 2001:db8::10
		procLine(v6local, "B80D0120000000000000000066000000", "01") + // 2001:db8::66
		procLine(v6local, "0000000000000000FFFF0000076433C6", "01") // ::ffff:198.51.100.7
	p4 := filepath.Join(dir, "tcp")
	p6 := filepath.Join(dir, "tcp6")
	if err := os.WriteFile(p4, []byte(v4), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p6, []byte(v6), 0o600); err != nil {
		t.Fatal(err)
	}
	oldPaths, oldAuthed := procNetTCPPaths, authenticatedRemoteIPs
	t.Cleanup(func() { procNetTCPPaths, authenticatedRemoteIPs = oldPaths, oldAuthed })
	procNetTCPPaths = []string{p4, p6}
	authenticatedRemoteIPs = authed
}

func sortedPeers() string {
	p := detectActiveSSHPeers()
	sort.Strings(p)
	return strings.Join(p, ",")
}

func TestLiveSSHPeers_PreAuthConnectionNeverExempt_v1239(t *testing.T) {
	liveSSHFixture(t, func() ([]net.IP, error) {
		return []net.IP{
			net.ParseIP("192.0.2.10"),
			net.ParseIP("2001:db8::10"),
			net.ParseIP("198.51.100.7"),
			net.ParseIP("198.51.100.99"), // logged in, but no live SSH connection
		}, nil
	})
	got := sortedPeers()
	want := "192.0.2.10,198.51.100.7,2001:db8::10"
	if got != want {
		t.Fatalf("live SSH peers = %q, want %q (only authenticated sessions; pre-auth 203.0.113.66 and 2001:db8::66 must not be exempt)", got, want)
	}
}

func TestLiveSSHPeers_NoLoginNoExemption_v1239(t *testing.T) {
	liveSSHFixture(t, func() ([]net.IP, error) { return nil, nil })
	if got := sortedPeers(); got != "" {
		t.Fatalf("live SSH peers with no logged-in user = %q, want none", got)
	}
}

func TestLiveSSHPeers_UtmpUnreadableNoExemption_v1239(t *testing.T) {
	liveSSHFixture(t, func() ([]net.IP, error) {
		return nil, errors.New("utmp unreadable: permission denied")
	})
	if got := sortedPeers(); got != "" {
		t.Fatalf("live SSH peers with utmp unreadable = %q, want none (authentication unknown = not exempt)", got)
	}
}
