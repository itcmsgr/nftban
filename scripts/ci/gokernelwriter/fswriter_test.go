// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// fsTree writes a throwaway module (fixture files only) and returns its root.
func fsTree(t *testing.T, files map[string]string) string {
	t.Helper()
	root := t.TempDir()
	files["go.mod"] = "module example.com/m\n\ngo 1.22\n"
	for rel, body := range files {
		p := filepath.Join(root, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return root
}

func fsRows(t *testing.T, root string) []string {
	t.Helper()
	var out bytes.Buffer
	if rc := runFS(root, &out); rc != 0 {
		t.Fatalf("runFS rc=%d", rc)
	}
	return strings.Split(strings.TrimSpace(out.String()), "\n")
}

func TestFSResolvesParamsFieldsAndLocals(t *testing.T) {
	root := fsTree(t, map[string]string{
		"internal/a/a.go": `package a

import (
	"os"
	"path/filepath"
)

const Base = "/var/lib/x"

type cfg struct{ Dir string }

func write(p string) error { return os.WriteFile(p, nil, 0o600) }

func Caller() error {
	if err := write(filepath.Join(Base, "one.json")); err != nil {
		return err
	}
	return write("/run/x/two.json")
}

func Field() error {
	c := cfg{Dir: "/var/log/x"}
	_ = c
	var c2 cfg
	c2.Dir = Base + "/sub"
	return os.MkdirAll(c2.Dir, 0o750)
}

func Local(alt bool) error {
	p := "/var/cache/x/a"
	if alt {
		p = "/var/cache/x/b"
	}
	return os.Remove(p) // not a write call: never reported
}

func LocalWrite(alt bool) error {
	p := "/var/cache/x/a"
	if alt {
		p = "/var/cache/x/b"
	}
	return os.WriteFile(filepath.Dir(p)+"/c", nil, 0o600)
}
`,
		"cmd/b/main.go": `package main

import (
	"os"

	"example.com/m/internal/a"
)

func main() {
	_ = a.Caller()
	name := os.Getenv("X")
	_ = os.WriteFile(name, nil, 0o600)
}
`,
	})
	got := strings.Join(fsRows(t, root), "\n")
	for _, want := range []string{
		"internal/a/a.go\t12\tos.WriteFile\t/run/x/two.json\t1",
		"internal/a/a.go\t12\tos.WriteFile\t/var/lib/x/one.json\t1",
		"os.MkdirAll\t/var/lib/x/sub\t1",
		"os.MkdirAll\t/var/log/x\t1",
		"os.WriteFile\t/var/cache/x/c\t1",
		"cmd/b/main.go\t12\tos.WriteFile\tname\t0", // dynamic: stays unresolved (fail-closed)
	} {
		if !strings.Contains(got, want) {
			t.Errorf("missing row %q in:\n%s", want, got)
		}
	}
	if strings.Contains(got, "os.Remove") {
		t.Errorf("os.Remove is not a write call:\n%s", got)
	}
}

func TestFSParamWithoutCallSiteStaysUnresolved(t *testing.T) {
	root := fsTree(t, map[string]string{
		"internal/a/a.go": `package a

import "os"

// W has no call site in the module: its parameter cannot be proven.
func W(p string) error { return os.WriteFile(p, nil, 0o600) }
`,
	})
	got := strings.Join(fsRows(t, root), "\n")
	if !strings.Contains(got, "os.WriteFile\tp\t0") {
		t.Errorf("want the parameter unresolved:\n%s", got)
	}
}
