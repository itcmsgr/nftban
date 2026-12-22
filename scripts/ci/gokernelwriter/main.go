// =============================================================================
// NFTBan - Go kernel-writer static gate (v1.239)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="gokernelwriter"
// meta:type="ci-guard"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="CI-GO-KERNEL-WRITER-STATIC-GATE-001. Go counterpart of scripts/ci/check-nft-write-boundary.sh (shell only). Parses every non-test Go file with go/ast and reports each call that writes to nftables: a github.com/google/nftables Conn mutating method, an exec of nft with a mutating verb or -f, a sh -c string that runs a mutating nft command, or a call to an installer executor nft write wrapper. A write outside the files/packages listed in scripts/ci/data/go-kernel-writers-allowlist.tsv FAILS. Comments and string literals that only mention a method never match, because only call expressions are inspected. Static analysis only - reads files, invokes nothing."
//
// meta:inventory.files="scripts/ci/data/go-kernel-writers-allowlist.tsv"
// meta:inventory.binaries="go"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
//
// Usage: go run ./scripts/ci/gokernelwriter [-root DIR] [-allowlist FILE] [-v]
//
//	go run ./scripts/ci/gokernelwriter -fs [-root DIR]   (FS-NOFOLLOW-001 scan, fswriter.go)
//
// Exit status: 0 = no write outside the allowlist; 1 = at least one violation;
// 2 = the gate itself could not run (unreadable/malformed allowlist, unparseable
// Go file, unreadable tree). A Go file that does not parse is a failure, never a skip.
//
// What counts as a kernel write (call expressions only):
//
//	NETLINK-WRITE   in a file importing github.com/google/nftables, a call X.M(...) with M a
//	                Conn mutating method (AddRule, SetAddElements, DelTable, Flush, ...).
//	EXEC-NFT-WRITE  a call whose first argument (second, when the callee name contains
//	                Context/Timeout) is the literal "nft" or ".../nft", whose next literal
//	                verb is add/insert/delete/flush/create/replace/destroy/reset/rename or
//	                which passes -f/--file. A []string{"nft", ...} literal is read the same way.
//	EXEC-NFT-DYNAMIC as above, but the verb is not a literal and cannot be resolved from a
//	                []string{...} assignment in the same function. Fail-closed: counts as a write.
//	SHELL-NFT-WRITE a call passing "sh|bash" "-c" "<literal>" where the literal runs a
//	                mutating nft command.
//	WRAPPER-WRITE   a call of an installer executor nft write wrapper (NftAddElement,
//	                NftDeleteTable, NftLoad), so a new package cannot reach the kernel through them.
//
// Reads are not reported: nft list/get/monitor/describe, nft -c (check only), and netlink
// List*/Get* methods.
package main

