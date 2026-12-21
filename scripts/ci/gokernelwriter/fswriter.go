// =============================================================================
// NFTBan v1.241 - FS-NOFOLLOW-001 Go scan (gokernelwriter -fs)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="gokernelwriter_fswriter"
// meta:type="ci"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="FS-NOFOLLOW-001 Go engine, reusing this analyzer's go/ast walk. With -fs it prints one TSV row per non-test Go call that opens, creates, truncates, chmods, chowns or renames onto a path BY NAME with a raw os API (os.WriteFile, ioutil.WriteFile, os.Create, os.OpenFile with a write flag and without O_NOFOLLOW, os.Chmod, os.Chown, os.Truncate, os.Rename/os.Link/os.Symlink destination, os.Mkdir/MkdirAll, os.CreateTemp/MkdirTemp directory), with the path resolved where it is a constant expression: string literals, + concatenation, filepath.Join/path.Join, package-level string constants and literal-initialised variables (also across packages of this module), and locals assigned once in the same function. internal/safety is not scanned: it is the approved helper. Rows: G<TAB>file<TAB>line<TAB>call<TAB>target<TAB>resolved(1|0). scripts/ci/check-artifact-class-authority.sh --fs-nofollow joins them with build/fhs-spec.yaml. Static analysis only."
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
	"bufio"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

// fsWriteCalls maps a raw os API to the index of the path argument it writes by name.
var fsWriteCalls = map[string]int{
	"os.WriteFile": 0, "ioutil.WriteFile": 0, "os.Create": 0, "os.OpenFile": 0,
	"os.Chmod": 0, "os.Chown": 0, "os.Truncate": 0,
	"os.Rename": 1, "os.Link": 1, "os.Symlink": 1,
	"os.Mkdir": 0, "os.MkdirAll": 0, "os.CreateTemp": 0, "os.MkdirTemp": 0,
}

// fsScopeSkip: the approved helper implementation and CI tooling are not product writers.
func fsScopeSkip(rel string) bool {
	return strings.HasPrefix(rel, "internal/safety/") || strings.HasPrefix(rel, "scripts/") ||
		strings.HasPrefix(rel, "tools/") || strings.HasPrefix(rel, "build/")
}

type fsFinding struct {
	Path, Call, Target string
	Line               int
	Resolved           bool
}

// fsIndex holds package-level string constants/vars: key "<dir>.<Name>".
type fsIndex struct {
	module string
	values map[string]ast.Expr
	files  map[string]*ast.File
	fset   *token.FileSet
}

func readModule(root string) string {
	f, err := os.Open(filepath.Join(root, "go.mod")) // #nosec G304 -- CI gate reads the repo's own go.mod
	if err != nil {
		return ""
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		if l := strings.TrimSpace(sc.Text()); strings.HasPrefix(l, "module ") {
			return strings.TrimSpace(strings.TrimPrefix(l, "module "))
		}
	}
	return ""
}

func buildFSIndex(root string, files []string) (*fsIndex, error) {
	ix := &fsIndex{module: readModule(root), values: map[string]ast.Expr{}, files: map[string]*ast.File{}, fset: token.NewFileSet()}
	for _, rel := range files {
		f, err := parser.ParseFile(ix.fset, filepath.Join(root, filepath.FromSlash(rel)), nil, parser.SkipObjectResolution)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", rel, err)
		}
		ix.files[rel] = f
		dir := path.Dir(rel)
		for _, d := range f.Decls {
			gd, ok := d.(*ast.GenDecl)
			if !ok || (gd.Tok != token.CONST && gd.Tok != token.VAR) {
				continue
			}
			for _, sp := range gd.Specs {
				vs, ok := sp.(*ast.ValueSpec)
				if !ok {
					continue
				}
				for i, n := range vs.Names {
					if i < len(vs.Values) {
						ix.values[dir+"."+n.Name] = vs.Values[i]
					}
				}
			}
		}
	}
	return ix, nil
}

type fsResolver struct {
	ix      *fsIndex
	dir     string
	imports map[string]string // alias -> repo-relative dir
	locals  map[string][]ast.Expr
}

func (r *fsResolver) str(e ast.Expr, depth int) (string, bool) {
	if depth > 12 || e == nil {
		return "", false
	}
	switch x := e.(type) {
	case *ast.BasicLit:
		return strLit(x)
	case *ast.ParenExpr:
		return r.str(x.X, depth+1)
	case *ast.BinaryExpr:
		if x.Op != token.ADD {
			return "", false
		}
		a, aok := r.str(x.X, depth+1)
		b, bok := r.str(x.Y, depth+1)
		return a + b, aok && bok
	case *ast.Ident:
		if vs := r.locals[x.Name]; len(vs) == 1 {
			return r.str(vs[0], depth+1)
		}
		if v, ok := r.ix.values[r.dir+"."+x.Name]; ok {
			return r.str(v, depth+1)
		}
	case *ast.SelectorExpr:
		if id, ok := x.X.(*ast.Ident); ok {
			if d, ok := r.imports[id.Name]; ok {
				if v, ok := r.ix.values[d+"."+x.Sel.Name]; ok {
					sub := &fsResolver{ix: r.ix, dir: d, imports: importsOf(r.ix, d), locals: nil}
					return sub.str(v, depth+1)
				}
			}
		}
	case *ast.CallExpr:
		if sel, ok := x.Fun.(*ast.SelectorExpr); ok {
			if id, ok := sel.X.(*ast.Ident); ok && (id.Name == "filepath" || id.Name == "path") && sel.Sel.Name == "Join" {
				parts := make([]string, 0, len(x.Args))
				for _, a := range x.Args {
					s, ok := r.str(a, depth+1)
					if !ok {
						return "", false
					}
					parts = append(parts, s)
				}
				return path.Join(parts...), true
			}
		}
	}
	return "", false
}

