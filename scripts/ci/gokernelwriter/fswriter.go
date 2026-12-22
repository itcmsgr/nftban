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
// meta:description="FS-NOFOLLOW-001 Go engine, reusing this analyzer's go/ast walk. With -fs it prints one TSV row per non-test Go call that opens, creates, truncates, chmods, chowns or renames onto a path BY NAME with a raw os API (os.WriteFile, ioutil.WriteFile, os.Create, os.OpenFile with a write flag and without O_NOFOLLOW, os.Chmod, os.Chown, os.Truncate, os.Rename/os.Link/os.Symlink destination, os.Mkdir/MkdirAll, os.CreateTemp/MkdirTemp directory), with the path resolved to the set of strings it can hold: string literals, + concatenation, filepath.Join/Dir/Clean/Base (and path.*), package-level constants and variables (also across packages of this module), every assignment of a local, a function parameter through every call site in the module (methods matched by name), and a struct field through every value assigned to that field name (composite literals and x.F = v). Any part that is not a constant expression leaves the site unresolved (fail-closed). internal/safety is not scanned: it is the approved helper. Rows: G<TAB>file<TAB>line<TAB>call<TAB>target<TAB>resolved(1|0). scripts/ci/check-artifact-class-authority.sh --fs-nofollow joins them with build/fhs-spec.yaml. Static analysis only."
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

// fsIndex holds what the resolver needs across the module: package-level values
// ("<dir>.<Name>"), functions and methods by package, every call site, and every value
// assigned to a struct field (by field name).
type fsIndex struct {
	module string
	values map[string]ast.Expr
	files  map[string]*ast.File
	fset   *token.FileSet
	funcs  map[string][]*fsFunc // "<dir>.<Name>" for functions, "<dir>.method.<Name>" for methods
	calls  map[*fsFunc][]fsCall
	fields map[string][]fsSite // field name -> assigned values
}

type fsFunc struct {
	decl   *ast.FuncDecl
	rel    string
	params map[string]int // parameter name -> argument index (variadic excluded)
}

type fsCall struct {
	args   []ast.Expr
	caller *fsFunc
}

type fsSite struct {
	expr ast.Expr
	fn   *fsFunc // enclosing function (nil at package level)
	rel  string
}