import (
	"bufio"
	"errors"
	"flag"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

const nftablesImport = "github.com/google/nftables"

// netlinkMutators: github.com/google/nftables v0.3.0 (*Conn) methods that queue or commit a
// kernel change. List*/Get* readers are deliberately absent (GetObjReset resets counters).
var netlinkMutators = map[string]bool{
	"AddChain": true, "AddFlowtable": true, "AddObj": true, "AddObject": true, "AddRule": true,
	"AddSet": true, "AddTable": true, "CreateTable": true, "DelChain": true, "DeleteObject": true,
	"DelFlowtable": true, "DelRule": true, "DelSet": true, "DelTable": true, "Flush": true,
	"FlushChain": true, "FlushRuleset": true, "FlushSet": true, "FlushTable": true,
	"InsertRule": true, "ReplaceRule": true, "ResetNamedObjects": true, "ResetObject": true,
	"ResetObjects": true, "GetObjReset": true, "SetAddElements": true, "SetDeleteElements": true,
}

// writeWrappers: exported helpers whose call is itself an nft write (internal/installer/executor).
var writeWrappers = map[string]bool{"NftAddElement": true, "NftDeleteTable": true, "NftLoad": true}

var (
	writeVerbs = map[string]bool{"add": true, "insert": true, "delete": true, "flush": true,
		"create": true, "replace": true, "destroy": true, "reset": true, "rename": true}
	readVerbs = map[string]bool{"list": true, "get": true, "monitor": true, "describe": true, "help": true}
	shellRe   = regexp.MustCompile(`(^|[\s;&|(!])nft\s+(-[A-Za-z]+\s+)*(add|insert|delete|flush|create|replace|destroy|reset|rename|-f)(\s|$)`)
)

type finding struct {
	Path   string
	Line   int
	Kind   string
	Detail string
}

type entry struct {
	Path   string // repo-relative file, or directory prefix ending in "/"
	Class  string
	Reason string
	Line   int // line in the allowlist file
	hits   int
}

func (e *entry) matches(p string) bool {
	if strings.HasSuffix(e.Path, "/") {
		return strings.HasPrefix(p, e.Path)
	}
	return p == e.Path
}

var validClasses = map[string]bool{"APPROVED-WRITER": true, "OUTSIDE-BOUNDARY": true, "KNOWN-GAP": true}

func loadAllowlist(path string) ([]*entry, error) {
	f, err := os.Open(path) // #nosec G304 -- CI gate reads its own tracked allowlist
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	var out []*entry
	seen := map[string]bool{}
	sc := bufio.NewScanner(f)
	n := 0
	for sc.Scan() {
		n++
		line := sc.Text()
		if strings.TrimSpace(line) == "" || strings.HasPrefix(line, "#") {
			continue
		}
		cols := strings.Split(line, "\t")
		if len(cols) != 3 {
			return nil, fmt.Errorf("%s:%d: want 3 TAB-separated columns (path, class, reason), got %d", path, n, len(cols))
		}
		e := &entry{Path: cols[0], Class: cols[1], Reason: cols[2], Line: n}
		switch {
		case e.Path == "" || strings.HasPrefix(e.Path, "/") || strings.Contains(e.Path, ".."):
			return nil, fmt.Errorf("%s:%d: path must be repo-relative: %q", path, n, e.Path)
		case !validClasses[e.Class]:
			return nil, fmt.Errorf("%s:%d: unknown class %q (APPROVED-WRITER|OUTSIDE-BOUNDARY|KNOWN-GAP)", path, n, e.Class)
		case strings.TrimSpace(e.Reason) == "":
			return nil, fmt.Errorf("%s:%d: empty reason", path, n)
		case seen[e.Path]:
			return nil, fmt.Errorf("%s:%d: duplicate path %q", path, n, e.Path)
		}
		seen[e.Path] = true
		out = append(out, e)
	}
	return out, sc.Err()
}

// goFiles lists repo-relative non-test .go files under root (skips .git, vendor, testdata,
// and directories starting with "." or "_", like the go tool).
func goFiles(root string) ([]string, error) {
	var out []string
	err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		name := d.Name()
		if d.IsDir() {
			if p != root && (name == "vendor" || name == "testdata" || strings.HasPrefix(name, ".") || strings.HasPrefix(name, "_")) {
				return filepath.SkipDir
			}
			return nil
		}
		if strings.HasSuffix(name, ".go") && !strings.HasSuffix(name, "_test.go") {
			rel, rerr := filepath.Rel(root, p)
			if rerr != nil {
				return rerr
			}
			out = append(out, filepath.ToSlash(rel))
		}
		return nil
	})
	sort.Strings(out)
	return out, err
}

func strLit(e ast.Expr) (string, bool) {
	bl, ok := e.(*ast.BasicLit)
	if !ok || bl.Kind != token.STRING {
		return "", false
	}
	s, err := strconv.Unquote(bl.Value)
	return s, err == nil
}

// concatLit returns the literal parts of a "a" + x + "b" expression joined by a space.
func concatLit(e ast.Expr) (string, bool) {
	if s, ok := strLit(e); ok {
		return s, true
	}
	if be, ok := e.(*ast.BinaryExpr); ok && be.Op == token.ADD {
		l, lok := concatLit(be.X)
		r, rok := concatLit(be.Y)
		if lok || rok {
			return l + " " + r, true
		}
	}
	return "", false
}

