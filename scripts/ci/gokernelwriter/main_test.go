// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="gokernelwriter_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Non-vacuity of the Go kernel-writer gate (CI-GO-KERNEL-WRITER-STATIC-GATE-001): injected netlink/exec/sh -c/wrapper writes outside the allowlist fail, reads and comments/strings that mention AddRule do not, allowlisted writes pass, stale entries warn, unparseable files and malformed allowlists fail closed. Hermetic: temp-dir fixtures, nothing executed."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package main

import (
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func writeTree(t *testing.T, files map[string]string) string {
	t.Helper()
	root := t.TempDir()
	for rel, body := range files {
		p := filepath.Join(root, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(p), 0o750); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return root
}

func runTree(t *testing.T, root, allow string) (int, string) {
	t.Helper()
	ap := filepath.Join(root, "allow.tsv")
	if err := os.WriteFile(ap, []byte(allow), 0o600); err != nil {
		t.Fatal(err)
	}
	var sb strings.Builder
	rc := run(root, ap, true, &sb)
	return rc, sb.String()
}

// Reads, comments and strings that only mention a mutator: must produce no finding.
const cleanFile = `package metrics

import (
	"context"
	"fmt"
	"os/exec"

	"github.com/google/nftables"
)

// conn.AddRule(&nftables.Rule{}) and conn.SetAddElements(s, e) in a comment are not calls.
var doc = "conn.AddRule(r); conn.Flush(); nft add element ip nftban x { 1.2.3.4 }"
var tmpl = []string{"#!/usr/sbin/nft", "table ip nftban {"}
var listCmd = []string{"nft", "-a", "list", "ruleset"}

func read(ctx context.Context, c *nftables.Conn, set *nftables.Set) error {
	_, _ = c.ListTables()
	_, _ = c.GetSetElements(set)
	_ = exec.Command("nft", "-j", "list", "set", "ip", "nftban", "x").Run()
	_ = exec.CommandContext(ctx, "nft", "-c", "-f", "/tmp/x.nft").Run()
	args := []string{"get", "element", "ip", "nftban", "x", "{ 192.0.2.1 }"}
	_ = exec.Command("nft", args...).Run()
	_ = exec.Command("sh", "-c", "nft list ruleset").Run()
	return fmt.Errorf("nft add element: %s", doc)
}
`

// One write of every kind, in a package that is not an approved writer.
const injectedFile = `package metrics

import (
	"context"
	"os/exec"

	"github.com/google/nftables"

	"example.invalid/procenv"
)

type inst interface{ NftAddElement(f, t, s, e string) error; NftLoad(content string) error }

func write(ctx context.Context, conn *nftables.Conn, t *nftables.Table, s *nftables.Set, x inst, dyn []string) {
	conn.AddRule(&nftables.Rule{Table: t})
	_ = conn.SetAddElements(s, []nftables.SetElement{{Key: []byte{192, 0, 2, 1}}})
	_ = conn.Flush()
	_ = exec.Command("nft", "add", "element", "ip", "nftban", "x", "{ 192.0.2.1 }").Run()
	_ = procenv.CommandContext(ctx, "/usr/sbin/nft", "-f", "/tmp/r.nft").Run()
	_ = exec.Command("nft", dyn...).Run()
	_ = exec.Command("bash", "-c", "nft flush set ip nftban x").Run()
	_ = x.NftAddElement("ip", "nftban", "x", "192.0.2.1")
	_ = x.NftLoad("flush ruleset")
}
`

func TestCleanTreePasses(t *testing.T) {
	root := writeTree(t, map[string]string{"internal/metrics/read.go": cleanFile})
	rc, out := runTree(t, root, "")
	if rc != 0 || strings.Contains(out, "[FAIL]") {
		t.Fatalf("clean tree: rc=%d, want 0\n%s", rc, out)
	}
	if !strings.Contains(out, "0 write site(s) found") {
		t.Fatalf("clean tree must report zero write sites (comment/string/read false positive?)\n%s", out)
	}
}

func TestInjectedWritesFail(t *testing.T) {
	root := writeTree(t, map[string]string{
		"internal/metrics/read.go":   cleanFile,
		"internal/metrics/inject.go": injectedFile,
	})
	rc, out := runTree(t, root, "")
	if rc != 1 {
		t.Fatalf("injected writes: rc=%d, want 1\n%s", rc, out)
	}
	for _, want := range []string{
		"inject.go:15 NETLINK-WRITE conn.AddRule",
		"inject.go:16 NETLINK-WRITE conn.SetAddElements",
		"inject.go:17 NETLINK-WRITE conn.Flush",
		"inject.go:18 EXEC-NFT-WRITE nft add",
		"inject.go:19 EXEC-NFT-WRITE nft -f",
		"inject.go:20 EXEC-NFT-DYNAMIC",
		"inject.go:21 SHELL-NFT-WRITE",
		"inject.go:22 WRAPPER-WRITE NftAddElement",
		"inject.go:23 WRAPPER-WRITE NftLoad",
	} {
		if !strings.Contains(out, "[FAIL] G-2 internal/metrics/"+want) {
			t.Errorf("missing FAIL for %q", want)
		}
	}
	if strings.Contains(out, "read.go:") {
		t.Errorf("read-only file produced a finding\n%s", out)
	}
	if t.Failed() {
		t.Log(out)
	}
}

func TestAllowlistedWritesPassAndStaleEntriesWarn(t *testing.T) {
	root := writeTree(t, map[string]string{
		"internal/setsync/w.go":     injectedFile,
		"internal/installer/w.go":   injectedFile,
		"internal/metrics/read.go":  cleanFile,
		"internal/elsewhere/doc.go": "package elsewhere\n",
	})
	allow := "# comment\n" +
		"internal/setsync/\tAPPROVED-WRITER\ttest writer\n" +
		"internal/installer/w.go\tKNOWN-GAP\ttest gap\n" +
		"internal/gone.go\tOUTSIDE-BOUNDARY\tstale\n"
	rc, out := runTree(t, root, allow)
	if rc != 0 {
		t.Fatalf("allowlisted writes: rc=%d, want 0\n%s", rc, out)
	}
	if !strings.Contains(out, "[WARN]") || !strings.Contains(out, "internal/gone.go") {
		t.Fatalf("stale entry must WARN\n%s", out)
	}
	if !strings.Contains(out, "[ALLOW] internal/setsync/w.go:15 NETLINK-WRITE") {
		t.Fatalf("verbose output must list allowlisted sites\n%s", out)
	}
}

// The allowlist entry for the installer's MockExecutor rests on one fact: it cannot run a
// command. This fails if mock.go gains an import or a call that could.
func TestMockExecutorCannotExecute(t *testing.T) {
	const p = "../../../internal/installer/executor/mock.go"
	f, err := parser.ParseFile(token.NewFileSet(), p, nil, parser.SkipObjectResolution)
	if err != nil {
		t.Fatal(err)
	}
	// strconv (v1.242): text to number and back, for the port check of the mock; it starts nothing.
	allowed := map[string]bool{"context": true, "fmt": true, "os": true, "strconv": true, "strings": true, "sync": true, "time": true}
	for _, im := range f.Imports {
		if v, _ := strconv.Unquote(im.Path.Value); !allowed[v] {
			t.Errorf("mock.go imports %q: review whether it can execute a command, then the allowlist entry", v)
		}
	}
	ast.Inspect(f, func(n ast.Node) bool {
		if id, ok := n.(*ast.Ident); ok && (id.Name == "StartProcess" || id.Name == "RealExecutor") {
			t.Errorf("mock.go refers to %s", id.Name)
		}
		return true
	})
}

func TestFailClosed(t *testing.T) {
	root := writeTree(t, map[string]string{"internal/metrics/bad.go": "package metrics\nfunc {\n"})
	if rc, out := runTree(t, root, ""); rc != 2 {
		t.Fatalf("unparseable file: rc=%d, want 2\n%s", rc, out)
	}
	root = writeTree(t, map[string]string{"internal/metrics/read.go": cleanFile})
	for name, allow := range map[string]string{
		"two columns":   "internal/x.go\tKNOWN-GAP\n",
		"bad class":     "internal/x.go\tFINE\treason\n",
		"absolute path": "/etc/x.go\tKNOWN-GAP\treason\n",
		"duplicate":     "a.go\tKNOWN-GAP\tr\na.go\tKNOWN-GAP\tr\n",
	} {
		if rc, out := runTree(t, root, allow); rc != 2 {
			t.Errorf("%s allowlist: rc=%d, want 2\n%s", name, rc, out)
		}
	}
	empty := t.TempDir()
	if rc, out := runTree(t, empty, ""); rc != 2 {
		t.Fatalf("empty tree must be a vacuous-run failure: rc=%d\n%s", rc, out)
	}
}