func readModule(root string) string {
	f, err := os.Open(filepath.Clean(filepath.Join(root, "go.mod"))) // #nosec G304 -- CI gate reads the repo's own go.mod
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

func funcKey(rel string, fd *ast.FuncDecl) string {
	if fd.Recv != nil {
		return path.Dir(rel) + ".method." + fd.Name.Name
	}
	return path.Dir(rel) + "." + fd.Name.Name
}

func buildFSIndex(root string, files []string) (*fsIndex, error) {
	ix := &fsIndex{module: readModule(root), values: map[string]ast.Expr{}, files: map[string]*ast.File{},
		fset: token.NewFileSet(), funcs: map[string][]*fsFunc{}, calls: map[*fsFunc][]fsCall{}, fields: map[string][]fsSite{}}
	byDecl := map[*ast.FuncDecl]*fsFunc{}
	for _, rel := range files {
		f, err := parser.ParseFile(ix.fset, filepath.Join(root, filepath.FromSlash(rel)), nil, parser.SkipObjectResolution)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", rel, err)
		}
		ix.files[rel] = f
		dir := path.Dir(rel)
		for _, d := range f.Decls {
			switch x := d.(type) {
			case *ast.GenDecl:
				if x.Tok != token.CONST && x.Tok != token.VAR {
					continue
				}
				for _, sp := range x.Specs {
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
			case *ast.FuncDecl:
				fn := &fsFunc{decl: x, rel: rel, params: map[string]int{}}
				i := 0
				for _, fl := range x.Type.Params.List {
					_, variadic := fl.Type.(*ast.Ellipsis)
					if len(fl.Names) == 0 {
						i++
						continue
					}
					for _, n := range fl.Names {
						if !variadic {
							fn.params[n.Name] = i
						}
						i++
					}
				}
				byDecl[x] = fn
				k := funcKey(rel, x)
				ix.funcs[k] = append(ix.funcs[k], fn)
			}
		}
	}
	// call sites and field assignments, with their enclosing function
	for rel, f := range ix.files {
		imps := fileImports(ix, f)
		dir := path.Dir(rel)
		for _, d := range f.Decls {
			var enc *fsFunc
			if fd, ok := d.(*ast.FuncDecl); ok {
				enc = byDecl[fd]
			}
			ast.Inspect(d, func(n ast.Node) bool {
				switch x := n.(type) {
				case *ast.CallExpr:
					for _, callee := range ix.callees(dir, imps, x.Fun) {
						ix.calls[callee] = append(ix.calls[callee], fsCall{args: x.Args, caller: enc})
					}
				case *ast.KeyValueExpr:
					if id, ok := x.Key.(*ast.Ident); ok {
						ix.fields[id.Name] = append(ix.fields[id.Name], fsSite{expr: x.Value, fn: enc, rel: rel})
					}
				case *ast.AssignStmt:
					for i, l := range x.Lhs {
						if se, ok := l.(*ast.SelectorExpr); ok {
							var v ast.Expr // nil = not a single value: poisons the field
							if len(x.Lhs) == len(x.Rhs) {
								v = x.Rhs[i]
							}
							ix.fields[se.Sel.Name] = append(ix.fields[se.Sel.Name], fsSite{expr: v, fn: enc, rel: rel})
						}
					}
				}
				return true
			})
		}
	}
	return ix, nil
}

// callees maps a call's function expression to the module functions it can reach:
// a same-package function, an imported package's function, or (for any x.M call) every
// method named M in the module. Over-approximation keeps the value sets complete.
func (ix *fsIndex) callees(dir string, imps map[string]string, fun ast.Expr) []*fsFunc {
	switch f := fun.(type) {
	case *ast.Ident:
		return ix.funcs[dir+"."+f.Name]
	case *ast.SelectorExpr:
		if id, ok := f.X.(*ast.Ident); ok {
			if d, ok := imps[id.Name]; ok {
				return ix.funcs[d+"."+f.Sel.Name]
			}
		}
		var out []*fsFunc
		for k, fs := range ix.funcs {
			if strings.HasSuffix(k, ".method."+f.Sel.Name) {
				out = append(out, fs...)
			}
		}
		return out
	}
	return nil
}

const fsMaxValues = 32

type fsCtx struct {
	ix      *fsIndex
	dir     string
	imports map[string]string
	fn      *fsFunc
	locals  map[string][]ast.Expr // nil entry = a definition that is not a single value
}

func (ix *fsIndex) ctxFor(rel string, fn *fsFunc) *fsCtx {
	c := &fsCtx{ix: ix, dir: path.Dir(rel), imports: fileImports(ix, ix.files[rel]), fn: fn, locals: map[string][]ast.Expr{}}
	if fn == nil || fn.decl.Body == nil {
		return c
	}
	ast.Inspect(fn.decl.Body, func(n ast.Node) bool {
		switch x := n.(type) {
		case *ast.AssignStmt:
			for i, l := range x.Lhs {
				if id, ok := l.(*ast.Ident); ok {
					var v ast.Expr
					if len(x.Lhs) == len(x.Rhs) && (x.Tok == token.ASSIGN || x.Tok == token.DEFINE) {
						v = x.Rhs[i]
					}
					c.locals[id.Name] = append(c.locals[id.Name], v)
				}
			}
		case *ast.ValueSpec:
			for i, nm := range x.Names {
				var v ast.Expr
				if i < len(x.Values) && len(x.Names) == len(x.Values) {
					v = x.Values[i]
				}
				c.locals[nm.Name] = append(c.locals[nm.Name], v)
			}
		case *ast.RangeStmt:
			for _, e := range []ast.Expr{x.Key, x.Value} {
				if id, ok := e.(*ast.Ident); ok {
					c.locals[id.Name] = append(c.locals[id.Name], nil)
				}
			}
		}
		return true
	})
	return c
}

type fsStack map[string]bool

// str resolves e to every string it can hold. ok=false when any path is not a constant
// expression (fail-closed: an unresolved site stays a finding).
func (c *fsCtx) str(e ast.Expr, st fsStack, depth int) ([]string, bool) {
	if depth > 24 || e == nil {
		return nil, false
	}
	switch x := e.(type) {
	case *ast.BasicLit:
		s, ok := strLit(x)
		return []string{s}, ok
	case *ast.ParenExpr:
		return c.str(x.X, st, depth+1)
	case *ast.BinaryExpr:
		if x.Op != token.ADD {
			return nil, false
		}
		a, aok := c.str(x.X, st, depth+1)
		b, bok := c.str(x.Y, st, depth+1)
		if !aok || !bok {
			return nil, false
		}
		return cross(a, b, func(p, q string) string { return p + q })
	case *ast.Ident:
		return c.ident(x.Name, st, depth)
	case *ast.SelectorExpr:
		if id, ok := x.X.(*ast.Ident); ok {
			if d, ok := c.imports[id.Name]; ok {
				if v, ok := c.ix.values[d+"."+x.Sel.Name]; ok {
					sub := &fsCtx{ix: c.ix, dir: d, imports: importsOf(c.ix, d), locals: map[string][]ast.Expr{}}
					return sub.str(v, st, depth+1)
				}
				return nil, false
			}
		}
		return c.field(x.Sel.Name, st, depth)
	case *ast.CallExpr:
		sel, ok := x.Fun.(*ast.SelectorExpr)
		if !ok {
			return nil, false
		}
		id, ok := sel.X.(*ast.Ident)
		if !ok || (id.Name != "filepath" && id.Name != "path") {
			return nil, false
		}
		switch sel.Sel.Name {
		case "Join":
			acc := []string{""}
			for i, a := range x.Args {
				v, ok := c.str(a, st, depth+1)
				if !ok {
					return nil, false
				}
				first := i == 0
				var aok bool
				acc, aok = cross(acc, v, func(p, q string) string {
					if first {
						return q
					}
					return p + "/" + q
				})
				if !aok {
					return nil, false
				}
			}
			for i := range acc {
				acc[i] = path.Clean(acc[i])
			}
			return acc, true
		case "Dir", "Clean", "Base":
			if len(x.Args) != 1 {
				return nil, false
			}
			v, ok := c.str(x.Args[0], st, depth+1)
			if !ok {
				return nil, false
			}
			out := make([]string, len(v))
			for i, s := range v {
				switch sel.Sel.Name {
				case "Dir":
					out[i] = path.Dir(s)
				case "Clean":
					out[i] = path.Clean(s)
				default:
					out[i] = path.Base(s)
				}
			}
			return out, true
		}
	}
	return nil, false
}

func cross(a, b []string, f func(p, q string) string) ([]string, bool) {
	if len(a)*len(b) > fsMaxValues {
		return nil, false
	}
	seen := map[string]bool{}
	var out []string
	for _, p := range a {
		for _, q := range b {
			if v := f(p, q); !seen[v] {
				seen[v] = true
				out = append(out, v)
			}
		}
	}
	return out, true
}

// union resolves every expression and merges the results; one failure fails the whole set.
func union(parts [][]string) ([]string, bool) {
	seen := map[string]bool{}
	var out []string
	for _, p := range parts {
		for _, v := range p {
			if !seen[v] {
				seen[v] = true
				out = append(out, v)
			}
		}
	}
	return out, len(out) > 0 && len(out) <= fsMaxValues
}

func (c *fsCtx) ident(name string, st fsStack, depth int) ([]string, bool) {
	var parts [][]string
	defs, isLocal := c.locals[name]
	for _, d := range defs {
		if d == nil {
			return nil, false
		}
		v, ok := c.str(d, st, depth+1)
		if !ok {
			return nil, false
		}
		parts = append(parts, v)
	}
	if c.fn != nil {
		if idx, ok := c.fn.params[name]; ok {
			key := fmt.Sprintf("%p:%s", c.fn, name)
			if st[key] {
				return nil, false
			}
			calls := c.ix.calls[c.fn]
			if len(calls) == 0 {
				return nil, false
			}
			st2 := fsStack{key: true}
			for k := range st {
				st2[k] = true
			}
			for _, cl := range calls {
				if idx >= len(cl.args) {
					return nil, false
				}
				rel := c.fn.rel
				if cl.caller != nil {
					rel = cl.caller.rel
				}
				v, ok := c.ix.ctxFor(rel, cl.caller).str(cl.args[idx], st2, depth+1)
				if !ok {
					return nil, false
				}
				parts = append(parts, v)
			}
			return union(parts)
		}
	}
	if isLocal {
		return union(parts)
	}
	if v, ok := c.ix.values[c.dir+"."+name]; ok {
		return c.str(v, st, depth+1)
	}
	return nil, false
}

func (c *fsCtx) field(name string, st fsStack, depth int) ([]string, bool) {
	key := "field:" + name
	if st[key] {
		return nil, false
	}
	sites := c.ix.fields[name]
	if len(sites) == 0 {
		return nil, false
	}
	st2 := fsStack{key: true}
	for k := range st {
		st2[k] = true
	}
	var parts [][]string
	for _, s := range sites {
		if s.expr == nil {
			return nil, false
		}
		v, ok := c.ix.ctxFor(s.rel, s.fn).str(s.expr, st2, depth+1)
		if !ok {
			return nil, false
		}
		parts = append(parts, v)
	}
	return union(parts)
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

func scanFSFile(ix *fsIndex, rel string, byDecl map[*ast.FuncDecl]*fsFunc) []fsFinding {
	f := ix.files[rel]
	var out []fsFinding
	for _, d := range f.Decls {
		fd, ok := d.(*ast.FuncDecl)
		if !ok || fd.Body == nil {
			continue
		}
		c := ix.ctxFor(rel, byDecl[fd])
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
			line := ix.fset.Position(ce.Pos()).Line
			vals, resolved := c.str(ce.Args[idx], fsStack{}, 0)
			if !resolved {
				out = append(out, fsFinding{Path: rel, Line: line, Call: name, Target: exprString(ce.Args[idx])})
				return true
			}
			for _, v := range vals {
				out = append(out, fsFinding{Path: rel, Line: line, Call: name, Target: v, Resolved: true})
			}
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
	byDecl := map[*ast.FuncDecl]*fsFunc{}
	for _, fs := range ix.funcs {
		for _, fn := range fs {
			byDecl[fn.decl] = fn
		}
	}
	var all []fsFinding
	for _, rel := range files {
		if fsScopeSkip(rel) {
			continue
		}
		all = append(all, scanFSFile(ix, rel, byDecl)...)
	}
	sort.Slice(all, func(i, j int) bool {
		if all[i].Path != all[j].Path {
			return all[i].Path < all[j].Path
		}
		if all[i].Line != all[j].Line {
			return all[i].Line < all[j].Line
		}
		return all[i].Target < all[j].Target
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