func importsOf(ix *fsIndex, dir string) map[string]string {
	m := map[string]string{}
	for rel, f := range ix.files {
		if path.Dir(rel) != dir {
			continue
		}
		for k, v := range fileImports(ix, f) {
			m[k] = v
		}
	}
	return m
}

func fileImports(ix *fsIndex, f *ast.File) map[string]string {
	m := map[string]string{}
	for _, im := range f.Imports {
		p, _ := strconv.Unquote(im.Path.Value)
		if ix.module == "" || !strings.HasPrefix(p, ix.module+"/") {
			continue
		}
		name := path.Base(p)
		if im.Name != nil {
			name = im.Name.Name
		}
		m[name] = strings.TrimPrefix(p, ix.module+"/")
	}
	return m
}

// openFlagWrites reports whether an os.OpenFile flag expression requests writing and
// lacks O_NOFOLLOW (identifier names only; an unreadable flag counts as a write).
func openFlagWrites(e ast.Expr) bool {
	names := map[string]bool{}
	ast.Inspect(e, func(n ast.Node) bool {
		switch x := n.(type) {
		case *ast.SelectorExpr:
			names[x.Sel.Name] = true
		case *ast.Ident:
			names[x.Name] = true
		}
		return true
	})
	if names["O_NOFOLLOW"] {
		return false
	}
	if len(names) == 0 {
		return true
	}
	for _, w := range []string{"O_WRONLY", "O_RDWR", "O_CREATE", "O_APPEND", "O_TRUNC"} {
		if names[w] {
			return true
		}
	}
	// a flag variable (not a literal set of O_* names) is unreadable: fail closed
	for n := range names {
		if !strings.HasPrefix(n, "O_") && n != "os" && n != "syscall" && n != "unix" {
			return true
		}
	}
	return false
}

func scanFSFile(ix *fsIndex, rel string) []fsFinding {
	f := ix.files[rel]
	var out []fsFinding
	imps := fileImports(ix, f)
	for _, d := range f.Decls {
		fd, ok := d.(*ast.FuncDecl)
		if !ok || fd.Body == nil {
			continue
		}
		locals := map[string][]ast.Expr{}
		ast.Inspect(fd.Body, func(n ast.Node) bool {
			if as, ok := n.(*ast.AssignStmt); ok && len(as.Lhs) == len(as.Rhs) {
				for i, l := range as.Lhs {
					if id, ok := l.(*ast.Ident); ok {
						locals[id.Name] = append(locals[id.Name], as.Rhs[i])
					}
				}
			}
			return true
		})
		r := &fsResolver{ix: ix, dir: path.Dir(rel), imports: imps, locals: locals}
		ast.Inspect(fd.Body, func(n ast.Node) bool {
			ce, ok := n.(*ast.CallExpr)
			if !ok {
				return true
			}
			sel, ok := ce.Fun.(*ast.SelectorExpr)
			if !ok {
				return true
			}
			pkg, ok := sel.X.(*ast.Ident)
			if !ok {
				return true
			}
			name := pkg.Name + "." + sel.Sel.Name
			idx, ok := fsWriteCalls[name]
			if !ok || idx >= len(ce.Args) {
				return true
			}
			if name == "os.OpenFile" && (len(ce.Args) < 2 || !openFlagWrites(ce.Args[1])) {
				return true
			}
			target, resolved := r.str(ce.Args[idx], 0)
			if !resolved {
				target = exprString(ce.Args[idx])
			}
			out = append(out, fsFinding{Path: rel, Line: ix.fset.Position(ce.Pos()).Line, Call: name, Target: target, Resolved: resolved})
			return true
		})
	}
	return out
}

// runFS prints the -fs TSV. Exit 0 on success, 2 when the scan cannot run.
func runFS(root string, w io.Writer) int {
	files, err := goFiles(root)
	if err != nil || len(files) == 0 {
		_, _ = fmt.Fprintf(os.Stderr, "fs scan: no Go files under %s: %v\n", root, err)
		return 2
	}
	ix, err := buildFSIndex(root, files)
	if err != nil {
		_, _ = fmt.Fprintf(os.Stderr, "fs scan: %v\n", err)
		return 2
	}
	var all []fsFinding
	for _, rel := range files {
		if fsScopeSkip(rel) {
			continue
		}
		all = append(all, scanFSFile(ix, rel)...)
	}
	sort.Slice(all, func(i, j int) bool {
		if all[i].Path != all[j].Path {
			return all[i].Path < all[j].Path
		}
		return all[i].Line < all[j].Line
	})
	for _, f := range all {
		res := "0"
		if f.Resolved {
			res = "1"
		}
		_, _ = fmt.Fprintf(w, "G\t%s\t%d\t%s\t%s\t%s\n", f.Path, f.Line, f.Call, strings.ReplaceAll(f.Target, "\t", " "), res)
	}
	return 0
}
