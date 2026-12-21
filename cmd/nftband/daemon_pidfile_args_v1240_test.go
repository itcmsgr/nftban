// =============================================================================
// NFTBan v1.240 - nftband PID file ownership + unknown-argument refusal
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="daemon_pidfile_args_v1240_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-05"
// meta:description="BUG-DAEMON-MANUAL-EXIT-REMOVES-SERVICE-PIDFILE: a daemon exit removes the PID file only while it names this process (the service's PID file survives a manual nftband exit). BUG-NFTBAND-UNKNOWN-ARG-STARTS-DAEMON-OVERWRITES-PIDFILE: an unknown argument (e.g. 'nftband version') is refused and never maps to the run action. Hermetic: temp dir, no systemd, no /run/nftban."
// meta:input="None"
// meta:output="Test exit code"
// meta:depends="testing,os,path/filepath"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

// A second (manual) daemon exits after the service rewrote the PID file:
// the service's PID file must stay.
func TestRemoveOwnPidFileLeavesForeignPid(t *testing.T) {
	pf := filepath.Join(t.TempDir(), "nftband.pid")
	self := os.Getpid()
	service := self + 1
	if err := os.WriteFile(pf, []byte(fmt.Sprintf("%d\n", service)), 0644); err != nil {
		t.Fatal(err)
	}
	if removeOwnPidFile(pf, self) {
		t.Fatalf("removed a PID file naming PID %d (this process is %d)", service, self)
	}
	data, err := os.ReadFile(pf)
	if err != nil {
		t.Fatalf("service PID file removed by the manual daemon exit: %v", err)
	}
	if string(data) != fmt.Sprintf("%d\n", service) {
		t.Fatalf("service PID file content changed: %q", data)
	}
}

// The daemon's own PID file is still removed at its exit.
func TestRemoveOwnPidFileRemovesOwnPid(t *testing.T) {
	pf := filepath.Join(t.TempDir(), "nftband.pid")
	self := os.Getpid()
	if err := os.WriteFile(pf, []byte(fmt.Sprintf("%d\n", self)), 0644); err != nil {
		t.Fatal(err)
	}
	if !removeOwnPidFile(pf, self) {
		t.Fatal("own PID file not removed")
	}
	if _, err := os.Stat(pf); !os.IsNotExist(err) {
		t.Fatalf("own PID file still present: %v", err)
	}
}

// An absent PID file is not an error and nothing is created.
func TestRemoveOwnPidFileAbsent(t *testing.T) {
	pf := filepath.Join(t.TempDir(), "nftband.pid")
	if removeOwnPidFile(pf, os.Getpid()) {
		t.Fatal("reported removal of an absent file")
	}
}

func TestParseDaemonArgs(t *testing.T) {
	cases := []struct {
		args    []string
		action  daemonAction
		profile bool
		wantErr bool
	}{
		{nil, actionRun, false, false},
		{[]string{"--profile"}, actionRun, true, false},
		{[]string{"--version"}, actionVersion, false, false},
		{[]string{"-v"}, actionVersion, false, false},
		{[]string{"--help"}, actionHelp, false, false},
		{[]string{"-h"}, actionHelp, false, false},
		{[]string{"--authority-check"}, actionAuthorityCheck, false, false},
		{[]string{"--profile", "--version"}, actionVersion, true, false},
		// The 2026-11-23 lab4 case: 'nftband version' started a daemon.
		{[]string{"version"}, actionRun, false, true},
		{[]string{"status"}, actionRun, false, true},
		{[]string{"--profile", "--bogus"}, actionRun, true, true},
		{[]string{""}, actionRun, false, true},
	}
	for _, c := range cases {
		action, profile, err := parseDaemonArgs(c.args)
		if (err != nil) != c.wantErr {
			t.Errorf("parseDaemonArgs(%q) err=%v, wantErr=%v", c.args, err, c.wantErr)
			continue
		}
		if c.wantErr {
			continue // main exits 2 on any error; the action is never used
		}
		if action != c.action || profile != c.profile {
			t.Errorf("parseDaemonArgs(%q) = (%v, %v), want (%v, %v)", c.args, action, profile, c.action, c.profile)
		}
	}
}

// v1.241 FS-RUN-ROOT: the PID file lives in the root-only /run/nftban-writers, never in the
// service-account-owned /run/nftban (the daemon writes it as root).
func TestPidFileIsInRootOnlyDir(t *testing.T) {
	if p := getPidFile(); p != "/run/nftban-writers/nftband.pid" {
		t.Fatalf("PID file must be in the root-only directory, got %q", p)
	}
}
