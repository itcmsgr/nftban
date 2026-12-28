// =============================================================================
// NFTBan v1.242 - installation beside another firewall is refused, an update goes on
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-exclusive-firewall-test"
// meta:type="test"
// meta:description="phaseDetect on a new installation: UFW, firewalld, CSF, iptables, running or set to start at boot, end in FAILED_AUTHORITY_ABORT with the backup and the message, no command that changes a firewall, also with the takeover variables and a failed backup; left-over CSF files, Docker, switched-off tools go on; an existing NFTBan goes on beside an active firewall. Mock executor only."
// =============================================================================
package main

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/authority"
	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/state"
)

func detectRun(t *testing.T, backupErr error, setup func(*executor.MockExecutor)) (*executor.MockExecutor, *state.StateFile, *phaseData) {
	t.Helper()
	m := executor.NewMockExecutor()
	m.Files["/etc/os-release"] = []byte("ID=ubuntu\nVERSION_ID=\"24.04\"\n")
	m.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 1}
	m.RunResults["ss:-tlnp"] = executor.Result{Stdout: "LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:((\"sshd\",pid=1,fd=3))\n"}
	m.RunResults["sshd:-T"] = executor.Result{Stdout: "port 22\n"}
	setup(m)
	old := firewallBackupFn
	firewallBackupFn = func(executor.Executor, []detect.Conflict) (string, error) { return "/backup/x", backupErr }
	globalPhaseData = phaseData{}
	t.Cleanup(func() { firewallBackupFn, globalPhaseData = old, phaseData{} })
	dir := t.TempDir()
	log := logging.New(filepath.Join(dir, "i.log"), false)
	defer log.Close()
	sf := state.NewStateFile(dir)
	_ = phaseDetect(context.Background(), m, sf, log)
	for _, c := range m.Commands {
		l := strings.Join(append([]string{c.Name}, c.Args...), " ")
		for _, bad := range []string{"systemctl stop", "systemctl disable", "systemctl mask", "nft -f", "nft flush", "nft delete", "ufw ", "csf "} {
			if strings.HasPrefix(l, bad) {
				t.Errorf("phaseDetect ran %q", l)
			}
		}
	}
	return m, sf, &globalPhaseData
}

func ufwOn(m *executor.MockExecutor) {
	m.ExistingCommands["ufw"] = true
	m.Files["/etc/ufw/ufw.conf"] = []byte("ENABLED=yes\n")
}

func TestNewInstallationBesideAnotherFirewallStops(t *testing.T) {
	cases := map[string]struct {
		name  string
		boot  bool
		setup func(*executor.MockExecutor)
	}{
		"ufw active":                  {"UFW", false, func(m *executor.MockExecutor) { ufwOn(m); m.Services["ufw.service"] = true }},
		"ufw on, starts at boot":      {"UFW", true, ufwOn},
		"firewalld active":            {"firewalld", false, func(m *executor.MockExecutor) { m.Services["firewalld.service"] = true }},
		"firewalld starts at boot":    {"firewalld", true, func(m *executor.MockExecutor) { m.ServicesEnabled["firewalld.service"] = true }},
		"csf active":                  {"CSF", false, func(m *executor.MockExecutor) { m.Services["csf.service"] = true }},
		"lfd starts at boot":          {"CSF", true, func(m *executor.MockExecutor) { m.ServicesEnabled["lfd.service"] = true }},
		"iptables active":             {"iptables", false, func(m *executor.MockExecutor) { m.Services["iptables.service"] = true }},
		"netfilter-persistent active": {"iptables", false, func(m *executor.MockExecutor) { m.Services["netfilter-persistent.service"] = true }},
		"firewalld, old variables set": {"firewalld", false, func(m *executor.MockExecutor) {
			m.Services["firewalld.service"] = true
			m.Env["NFTBAN_TAKEOVER"] = "1"
			m.Env["NFTBAN_PANEL_AUTO_TAKEOVER"] = "1"
		}},
	}
	for label, c := range cases {
		for _, berr := range []error{nil, errors.New("disk full")} {
			_, sf, pd := detectRun(t, berr, c.setup)
			msg := strings.Join(pd.refusal, "\n")
			if sf.State != state.StateFailedAbort || pd.decision != authority.Abort {
				t.Errorf("%s: state %s decision %s, want a refusal", label, sf.State, pd.decision)
			}
			want := []string{"NFTBan — Installation Stopped", "Conflicting firewall detected: " + c.name, "No firewall rules have been modified."}
			if berr == nil {
				want = append(want, "Existing configuration backup: SUCCESS", "Backup location: /backup/x")
			} else {
				want = append(want, "Existing configuration backup: FAILED", "Backup location: none")
			}
			for _, w := range want {
				if !strings.Contains(msg, w) {
					t.Errorf("%s: %q missing in\n%s", label, w, msg)
				}
			}
			if strings.Contains(msg, "remains active") == c.boot {
				t.Errorf("%s: running and starts-at-boot are mixed up:\n%s", label, msg)
			}
			if strings.Contains(label, "old variables") != strings.Contains(msg, "have no effect any more") {
				t.Errorf("%s: note on the old variables wrong:\n%s", label, msg)
			}
		}
	}
}

func TestNoConflictGoesOn(t *testing.T) {
	for label, setup := range map[string]func(*executor.MockExecutor){
		"clean":               func(*executor.MockExecutor) {},
		"left-over csf files": func(m *executor.MockExecutor) { m.Files["/etc/csf/csf.conf"] = []byte("TESTING=\"0\"\n") },
		"docker running": func(m *executor.MockExecutor) {
			m.Services["docker.service"] = true
			m.ServicesEnabled["docker.service"] = true
		},
		"ufw installed, off": func(m *executor.MockExecutor) {
			ufwOn(m)
			m.Files["/etc/ufw/ufw.conf"] = []byte("ENABLED=no\n")
			m.Services["ufw.service"] = true
		},
		"firewalld off": func(m *executor.MockExecutor) { m.ExistingCommands["firewall-cmd"] = true },
	} {
		_, sf, pd := detectRun(t, nil, setup)
		if sf.State == state.StateFailedAbort || pd.refusal != nil || pd.decision != authority.Fresh {
			t.Errorf("%s: state %s decision %s %v", label, sf.State, pd.decision, pd.refusal)
		}
	}
}

func TestUpdateBesideAnotherFirewallGoesOn(t *testing.T) {
	_, sf, pd := detectRun(t, nil, func(m *executor.MockExecutor) {
		m.NftTables["ip:nftban"] = true
		m.RunResults["nft:list:chain:ip:nftban:input"] = executor.Result{ExitCode: 0}
		m.Services[authority.NftbanDaemonUnit] = true
		m.Services["firewalld.service"] = true
		m.Files["/etc/csf/csf.conf"] = []byte("TESTING=\"0\"\n")
	})
	if sf.State == state.StateFailedAbort || pd.decision != authority.Update || pd.refusal != nil {
		t.Errorf("state %s decision %s", sf.State, pd.decision)
	}
	if n := strings.Join(uniqueNames(pd.conflicts), ","); n != "firewalld" {
		t.Errorf("reported %q, want firewalld only (left-over CSF files are no conflict)", n)
	}
}
