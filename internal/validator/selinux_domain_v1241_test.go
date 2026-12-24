// =============================================================================
// NFTBan v1.241 - nftband SELinux domain check test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="selinux_domain_v1241_test"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="An active nftband outside nftband_t on an Enforcing host is an error, never PROTECTED"
// meta:inventory.files="internal/validator/selinux_domain_v1241_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package validator

import (
	"os"
	"path/filepath"
	"testing"
)

func TestDaemonDomainFinding(t *testing.T) {
	oldE, oldP, oldPID, oldW, oldR := selinuxEnforcePath, procRoot, daemonMainPID, domainRetryWait, runsAsRoot
	defer func() {
		selinuxEnforcePath, procRoot, daemonMainPID, domainRetryWait, runsAsRoot = oldE, oldP, oldPID, oldW, oldR
	}()
	domainRetryWait = 0
	runsAsRoot = func() bool { return true }
	daemonMainPID = func() string { return "20" }
	for _, c := range []struct {
		name, enforce, label, rebuild string
		want                          Severity // "" = no finding
	}{
		{"own domain", "1", "system_u:system_r:nftband_t:s0\x00", "", ""},
		{"init_t", "1", "system_u:system_r:init_t:s0\x00", "", SeverityError},
		{"unconfined_service_t", "1", "system_u:system_r:unconfined_service_t:s0", "", SeverityError},
		{"label not readable", "1", "", "", SeverityError},
		{"init_t inside a rebuild", "1", "system_u:system_r:init_t:s0", "1", SeverityWarn},
		{"Permissive", "0", "system_u:system_r:init_t:s0", "", ""},
		{"no SELinux", "", "", "", ""},
	} {
		dir := t.TempDir()
		selinuxEnforcePath, procRoot = filepath.Join(dir, "enforce"), filepath.Join(dir, "proc")
		t.Setenv("NFTBAN_VALIDATE_IN_REBUILD", c.rebuild)
		put := func(p, s string) {
			if err := os.MkdirAll(filepath.Dir(p), 0o750); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(p, []byte(s), 0o600); err != nil {
				t.Fatal(err)
			}
		}
		if c.enforce != "" {
			put(selinuxEnforcePath, c.enforce)
		}
		if c.label != "" {
			put(filepath.Join(procRoot, "20", "attr", "current"), c.label)
		}
		var got Severity
		if f := daemonDomainFinding(); f != nil {
			got = f.Severity
			if f.Code != CodeServiceDomain {
				t.Errorf("%s: code %s", c.name, f.Code)
			}
		}
		if got != c.want {
			t.Errorf("%s: severity %q, want %q", c.name, got, c.want)
		}
	}
	enforcing := filepath.Join(t.TempDir(), "enforce")
	if err := os.WriteFile(enforcing, []byte("1"), 0o600); err != nil {
		t.Fatal(err)
	}
	selinuxEnforcePath, daemonMainPID = enforcing, func() string { return "0" }
	t.Setenv("NFTBAN_VALIDATE_IN_REBUILD", "")
	if f := daemonDomainFinding(); f == nil || f.Severity != SeverityError {
		t.Errorf("no main PID: %v, want an error finding", f)
	}
	// The same for another account: not checked, not broken.
	runsAsRoot = func() bool { return false }
	if f := daemonDomainFinding(); f == nil || f.Severity != SeverityWarn {
		t.Errorf("not readable by this account: %v, want a warning", f)
	}
	// A restart: the first read finds no PID, the next one the daemon in its domain.
	runsAsRoot = func() bool { return true }
	procRoot = t.TempDir()
	if err := os.MkdirAll(filepath.Join(procRoot, "20", "attr"), 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(procRoot, "20", "attr", "current"), []byte("system_u:system_r:nftband_t:s0"), 0o600); err != nil {
		t.Fatal(err)
	}
	reads := 0
	daemonMainPID = func() string {
		if reads++; reads == 1 {
			return "0"
		}
		return "20"
	}
	if f := daemonDomainFinding(); f != nil {
		t.Errorf("daemon restarting: %v, want no finding", f)
	}
	// An error finding never ends as protected or idle.
	r := &ValidationResult{Findings: []Finding{{Code: CodeServiceDomain, Severity: SeverityError}}}
	if s := evaluateOverallStatus(r); s != StatusDegraded {
		t.Errorf("status %s, want degraded", s)
	}
}
