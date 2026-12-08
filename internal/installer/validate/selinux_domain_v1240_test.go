// =============================================================================
// NFTBan v1.240 - installer assertion: nftband runs in its SELinux domain
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-selinux-domain-v1240-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-07"
// meta:description="SEL-EL10-1-POLICY-PP-VERSION-24-NOT-LOADABLE: on an SELinux Enforcing host the install must not pass validation when the nftban policy module is not loaded (nftband then runs as init_t and cannot exec nft). assertSELinuxDomain: not Enforcing / getenforce missing -> PASS; Enforcing + module listed + nftband labelled nftband_t -> PASS; Enforcing + module missing -> FAIL with the one-line cause and the fix command; Enforcing + module loaded but nftband labelled init_t -> FAIL naming the label; nftband not running -> PASS (daemon_active owns that). The assertion is part of RunAssertions."
// meta:inventory.files="internal/installer/validate/assertions.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package validate

import (
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

func selMock(enforce string, geRC int, modules string, label string, psRC int) *executor.MockExecutor {
	m := executor.NewMockExecutor()
	m.StrictUnregistered = true
	m.RunResults["getenforce:"] = executor.Result{ExitCode: geRC, Stdout: enforce + "\n"}
	m.RunResults["semodule:-l"] = executor.Result{ExitCode: 0, Stdout: modules}
	m.RunResults["ps:-C:nftband:-o:label="] = executor.Result{ExitCode: psRC, Stdout: label}
	return m
}

func TestSELinuxDomainAssertion(t *testing.T) {
	const withMod = "abrt\nnftban\t400\nsshd\n"
	const noMod = "abrt\nsshd\nnftband_helper\n"
	cases := []struct {
		name   string
		mock   *executor.MockExecutor
		pass   bool
		detail string
	}{
		{"permissive", selMock("Permissive", 0, noMod, "", 1), true, ""},
		{"disabled", selMock("Disabled", 0, noMod, "", 1), true, ""},
		{"no getenforce (Debian/Ubuntu)", selMock("", 127, noMod, "", 1), true, ""},
		{"enforcing, module loaded, nftband_t", selMock("Enforcing", 0, withMod, "system_u:system_r:nftband_t:s0\n", 0), true, ""},
		{"enforcing, module loaded, daemon not running", selMock("Enforcing", 0, withMod, "", 1), true, ""},
		{"enforcing, module NOT loaded (10.1 measured)", selMock("Enforcing", 0, noMod, "system_u:system_r:init_t:s0\n", 0), false, "nftban policy module is not loaded"},
		{"enforcing, module loaded, nftband init_t", selMock("Enforcing", 0, withMod, "system_u:system_r:init_t:s0\n", 0), false, "runs as system_u:system_r:init_t:s0"},
	}
	for _, c := range cases {
		r := assertSELinuxDomain(c.mock, newTestLogger())
		if r.Name != "selinux_domain" {
			t.Fatalf("%s: name %q", c.name, r.Name)
		}
		if r.Passed != c.pass {
			t.Errorf("%s: passed=%v want %v (detail %q)", c.name, r.Passed, c.pass, r.Detail)
		}
		if c.detail != "" && !strings.Contains(r.Detail, c.detail) {
			t.Errorf("%s: detail %q lacks %q", c.name, r.Detail, c.detail)
		}
		if !c.pass && strings.Contains(c.detail, "not loaded") && !strings.Contains(r.Detail, "selinux-policy-devel") {
			t.Errorf("%s: detail has no fix command: %q", c.name, r.Detail)
		}
		if strings.Contains(r.Detail, "\n") {
			t.Errorf("%s: detail must be one line: %q", c.name, r.Detail)
		}
		if u := c.mock.UnmatchedCommands(); len(u) != 0 {
			t.Errorf("%s: unregistered commands %v", c.name, u)
		}
	}
}

func TestSELinuxDomainIsInRunAssertions(t *testing.T) {
	m := executor.NewMockExecutor()
	m.RunResults["getenforce:"] = executor.Result{ExitCode: 0, Stdout: "Enforcing\n"}
	m.RunResults["semodule:-l"] = executor.Result{ExitCode: 0, Stdout: "sshd\n"}
	found := false
	for _, r := range RunAssertions(m, 22, newTestLogger()) {
		if r.Name == "selinux_domain" {
			found = true
			if r.Passed {
				t.Errorf("module missing on Enforcing must fail inside RunAssertions")
			}
		}
	}
	if !found {
		t.Fatalf("selinux_domain not in RunAssertions")
	}
}