// isNft: the nft binary by name or absolute path ("#!/usr/sbin/nft" in a template is not a command).
func isNft(s string) bool {
	return s == "nft" || (strings.HasPrefix(s, "/") && strings.HasSuffix(s, "/nft") && !strings.ContainsAny(s, " \t"))
}

func calleeName(fun ast.Expr) string {
	switch f := fun.(type) {
	case *ast.SelectorExpr:
		return f.Sel.Name
	case *ast.Ident:
		return f.Name
	case *ast.IndexExpr:
		return calleeName(f.X)
	}
	return ""
}

type verdict int

const (
	vNone verdict = iota
	vRead
	vWrite
	vDynamic
)

// classifyArgs reads the arguments that follow "nft": flags first, then the verb.
// resolve maps a non-literal argument to the first literal of a []string it was built from.
func classifyArgs(args []ast.Expr, resolve func(ast.Expr) (string, bool)) (verdict, string) {
	for _, a := range args {
		s, ok := strLit(a)
		if !ok {
			if s, ok = resolve(a); !ok {
				return vDynamic, "non-literal nft arguments"
			}
		}
		fields := strings.Fields(s)
		if len(fields) == 0 {
			continue
		}
		w := fields[0]
		switch {
		case w == "-c" || w == "--check":
			return vRead, "nft -c"
		case w == "-f" || w == "--file":
			return vWrite, "nft -f"
		case strings.HasPrefix(w, "-"):
			continue
		case writeVerbs[w]:
			return vWrite, "nft " + w
		case readVerbs[w]:
			return vRead, "nft " + w
		default:
			return vDynamic, "unrecognised nft verb " + strconv.Quote(w)
		}
	}
	return vNone, ""
}

type scanner struct {
	fset     *token.FileSet
	path     string
	netlink  bool
	findings []finding
	// sliceHeads: identifier -> first literal of every []string{...} it is assigned from in the
	// enclosing function (append([]string{...}, ...) included).
	sliceHeads map[string][]string
}

func (s *scanner) add(pos token.Pos, kind, detail string) {
	s.findings = append(s.findings, finding{Path: s.path, Line: s.fset.Position(pos).Line, Kind: kind, Detail: detail})
}

func sliceHead(e ast.Expr) (string, bool) {
	if ce, ok := e.(*ast.CallExpr); ok && calleeName(ce.Fun) == "append" && len(ce.Args) > 0 {
		return sliceHead(ce.Args[0])
	}
	cl, ok := e.(*ast.CompositeLit)
	if !ok || len(cl.Elts) == 0 {
		return "", false
	}
	return strLit(cl.Elts[0])
}

func (s *scanner) resolve(e ast.Expr) (string, bool) {
	id, ok := e.(*ast.Ident)
	if !ok {
		return "", false
	}
	heads := s.sliceHeads[id.Name]
	if len(heads) == 0 {
		return "", false
	}
	// Every assignment must agree on read vs write; a write anywhere wins.
	for _, h := range heads {
		if f := strings.Fields(h); len(f) > 0 && (writeVerbs[f[0]] || f[0] == "-f") {
			return h, true
		}
	}
	return heads[0], true
}

func (s *scanner) collectSliceHeads(body ast.Node) {
	s.sliceHeads = map[string][]string{}
	if body == nil {
		return
	}
	ast.Inspect(body, func(n ast.Node) bool {
		as, ok := n.(*ast.AssignStmt)
		if !ok || len(as.Lhs) != len(as.Rhs) {
			return true
		}
		for i, l := range as.Lhs {
			id, ok := l.(*ast.Ident)
			if !ok {
				continue
			}
			if h, ok := sliceHead(as.Rhs[i]); ok {
				s.sliceHeads[id.Name] = append(s.sliceHeads[id.Name], h)
			}
		}
		return true
	})
}

