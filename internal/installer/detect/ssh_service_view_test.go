// =============================================================================
// NFTBan v1.242 - SSH port detection as a service sees the host
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-detect-ssh-service-view-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-24"
// meta:description="SSH ports are found when ss prints no process name (a service), when the SSH port belongs to ssh.socket, and when it is set in an included file. Uses only functions that v1.241.1 has; every test fails there"
// meta:inventory.files="internal/installer/detect/ssh_service_view_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package detect

import (
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

// v1.242: the listing a service gets. ss -p prints no process name there; ss --cgroup names the unit.
const (
	ssNoOwner = `State Recv-Q Send-Q Local Address:Port Peer Address:Port
LISTEN 0 128 0.0.0.0:22 0.0.0.0:*
LISTEN 0 128 0.0.0.0:2222 0.0.0.0:*
LISTEN 0 511 0.0.0.0:8080 0.0.0.0:*
`
	ssUnits = `State Recv-Q Send-Q Local Address:Port Peer Address:Port
LISTEN 0 128 0.0.0.0:22 0.0.0.0:* cgroup:/system.slice/sshd.service
LISTEN 0 128 [::]:2222 [::]:* cgroup:/system.slice/sshd.service
LISTEN 0 511 0.0.0.0:8080 0.0.0.0:* cgroup:/system.slice/nginx.service
LISTEN 0 64 0.0.0.0:2049 0.0.0.0:* cgroup:/
`
)

func sshMock(cgroup, process string) *executor.MockExecutor {
	mock := executor.NewMockExecutor()
	mock.RunResults["ss:-tln:--cgroup"] = executor.Result{Stdout: cgroup}
	mock.RunResults["ss:-tlnp"] = executor.Result{Stdout: process}
	mock.RunResults["ls:/etc/ssh/sshd_config.d/"] = executor.Result{ExitCode: 1}
	mock.Files["/sys/fs/cgroup/system.slice/nginx.service/cgroup.procs"] = []byte("700\n")
	mock.Files["/proc/700/comm"] = []byte("nginx\n")
	return mock
}

func TestLiveSSHPorts_NoProcessNames(t *testing.T) {
	if got := LiveSSHPorts(sshMock(ssUnits, ssNoOwner)); !equalInts(got, []int{22, 2222}) {
		t.Errorf("LiveSSHPorts() = %v, want [22 2222]", got)
	}
}

func TestLiveSSHPorts_SocketUnit(t *testing.T) {
	cg := "LISTEN 0 4096 *:2222 *:* cgroup:/system.slice/ssh.socket\n"
	ps := "LISTEN 0 4096 *:2222 *:* users:((\"systemd\",pid=1,fd=90))\n"
	if got := LiveSSHPorts(sshMock(cg, ps)); !equalInts(got, []int{2222}) {
		t.Errorf("LiveSSHPorts() = %v, want [2222]", got)
	}
}

func TestSSHConfigAllPorts_Include(t *testing.T) {
	mock := sshMock(ssNoOwner, ssNoOwner)
	mock.RunResults["ls:/etc/ssh/extra/"] = executor.Result{Stdout: "a.conf\nb.txt\n"}
	mock.Files["/etc/ssh/sshd_config"] = []byte("include /srv/ssh/ports.conf \"extra/*.conf\" # note\nInclude /etc/ssh/sshd_config\n")
	mock.Files["/srv/ssh/ports.conf"] = []byte("Port 2201\nInclude more.conf\n")
	mock.Files["/etc/ssh/more.conf"] = []byte("ListenAddress 192.0.2.10:2202\n")
	mock.Files["/etc/ssh/extra/a.conf"] = []byte("Port 2203\n")
	mock.Files["/etc/ssh/extra/b.txt"] = []byte("Port 2299\n")
	seen := map[int]bool{}
	for _, p := range sshConfigAllPorts(mock) {
		seen[p] = true
	}
	if !seen[2201] || !seen[2202] || !seen[2203] || seen[2299] || len(seen) != 3 {
		t.Errorf("ports from included files = %v, want 2201 2202 2203", seen)
	}
}
