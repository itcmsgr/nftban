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
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/pkg/version"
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
		{"no policy tools", func(m *executor.MockExecutor) { delete(m.Files, selinuxDevelMakefile) }, false, "dnf install selinux-policy-devel make"},
		{"build fails", func(m *executor.MockExecutor) {
			m.RunResults[spMake] = executor.Result{ExitCode: 2, Stderr: "a\nnftban.te:9:ERROR 'syntax error'\nmake: Error 1\n"}
		}, false, "nftban.te:9:ERROR"},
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

func TestSourceToolsPerl(t *testing.T) {
	m := executor.NewMockExecutor()
	if err := checkSourceTools(m); err == nil || !strings.Contains(err.Error(), "dnf install perl-interpreter") {
		t.Errorf("without perl: error = %v, want the install command", err)
	}
	m.ExistingCommands["perl"] = true
	if err := checkSourceTools(m); err != nil {
		t.Errorf("with perl: %v", err)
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

func TestSourceBinariesMatchTheTree(t *testing.T) {
	old := version.Version
	defer func() { version.Version = old }()
	all := []string{"nftban-core", "nftband", "nftban-validate", "nftban-installer"}
	// put places the four binaries in dir; the two that print a version print v.
	put := func(m *executor.MockExecutor, dir, v string) {
		for _, n := range all {
			m.Files[filepath.Join(dir, n)] = []byte("x")
			m.RunResults[filepath.Join(dir, n)+":--version"] = executor.Result{Stdout: n + " v" + v + " (git abc, build x)\n"}
		}
	}
	for _, c := range []struct {
		name, running string
		set           func(*executor.MockExecutor)
		errText       string
	}{
		{"built tree", "1.2.3", func(m *executor.MockExecutor) { put(m, "/src/bin", "1.2.3") }, ""},
		{"downloaded into the installed directory", "1.2.3", func(m *executor.MockExecutor) { put(m, installedBinDir, "1.2.3") }, ""},
		{"plain clone over an older install", "1.2.2", func(m *executor.MockExecutor) { put(m, installedBinDir, "1.2.2") }, "bin/ is missing"},
		{"bin/ left from an older build", "1.2.3", func(m *executor.MockExecutor) { put(m, "/src/bin", "1.2.2") }, "is not version 1.2.3"},
		{"no binaries at all", "1.2.3", func(*executor.MockExecutor) {}, "is not built"},
		{"no VERSION", "1.2.3", func(m *executor.MockExecutor) { delete(m.Files, "/src/VERSION") }, "no VERSION file"},
	} {
		m := executor.NewMockExecutor()
		m.Files["/src/VERSION"] = []byte("1.2.3")
		version.Version = c.running
		c.set(m)
		err := checkSourceBinaries(m, "/src")
		if (err == nil) != (c.errText == "") || (err != nil && !strings.Contains(err.Error(), c.errText)) {
			t.Errorf("%s: error = %v, want %q", c.name, err, c.errText)
		}
	}
}

// Every option nftban update gives install.sh must exist in the installer: --yes did not, so
// update local and update git always failed.
func TestUpdatePassesOnlyInstallerFlags(t *testing.T) {
	sh, err := os.ReadFile("../../cli/lib/nftban/cli/cmd_update_methods.sh")
	if err != nil {
		t.Fatal(err)
	}
	flags, err := os.ReadFile("flags.go")
	if err != nil {
		t.Fatal(err)
	}
	calls := regexp.MustCompile(`bash "\$install_script"([^|]*)`).FindAllStringSubmatch(string(sh), -1)
	if len(calls) != 2 {
		t.Fatalf("install.sh calls found: %d, want 2 (update git, update local)", len(calls))
	}
	for _, c := range calls {
		for _, o := range regexp.MustCompile(`--([a-z-]+)`).FindAllStringSubmatch(c[1], -1) {
			if !strings.Contains(string(flags), `"`+o[1]+`"`) {
				t.Errorf("--%s is not an installer option", o[1])
			}
		}
	}
}

// install.sh without bin/ runs the installed installer, which may be older than this check. So the
// bootstrap itself refuses when the installed version is not the version of the tree.
func TestInstallShRefusesOtherInstalledVersion(t *testing.T) {
	b, err := os.ReadFile("../../install.sh")
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		have string
		exit int
	}{{"v1.2.3", 0}, {"v1.2.2", 5}} {
		tree, inst := t.TempDir(), t.TempDir()
		s := strings.ReplaceAll(strings.Replace(string(b), "[[ $EUID -eq 0 ]]", "true", 1), "/usr/lib/nftban/bin", inst)
		for p, body := range map[string]string{
			filepath.Join(tree, "install.sh"):       s,
			filepath.Join(tree, "VERSION"):          "1.2.3",
			filepath.Join(inst, "nftband"):          "#!/bin/sh\necho nftband " + c.have + "\n",
			filepath.Join(inst, "nftban-installer"): "#!/bin/sh\necho installer-ran\n",
		} {
			if err := os.WriteFile(p, []byte(body), 0o700); err != nil { // #nosec G306 -- test scripts must be executable
				t.Fatal(err)
			}
		}
		cmd := exec.Command("bash", filepath.Join(tree, "install.sh")) // #nosec G204 -- test script
		out, _ := cmd.CombinedOutput()
		if cmd.ProcessState.ExitCode() != c.exit || strings.Contains(string(out), "installer-ran") != (c.exit == 0) {
			t.Errorf("installed %s: exit %d, output %q", c.have, cmd.ProcessState.ExitCode(), out)
		}
	}
}