func (s *scanner) execArgs(pos token.Pos, args []ast.Expr, variadic bool) {
	v, why := classifyArgs(args, s.resolve)
	if v == vNone && variadic {
		v, why = vDynamic, "variadic nft arguments"
	}
	switch v {
	case vWrite:
		s.add(pos, "EXEC-NFT-WRITE", why)
	case vDynamic:
		s.add(pos, "EXEC-NFT-DYNAMIC", why)
	}
}

func (s *scanner) call(ce *ast.CallExpr) {
	name := calleeName(ce.Fun)
	if sel, ok := ce.Fun.(*ast.SelectorExpr); ok && s.netlink && netlinkMutators[name] {
		s.add(ce.Pos(), "NETLINK-WRITE", exprString(sel.X)+"."+name)
	}
	if writeWrappers[name] {
		s.add(ce.Pos(), "WRAPPER-WRITE", name)
	}
	// exec of nft: "nft" at index 0, or index 1 for ctx/timeout-first callees.
	idx := -1
	if len(ce.Args) > 0 {
		if v, ok := strLit(ce.Args[0]); ok && isNft(v) {
			idx = 0
		}
	}
	lname := strings.ToLower(name)
	if idx < 0 && len(ce.Args) > 1 && (strings.Contains(lname, "context") || strings.Contains(lname, "timeout") || strings.Contains(lname, "ctx")) {
		if v, ok := strLit(ce.Args[1]); ok && isNft(v) {
			idx = 1
		}
	}
	if idx >= 0 && idx < len(ce.Args)-1 {
		s.execArgs(ce.Pos(), ce.Args[idx+1:], ce.Ellipsis.IsValid())
	}
	// sh -c "<literal>"
	for i := 0; i+2 < len(ce.Args); i++ {
		sh, ok1 := strLit(ce.Args[i])
		dc, ok2 := strLit(ce.Args[i+1])
		if !ok1 || !ok2 || dc != "-c" {
			continue
		}
		if b := filepath.Base(sh); b != "sh" && b != "bash" {
			continue
		}
		if body, ok := concatLit(ce.Args[i+2]); ok && shellRe.MatchString(body) {
			s.add(ce.Pos(), "SHELL-NFT-WRITE", sh+" -c "+strconv.Quote(strings.TrimSpace(body)))
		}
	}
}

func exprString(e ast.Expr) string {
	switch x := e.(type) {
	case *ast.Ident:
		return x.Name
	case *ast.SelectorExpr:
		return exprString(x.X) + "." + x.Sel.Name
	case *ast.CallExpr:
		return exprString(x.Fun) + "()"
	case *ast.StarExpr:
		return "*" + exprString(x.X)
	case *ast.ParenExpr:
		return exprString(x.X)
	}
	return "<expr>"
}

func scanFile(root, rel string) ([]finding, error) {
	fset := token.NewFileSet()
	f, err := parser.ParseFile(fset, filepath.Join(root, filepath.FromSlash(rel)), nil, parser.SkipObjectResolution)
	if err != nil {
		return nil, err
	}
	s := &scanner{fset: fset, path: rel}
	for _, im := range f.Imports {
		if p, _ := strconv.Unquote(im.Path.Value); p == nftablesImport {
			s.netlink = true
		}
	}
	visit := func(body ast.Node) {
		s.collectSliceHeads(body)
		ast.Inspect(body, func(n ast.Node) bool {
			switch x := n.(type) {
			case *ast.FuncLit:
				return true // closures share the enclosing function's assignments
			case *ast.CallExpr:
				s.call(x)
			case *ast.CompositeLit:
				if len(x.Elts) > 1 {
					if v, ok := strLit(x.Elts[0]); ok && isNft(v) {
						s.execArgs(x.Pos(), x.Elts[1:], false)
					}
				}
			}
			return true
		})
	}
	for _, d := range f.Decls {
		visit(d)
	}
	return s.findings, nil
}

