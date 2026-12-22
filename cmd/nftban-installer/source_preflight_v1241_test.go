// =============================================================================
// NFTBan v1.241 - Source install preflight test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="source_preflight_v1241_test"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="The source preflight refuses before any write when the policy module cannot be loaded on an Enforcing host"
// meta:inventory.files="cmd/nftban-installer/source_preflight_v1241_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import (
	"os"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/state"
)

const (
	spMkKey = "mktemp:-d:/var/tmp/nftban-selinux.XXXXXX"
	spDir   = "/var/tmp/nftban-selinux.abc123"
	spMake  = "make:-C:" + spDir + ":-f:" + selinuxDevelMakefile + ":nftban.pp"
	spLoad  = "semodule:-i:" + spDir + "/nftban.pp"
)

// spMock: Enforcing, policy tools present, the build and the load succeed.
func spMock() *executor.MockExecutor {
	m := executor.NewMockExecutor()
	m.RunResults["getenforce:"] = executor.Result{Stdout: "Enforcing\n"}
	m.RunResults[spMkKey] = executor.Result{Stdout: spDir + "\n"}
	m.Files[selinuxDevelMakefile] = []byte("x")
	return m
}

func spRan(m *executor.MockExecutor, name, arg string) bool {
	for _, c := range m.Commands {
		if c.Name == name && len(c.Args) > 0 && c.Args[0] == arg {
			return true
		}
	}
	return false
}

func TestSourceSELinuxModule(t *testing.T) {
	for _, c := range []struct {
		name    string
		set     func(*executor.MockExecutor)
		loads   bool   // semodule -i ran
		errText string // "" = no error
	}{
		{"built and loaded", func(*executor.MockExecutor) {}, true, ""},
		{"a module is loaded already: the one of the tree replaces it", func(m *executor.MockExecutor) {
			m.RunResults["semodule:-l"] = executor.Result{Stdout: "base\nnftban\n"}
		}, true, ""},
		{"SELinux off", func(m *executor.MockExecutor) { m.RunResults["selinuxenabled:"] = executor.Result{ExitCode: 1} }, false, ""},
		{"no policy tools", func(m *executor.MockExecutor) { delete(m.Files, selinuxDevelMakefile) }, false, "selinux-policy-devel is not installed"},
		{"build fails", func(m *executor.MockExecutor) {
			m.RunResults[spMake] = executor.Result{ExitCode: 2, Stderr: "a\nsyntax error\n"}
		}, false, "syntax error"},
		{"load fails", func(m *executor.MockExecutor) {
			m.RunResults[spLoad] = executor.Result{ExitCode: 1, Stderr: "bad version"}
		}, true, "bad version"},
		{"Permissive and no policy tools: warning only", func(m *executor.MockExecutor) {
			m.RunResults["getenforce:"] = executor.Result{Stdout: "Permissive\n"}
			delete(m.Files, selinuxDevelMakefile)
		}, false, ""},
	} {
		m := spMock()
		c.set(m)
		_, log := lmState(t, state.StateCommitted)
		err := loadSourceSELinuxModule(m, "/src", log)
		if (err == nil) != (c.errText == "") || (err != nil && !strings.Contains(err.Error(), c.errText)) {
			t.Errorf("%s: error = %v, want %q", c.name, err, c.errText)
		}
		if got := spRan(m, "semodule", "-i"); got != c.loads {
			t.Errorf("%s: semodule -i ran = %v, want %v", c.name, got, c.loads)
		}
		if spRan(m, "cp", "--") && !spRan(m, "rm", "-rf") {
			t.Errorf("%s: the temporary directory was not removed", c.name)
		}
		if len(m.WrittenFiles) != 0 {
			t.Errorf("%s: the preflight wrote files: %v", c.name, m.WrittenFiles)
		}
	}
}

// The preflight must run before run(): the phases write install_state, and a failed state over a
// working install makes nftband refuse to start.
func TestSourcePreflightRunsBeforeTheFirstWrite(t *testing.T) {
	b, err := os.ReadFile("main.go")
	if err != nil {
		t.Fatal(err)
	}
	s := string(b)
	p, r := strings.Index(s, "sourcePreflight(exec, cfg.sourceDir, log)"), strings.Index(s, "exitCode := run(ctx, exec, sf, cfg, log)")
	if p < 0 || r < 0 || p > r {
		t.Fatalf("order in main(): preflight=%d run=%d; the preflight must come first", p, r)
	}
}