func run(root, allowPath string, verbose bool, w io.Writer) int {
	pass, fail := 0, 0
	ok := func(m string) { _, _ = fmt.Fprintf(w, "  [PASS] %s\n", m); pass++ }
	no := func(m string) { _, _ = fmt.Fprintf(w, "  [FAIL] %s\n", m); fail++ }

	entries, err := loadAllowlist(allowPath)
	if err != nil {
		_, _ = fmt.Fprintf(w, "  [FAIL] allowlist unusable: %v\n", err)
		return 2
	}
	files, err := goFiles(root)
	if err != nil {
		_, _ = fmt.Fprintf(w, "  [FAIL] cannot walk %s: %v\n", root, err)
		return 2
	}
	if len(files) == 0 {
		_, _ = fmt.Fprintf(w, "  [FAIL] no Go files under %s (vacuous run)\n", root)
		return 2
	}

	_, _ = fmt.Fprintln(w, "=== G-1. every Go file parses (fail-closed) ===")
	var all []finding
	parseErr := 0
	for _, rel := range files {
		found, err := scanFile(root, rel)
		if err != nil {
			no(fmt.Sprintf("G-1 %s does not parse: %v", rel, err))
			parseErr++
			continue
		}
		all = append(all, found...)
	}
	if parseErr == 0 {
		ok(fmt.Sprintf("G-1 %d non-test Go files parsed", len(files)))
	}

	_, _ = fmt.Fprintln(w, "=== G-2. no Go kernel write outside the approved writers ===")
	var bad []finding
	for _, f := range all {
		var hit *entry
		for _, e := range entries {
			if e.matches(f.Path) {
				hit = e
				break
			}
		}
		if hit == nil {
			bad = append(bad, f)
			continue
		}
		hit.hits++
		if verbose {
			_, _ = fmt.Fprintf(w, "  [ALLOW] %s:%d %s %s (%s)\n", f.Path, f.Line, f.Kind, f.Detail, hit.Class)
		}
	}
	for _, f := range bad {
		no(fmt.Sprintf("G-2 %s:%d %s %s — not in %s; route the write through the approved writer (nftbackend/setsync, under the writers lock) or add a reviewed allowlist entry", f.Path, f.Line, f.Kind, f.Detail, allowPath))
	}
	if len(bad) == 0 {
		ok(fmt.Sprintf("G-2 %d write site(s) found, all inside allowlisted paths", len(all)))
	}

	_, _ = fmt.Fprintln(w, "=== G-3. allowlist hygiene (unused entries warn) ===")
	for _, e := range entries {
		if e.hits == 0 {
			_, _ = fmt.Fprintf(w, "  [WARN] %s:%d %s (%s) matches no write site — remove it or fix the path\n", allowPath, e.Line, e.Path, e.Class)
		} else {
			_, _ = fmt.Fprintf(w, "  [INFO] %-60s %-15s %3d site(s)\n", e.Path, e.Class, e.hits)
		}
	}
	_, _ = fmt.Fprintf(w, "\nRESULT: %d passed, %d failed\n", pass, fail)
	if parseErr > 0 {
		return 2
	}
	if fail > 0 {
		return 1
	}
	return 0
}

func main() {
	root := flag.String("root", ".", "repository root to scan")
	allow := flag.String("allowlist", "", "allowlist TSV (default <root>/scripts/ci/data/go-kernel-writers-allowlist.tsv)")
	verbose := flag.Bool("v", false, "print every allowlisted write site")
	fsScan := flag.Bool("fs", false, "FS-NOFOLLOW-001: print by-name filesystem write calls as TSV (see fswriter.go) instead of the kernel-writer gate")
	flag.Parse()
	if *fsScan {
		os.Exit(runFS(*root, os.Stdout))
	}
	if *allow == "" {
		*allow = filepath.Join(*root, "scripts", "ci", "data", "go-kernel-writers-allowlist.tsv")
	}
	if _, err := os.Stat(*root); errors.Is(err, fs.ErrNotExist) {
		_, _ = fmt.Fprintf(os.Stderr, "root %s does not exist\n", *root)
		os.Exit(2)
	}
	os.Exit(run(*root, *allow, *verbose, os.Stdout))
}
