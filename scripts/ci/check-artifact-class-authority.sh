#!/usr/bin/env bash
# =============================================================================
# NFTBan - artifact class authority guard (v1.228.5)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="check-artifact-class-authority"
# meta:type="ci-guard"
# meta:version="1.1.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-08-06"
# meta:description="v1.228.5 RECURRENCE guard for the FHS/log-authority class defect. The prior guards could not have caught that defect because they verified CONSISTENCY (does the writer match the test?) rather than CORRECTNESS (is the expectation itself right?) - logs_truth_v150_test.sh affirmatively asserted /var/lib/nftban/permissions_audit.log, so CI defended the misplacement. This guard derives correctness from a DECLARED artifact_class in the canonical build/fhs-spec.yaml instead of pinning path strings, so a newly added artifact cannot pass by merely being self-consistent. Rules: every declared directory carries an artifact_class; class determines the legal FHS root (log->/var/log, state->/var/lib, cache->/var/cache, runtime->/run, config->/etc); only class=log may be a logrotate target and every logrotate target must be class=log; class=state may never be rotated; each artifact declares exactly one retention_owner. Reads the GENERATOR (internal/logretention/inventory.go) as the rotation authority because /etc/logrotate.d/nftban is a %ghost regenerated at postinstall - a template-only fix is reverted on install. Static analysis only - reads files, invokes nothing, contacts no host. v1.241 --fs-nofollow (gate FS-NOFOLLOW-001): reads the fs_contract block of every directory another account than root can change, runs the shell engine (scripts/ci/fs_nofollow_shell_scan.py, cross-file resolver) and the Go engine (go run ./scripts/ci/gokernelwriter -fs, go/ast), and reports every by-name write into such a directory whose declared writers include root and that does not go through the safe helpers (nftban_atomic_write/append, internal/safety), every in-scope site the engines cannot resolve, and every contract that is missing a field or declares an exception (zero allowlist). v1.242 (D14-GATE): blocking by default against the counted baseline data/fs-nofollow-baseline.tsv (a new finding or a stale row exits 1); FS_NOFOLLOW_MODE=report prints every finding and exits 0."
# meta:input="build/fhs-spec.yaml, internal/logretention/inventory.go"
# meta:output="PASS/FAIL per rule; exit 0 on all-pass, 1 on any violation"
# meta:depends="bash,python3"
# meta:inventory.files="scripts/ci/data/fs-nofollow-baseline.tsv"
# meta:inventory.binaries="bash,python3,go"
# meta:inventory.env_vars="FS_NOFOLLOW_MODE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
# R-6 (v1.241 D22): a root-owned declared directory under a recursive file rule owned by another
# account must be excluded from it. Not covered on purpose: service-account-owned directories where
# root is a co-writer (D13 class, decided separately).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT" || exit 1

if [[ "${1:-}" == --fs-nofollow ]]; then
    # ---------------------------------------------------------------------
    # FS-NOFOLLOW-001 (v1.241). Blocking since v1.242 (D14-GATE): the findings are
    # compared with data/fs-nofollow-baseline.tsv, key = rule + file + write and its
    # source line. A new finding fails, and so does a row that no longer matches.
    # report prints every finding and exits 0 (local use, never in CI).
    # After a repair: --fs-nofollow --emit-baseline > the baseline file.
    # ---------------------------------------------------------------------
    mode="${FS_NOFOLLOW_MODE:-blocking}"
    baseline="scripts/ci/data/fs-nofollow-baseline.tsv"
    case "$mode" in report|blocking) ;; *) echo "  [FAIL] FS_NOFOLLOW_MODE must be report or blocking, not '$mode'"; exit 2 ;; esac
    work="$(mktemp -d)" || exit 2
    trap 'rm -rf -- "$work"' EXIT
    if ! python3 scripts/ci/fs_nofollow_shell_scan.py "$ROOT" > "$work/sh.tsv" 2> "$work/sh.err"; then
        echo "  [FAIL] shell engine could not run: $(tail -3 "$work/sh.err")"; exit 2
    fi
    if ! go run ./scripts/ci/gokernelwriter -fs -root "$ROOT" > "$work/go.tsv" 2> "$work/go.err"; then
        echo "  [FAIL] Go engine could not run: $(tail -3 "$work/go.err")"; exit 2
    fi
    python3 - "$ROOT" "$work/sh.tsv" "$work/go.tsv" "$mode" "$work/found.tsv" > "$work/out" <<'FSPY'
import re, sys, os
root, sh_tsv, go_tsv, mode, found = sys.argv[1:6]
spec = os.path.join(root, "build/fhs-spec.yaml")
KEYS = ("writers", "readers", "data_class", "write_mechanism", "trust_boundary", "exceptions")
HELPERS = ("nftban_atomic_write", "nftban_atomic_append")
findings = {"contract": [], "write": [], "unresolved": []}
rows, _src = [], {}
def source(path, line):
    if path not in _src:
        _src[path] = open(os.path.join(root, path), encoding="utf-8", errors="replace").read().split("\n")
    return _src[path][int(line) - 1]
def add(rule, path, line, what, shown):
    findings[rule].append(shown)
    text = what + (" | " + source(path, line) if line != "-" else "")
    rows.append("\t".join((line, rule, path, re.sub(r"\s+", " ", text).strip())))
def contract(text): add("contract", "build/fhs-spec.yaml", "-", text, text)

# ---- fs_contract per directory (narrow line parser, same as the class guard) ----
dirs, cur, insec, incon = {}, None, False, False
for ln in open(spec, encoding="utf-8"):
    if ln.startswith("directories:"): insec = True; continue
    if insec and re.match(r'^[a-z_]+:', ln): break
    if not insec: continue
    m = re.match(r'^    - path:\s*(\S+)', ln)
    if m: cur = dirs.setdefault(m.group(1), {"contract": {}}); incon = False; continue
    if cur is None: continue
    m = re.match(r'^      (owner|mode):\s*"?([^"\s]+)"?', ln)
    if m: cur[m.group(1)] = m.group(2); incon = False; continue
    if re.match(r'^      fs_contract:\s*$', ln): incon = True; continue
    if re.match(r'^      \S', ln) and not ln.strip().startswith("#"): incon = False; continue
    m = re.match(r'^        ([a-z_]+):\s*(.*?)\s*(?:#.*)?$', ln)
    if incon and m: cur["contract"][m.group(1)] = m.group(2)
def controlled(d):
    return d.get("owner", "root") != "root" or bool(int(d.get("mode", "0755"), 8) & 0o022)
ctl = {p: d for p, d in dirs.items() if controlled(d)}
if not ctl:
    print("  [FAIL] parsed ZERO controlled directories - extraction is degenerate"); sys.exit(2)
def listval(v):
    v = v.strip()
    return [x.strip() for x in v[1:-1].split(",") if x.strip()] if v.startswith("[") and v.endswith("]") else None
for p, d in sorted(ctl.items()):
    c = d["contract"]
    miss = [k for k in KEYS if k not in c]
    if miss: contract(f"{p}: fs_contract missing {', '.join(miss)}"); continue
    if listval(c["exceptions"]) != []:
        contract(f"{p}: fs_contract.exceptions must be [] (zero allowlist), found {c['exceptions']}")
    if "root" in (listval(c["writers"]) or []) and c["write_mechanism"] != "safe-helper":
        contract(f"{p}: root is a writer, write_mechanism must be safe-helper, found {c['write_mechanism']}")
def owning(path):
    best = None
    for p in ctl:
        dn = os.path.dirname(path.split("*")[0].rstrip("/"))
        if dn == p or dn.startswith(p + "/"):
            if best is None or len(p) > len(best): best = p
    return best
def needs_helper(p):
    return "root" in (listval(ctl[p]["contract"].get("writers", "[]")) or [])

# ---- shell rows ----
n_sh = 0
for ln in open(sh_tsv, encoding="utf-8"):
    f = ln.rstrip("\n").split("\t"); n_sh += 1
    if f[0] == "R":
        _, path, line, kind, target = f[:5]
        d = owning(target)
        if d and needs_helper(d) and kind not in HELPERS:
            add("write", path, line, f"{kind} -> {target}", f"{path}:{line} {kind} -> {target} (dir {d}, writers include root)")
    elif f[0] == "U" and len(f) > 6 and f[6].startswith("IN-SCOPE-PREFIX"):
        if f[3] not in HELPERS:
            add("unresolved", f[1], f[2], f"{f[3]} -> {f[4]}", f"{f[1]}:{f[2]} {f[3]} -> {f[4]} ({f[5]}; {f[6]})")
# ---- Go rows ----
n_go = 0
for ln in open(go_tsv, encoding="utf-8"):
    f = ln.rstrip("\n").split("\t"); n_go += 1
    _, path, line, call, target, res = f[:6]
    if res == "1":
        d = owning(target)
        if d and needs_helper(d):
            add("write", path, line, f"{call} -> {target}", f"{path}:{line} {call} -> {target} (dir {d}, writers include root)")
    else:
        add("unresolved", path, line, f"{call} -> {target}", f"{path}:{line} {call} -> {target} (Go path not a constant expression)")
if n_sh == 0 or n_go == 0:
    print(f"  [FAIL] an engine produced no rows (shell {n_sh}, Go {n_go}) - the scan is degenerate"); sys.exit(2)

print(f"=== FS-NOFOLLOW-001 ({mode}) - {len(ctl)} directories another account can change; scanned shell {n_sh} rows, Go {n_go} rows ===")
for k, title in (("contract", "fs_contract declarations"), ("write", "by-name writes into a root-written controlled directory, not via a safe helper"), ("unresolved", "write sites whose target cannot be proven outside such a directory")):
    print(f"--- {title}: {len(findings[k])}")
    if mode == "report":
        for x in findings[k]: print(f"  [REPORT] {x}")
open(found, "w", encoding="utf-8").write("\n".join(rows) + "\n")
FSPY
    rc=$?
    if [[ "${2:-}" == --emit-baseline && $rc -eq 0 ]]; then
        python3 scripts/ci/lib/counted_baseline.py "$baseline" --emit < "$work/found.tsv"
        exit $?
    fi
    cat "$work/out"
    [[ $rc -eq 0 ]] || exit 2
    n="$(wc -l < "$work/found.tsv")"
    [[ "$mode" == report ]] && { echo "=== RESULT: FS-NOFOLLOW-001 report: $n finding(s) ==="; exit 0; }
    python3 scripts/ci/lib/counted_baseline.py "$baseline" < "$work/found.tsv"; rc=$?
    if [[ $rc -eq 0 ]]; then echo "=== RESULT: FS-NOFOLLOW-001 PASS: $n known finding(s), no new one ==="
    else echo "=== RESULT: FS-NOFOLLOW-001 FAIL: write through nftban_atomic_write/append or internal/safety; after a repair remove the row from $baseline ==="; fi
    exit $rc
fi

exec python3 - "$ROOT" <<'PY'
import re, sys, os, posixpath

root = sys.argv[1]
spec = os.path.join(root, "build/fhs-spec.yaml")
gen  = os.path.join(root, "internal/logretention/inventory.go")
fail = 0

def ok(m):  print(f"  [PASS] {m}")
def no(m):
    global fail
    print(f"  [FAIL] {m}"); fail = 1

# ---------------------------------------------------------------------------
# Parse the canonical spec. Deliberately a narrow line parser rather than a YAML
# dependency: this guard must run in any CI image without extra packages, and the
# fields it needs are flat scalars under "- path:".
# ---------------------------------------------------------------------------
entries, cur = [], None
try:
    for ln in open(spec, encoding="utf-8"):
        m = re.match(r'\s*-\s+path:\s*(\S+)', ln)
        if m:
            if cur: entries.append(cur)
            cur = {"path": m.group(1)}
            continue
        if cur is not None:
            m = re.match(r'\s+(artifact_class|retention_owner|retention_mode|retention_evidence|owner|group|mode|pattern|recursive):\s*"?([A-Za-z0-9_:\-/. ()+,;*]+)"?\s*$', ln)
            if m: cur[m.group(1)] = m.group(2)
    if cur: entries.append(cur)
except OSError as e:
    print(f"  [FAIL] cannot read {spec}: {e}"); sys.exit(1)

if not entries:
    # Non-vacuity: an empty parse would make every rule below pass for free, which is
    # the exact failure mode this guard exists to prevent.
    print("  [FAIL] parsed ZERO entries from fhs-spec.yaml - extraction is degenerate, "
          "every rule would pass vacuously"); sys.exit(1)
print(f"  parsed {len(entries)} declared directories from build/fhs-spec.yaml")

# ---------------------------------------------------------------------------
CLASS_ROOT = {
    "log":     "/var/log/nftban",
    "state":   "/var/lib/nftban",
    "cache":   "/var/cache/nftban",
    "runtime": "/run/nftban",
    "config":  "/etc/nftban",
    "program": "/usr/",
}
VALID = set(CLASS_ROOT) | {"external"}   # external = written by another tier, class asserted not inferred

print("=== R-1: every declared directory carries an artifact_class ===")
missing = [e["path"] for e in entries if not e.get("artifact_class")]
if missing:
    no(f"{len(missing)} declared directories have NO artifact_class:")
    for p in missing[:25]: print(f"        {p}")
    if len(missing) > 25: print(f"        ... and {len(missing)-25} more")
    print("        -> classify each as log|state|cache|runtime|config|external.")
    print("           An unclassified directory is how the original defect survived:")
    print("           'persistent' was treated as 'state', so operational history landed")
    print("           in /var/lib and inherited a SELinux type logrotate cannot manage.")
else:
    ok(f"all {len(entries)} declared directories carry an artifact_class")

print("=== R-2: artifact_class matches the FHS root it lives under ===")
bad = []
for e in entries:
    c = e.get("artifact_class")
    if not c or c == "external": continue
    if c not in VALID:
        bad.append((e["path"], f"unknown class {c!r}")); continue
    want = CLASS_ROOT[c]
    if not e["path"].startswith(want):
        bad.append((e["path"], f"class={c} requires {want}/..."))
if bad:
    no(f"{len(bad)} directories whose class contradicts their location:")
    for p, why in bad[:20]: print(f"        {p}  <- {why}")
else:
    ok("every classified directory lives under the root its class requires")

# ---------------------------------------------------------------------------
# The GENERATOR is the rotation authority. /etc/logrotate.d/nftban is %ghost and is
# regenerated at postinstall from this file, so a fix applied only to the shipped
# template is silently reverted on the next install.
# ---------------------------------------------------------------------------
print("=== R-3: every logrotate target is class=log (and no state is rotated) ===")
try:
    src = open(gen, encoding="utf-8").read()
except OSError as e:
    no(f"cannot read rotation authority {gen}: {e}"); src = ""
src = re.sub(r'//.*', '', src)                      # comments may legitimately cite old paths
# v1.242: SelfBoundedForensicLogs lists records that logrotate does NOT get (TestSelfBoundedLogsNeverReachLogrotate).
# Exactly its body is left out; when it is renamed, missing or without an end, this is a FAIL.
own = re.findall(r'(?ms)^func SelfBoundedForensicLogs\(\) \[\]SelfBoundedLog \{\n(?:(?!^func ).)*?^\}$', src)
if len(own) == 1:
    src = src.replace(own[0], "")
    print(f"  left out: {own[0].count(chr(10)) + 1} lines of SelfBoundedForensicLogs (records that are not rotated)")
else:
    no(f"SelfBoundedForensicLogs is not found once with a clear end in {gen}: cannot tell rotation targets from other records")
targets = sorted(set(re.findall(r'"(/var/[^"]+)"', src)))
if not targets:
    no("parsed ZERO rotation targets from the generator - extraction degenerate")
else:
    # longest declared prefix wins, so /var/lib/nftban/reports/auditors beats /var/lib/nftban
    def klass(p):
        best, bc = "", None
        for e in entries:
            if p.startswith(e["path"]) and len(e["path"]) > len(best):
                best, bc = e["path"], e.get("artifact_class")
        return bc
    offenders = []
    for t in targets:
        c = klass(t)
        if c is None:
            offenders.append((t, "target is under NO declared directory"))
        elif c != "log":
            offenders.append((t, f"target resolves to class={c}, only class=log may be rotated"))
    if offenders:
        no(f"{len(offenders)} rotation targets are not class=log:")
        for t, why in offenders: print(f"        {t}  <- {why}")
        print("        -> logrotate_t has file access to nftban_log_t (via logging_log_file())")
        print("           and NONE to nftban_var_lib_t. Rotating a state path fails the WHOLE")
        print("           system-wide logrotate.service. Move the artifact; never grant")
        print("           logrotate_t access to NFTBan state.")
    else:
        ok(f"all {len(targets)} rotation targets resolve to class=log")

print("=== R-4: each artifact declares exactly one retention_owner ===")
ROWN = {"logrotate", "internal", "registry", "package", "none"}
badr = [(e["path"], e.get("retention_owner"))
        for e in entries
        if e.get("artifact_class") in ("log", "cache") and e.get("retention_owner") not in ROWN]
if badr:
    no(f"{len(badr)} log/cache directories lack a valid retention_owner:")
    for p, r in badr[:20]: print(f"        {p}  <- retention_owner={r!r}")
    print(f"        -> one of: {sorted(ROWN)}. Two mechanisms deleting the same file on")
    print("           different units (count vs age) silently truncates history.")
else:
    ok("every log/cache directory declares a single valid retention_owner")

print()
print("=== R-5: every state directory declares a lifecycle disposition (v1.229.3 INV-C0) ===")

# TRI-STATE. The decisive rule is that UNKNOWN must stay visibly UNKNOWN:
#     UNCLASSIFIED != NO_RETENTION_BY_DESIGN
# A state directory with no disposition is a silent gap; one labelled `none`
# without a reason is an escape hatch. Both fail.
RMODE = {"managed", "none", "unclassified"}
# Scope to DIRECTORY DECLARATIONS. Entries in file_permissions: carry a `pattern`
# (and recursive/exclude) — they are permission RULES over a class of files, not
# persistent-class declarations. A permission rule has no lifecycle of its own;
# the directory it applies to does, and that directory is declared separately.
state = [e for e in entries
         if e.get("artifact_class") == "state" and not e.get("pattern")]

# C0-6 PARSE VALIDITY, evaluated BEFORE any verdict.
# An empty or partial parse must never read as "nothing to check". The parser's
# result is cross-checked against an INDEPENDENT count of the raw declaration
# lines; if the two disagree the spec was not observed, and no PASS below would
# mean anything. EMPTY_PARSE != ZERO_FINDINGS.
raw_state = sum(1 for ln in open(spec, encoding="utf-8")
                if ln.strip() == "artifact_class: state")
perm_rules = [e for e in entries
              if e.get("artifact_class") == "state" and e.get("pattern")]
if raw_state != len(state) + len(perm_rules):
    no(f"PARSE_INCOMPLETE: {raw_state} raw 'artifact_class: state' lines but the "
       f"parser resolved {len(state)} declarations + {len(perm_rules)} permission rules")
    print("        -> the schema was NOT observed; every result below is invalid.")
elif not state:
    no("PARSE_INCOMPLETE: zero state declarations resolved — an empty parse is not a pass")
else:
    ok(f"parse validity: {len(state)} declarations + {len(perm_rules)} permission "
       f"rules == {raw_state} raw state lines")
bad_mode = [e["path"] for e in state if e.get("retention_mode") not in RMODE]
if bad_mode:
    no(f"{len(bad_mode)} state directories lack a valid retention_mode:")
    for pth in bad_mode[:20]:
        print(f"        {pth}")
    print(f"        -> one of: {sorted(RMODE)}")
else:
    ok(f"all {len(state)} state directories declare a retention_mode")

# managed REQUIRES an owner and the evidence that proves it
bad_managed = [e["path"] for e in state
               if e.get("retention_mode") == "managed"
               and (not e.get("retention_owner") or not e.get("retention_evidence"))]
if bad_managed:
    no(f"{len(bad_managed)} managed state directories lack retention_owner+retention_evidence:")
    for pth in bad_managed[:20]:
        print(f"        {pth}")
    print("        -> a managed class must name its authority AND the proof it is reachable.")
else:
    ok("every managed state directory names an owner and its evidence")

# none REQUIRES a stated reason; it must never be reachable by omission
bad_none = [e["path"] for e in state
            if e.get("retention_mode") == "none" and not e.get("retention_evidence")]
if bad_none:
    no(f"{len(bad_none)} state directories claim retention_mode=none with no justification:")
    for pth in bad_none[:20]:
        print(f"        {pth}")
    print("        -> 'no cleanup required' is a lifecycle DECISION and must state why.")
    print("           UNCLASSIFIED is the honest value when evidence is absent.")
else:
    ok("no unjustified retention_mode=none declarations")

# unclassified must not masquerade as a completed classification
bad_unc = [e["path"] for e in state
           if e.get("retention_mode") == "unclassified"
           and (e.get("retention_owner") or e.get("retention_evidence"))]
if bad_unc:
    no(f"{len(bad_unc)} unclassified entries carry owner/evidence implying they were classified:")
    for pth in bad_unc[:20]:
        print(f"        {pth}")
else:
    ok("unclassified entries carry no owner/evidence (no false completeness)")

# C0-8: classes with PROVEN accumulation + a wired authority cannot be quietly
# downgraded. Relabelling one of these `none` or `unclassified` would erase a
# closure that runtime evidence established, so the schema is pinned against the
# proof rather than against a hand-list of opinions.
PROVEN_MANAGED = {
    "/var/lib/nftban/snapshots":      "nftban_stats_cleanup_logs via maintenance 9d (hourly writer; 4,216 files measured on a fleet host)",
    "/var/lib/nftban/stats/history":  "internal/stats CleanupHistory via collector runCleanup",
    "/var/lib/nftban/stats/profiles": "internal/stats CleanupProfiles via collector runCleanup",
}
downgraded = [(e["path"], e.get("retention_mode"))
              for e in state
              if e["path"] in PROVEN_MANAGED and e.get("retention_mode") != "managed"]
if downgraded:
    no(f"{len(downgraded)} classes with PROVEN retention authority were downgraded:")
    for pth, md in downgraded:
        print(f"        {pth}  <- retention_mode={md!r}")
        print(f"           proof: {PROVEN_MANAGED[pth]}")
    print("        -> a proven authority cannot be relabelled none/unclassified.")
else:
    ok(f"all {len(PROVEN_MANAGED)} classes with proven authority remain managed")

unc = [e["path"] for e in state if e.get("retention_mode") == "unclassified"]
mgd = [e["path"] for e in state if e.get("retention_mode") == "managed"]
print(f"    STATE_LIFECYCLE: managed={len(mgd)} none={len([e for e in state if e.get('retention_mode')=='none'])} "
      f"unclassified={len(unc)} of {len(state)}")
print(f"    INV-C2 declaration completeness: {'COMPLETE' if not unc else f'OPEN — {len(unc)} UNCLASSIFIED state classes'}")

# ---------------------------------------------------------------------------
# R-7 NO_SOURCE_NONROOT_PATH (v1.241, rule in build/fhs-spec.yaml "directories:"
# header). Root never runs, as shell, a file that another account can change:
# `source X` / `. X` in shipped shell must resolve X under a root-owned path.
# A file in a directory the spec gives to another account (or a file a
# file_permissions rule gives to another account) is DATA: read it with
# nftban_config_kv_read (closed key allowlist), never source/eval it.
# Every target expression is resolved through its assignments (function scope,
# then file, then tree; `for` items; arrays; function parameters through their
# call sites). A target that cannot be resolved is a finding too. Zero allowlist.
# Execution forms covered (each has a negative fixture in
# check-artifact-class-authority-falsifiability.sh): source/. (also behind builtin/command
# and across line continuations), eval of a file's content, source of a process
# substitution, bash/sh <file>, relative paths. A literal path is trusted only under a
# root-owned prefix (/usr, /etc, /lib) after normalisation and only when the spec gives no
# other account control of it; a code-relative path must stay inside the code tree; a
# variable set by read/mapfile is input, never a trusted path. Scanned: shell files plus
# package scriptlets (*.spec, *.inc).
# ---------------------------------------------------------------------------
print()
NO_SOURCE_MODE = "blocking"   # v1.241: every in-class site is converted; zero allowlist
print(f"=== R-7: NO_SOURCE_NONROOT_PATH ({NO_SOURCE_MODE}) - no source/. of a path another account can change ===")

def _r6_controlled(path):
    """Return the spec entry that lets another account change `path` (a file), or None."""
    parent = path.rsplit("/", 1)[0] or "/"
    for e in entries:
        p = e["path"]
        if not (parent == p or parent.startswith(p + "/")):
            continue
        if e.get("pattern"):
            # file rule: applies to files directly in p, or below it when recursive
            if e.get("owner", "root") != "root" and (parent == p or e.get("recursive") == "true"):
                return f'{p} (file rule pattern={e["pattern"]} owner={e.get("owner")})'
            continue
        mode = e.get("mode", "0755")
        try: wbits = int(mode, 8) & 0o022
        except ValueError: wbits = 0
        if e.get("owner", "root") != "root" or wbits:
            return f'{p} (owner={e.get("owner")} mode={mode})'
    return None

R6_SCAN = ("cli", "install", "packaging", "build")
r6_files = []
for base in R6_SCAN:
    for dp, dn, fn in os.walk(os.path.join(root, base)):
        dn[:] = [d for d in dn if d not in ("tests", "testdata", ".git")]
        for f in fn:
            if f.endswith("_test.sh"): continue
            p = os.path.join(dp, f)
            try:
                with open(p, "rb") as fh: head = fh.read(256)
            except OSError: continue
            if f.endswith((".sh", ".spec", ".inc")) or re.match(rb"#!\s*/(usr/)?bin/(env\s+)?(ba)?sh\b", head):
                r6_files.append(p)
if not r6_files:
    no("R-7 scanned ZERO shell files - extraction is degenerate")

R6_SRC = re.compile(r'(?:^\s*|(?:&&|\|\||;|\(|!|`|\{)\s*|\b(?:then|do|else|if|elif|while|until)\s+|\$\(\s*)(?:(?:builtin|command)\s+)?(source|\.)\s+("[^"]*"|\'[^\']*\'|<\([^)]*\)|[^\s;&|)]+)')
# eval of a file's content: eval "$(cat X)" / eval "$(< X)" / eval `cat X`
R7_EVAL = re.compile(r'\beval\s+["\']?(?:\$\(\s*(?:cat\s+(?:--\s+)?|<\s*)|`\s*cat\s+(?:--\s+)?)("[^"]*"|\'[^\']*\'|[^\s;&|)`"\']+)')
# a shell running a file: bash X / sh X / /bin/bash X (not -c, not -n)
R7_RUN = re.compile(r'(?:^\s*|(?:&&|\|\||;|\(|!|`|\{|\bthen|\bdo|\belse|\bexec)\s+)(?:/usr)?(?:/bin/)?(?:ba)?sh((?:\s+-[A-Za-z]+)*)\s+("[^"]*"|\'[^\']*\'|[^\s;&|)<>-][^\s;&|)<>]*)')
R6_WORD = r'(?:"[^"]*"|\'[^\']*\'|[^\s"\'\\])+'
R6_FUNC = re.compile(r'^\s*(?:function\s+)?([A-Za-z_][A-Za-z0-9_:.-]*)\s*\(\)\s*\{?\s*$')
r6_text = {}
def _r7_word(ln, i):
    """The shell word starting at ln[i]: quotes, $(...) and ${...} nest; ends at blank/;&|) outside them."""
    out, q, d = [], None, 0
    while i < len(ln):
        c = ln[i]
        if q:
            if c == q and d == 0: q = None
            elif c == "$" and ln[i + 1:i + 2] in "({" and q == '"': d += 1; out.append(c); out.append(ln[i + 1]); i += 2; continue
            elif c in ")}" and d: d -= 1
            elif c == '"' and d: pass
            out.append(c); i += 1; continue
        if c in "\"'": q = c
        elif c == "$" and ln[i + 1:i + 2] in "({": d += 1; out.append(c); out.append(ln[i + 1]); i += 2; continue
        elif c in ")}" and d: d -= 1
        elif d == 0 and (c.isspace() or c in ";&|)"): break
        out.append(c); i += 1
    return "".join(out)

def _r7_join(lines):
    """Join backslash-continued lines onto their first line; keep indices (later parts become '')."""
    out = list(lines); i = 0
    while i < len(out):
        j = i
        while out[i].endswith("\\") and j + 1 < len(out):
            j += 1
            out[i] = out[i][:-1] + " " + out[j].lstrip(); out[j] = ""
        i = j + 1
    return out
for p in r6_files:
    try: r6_text[p] = _r7_join(open(p, encoding="utf-8", errors="replace").read().split("\n"))
    except OSError: r6_text[p] = []

def _r6_func_of(lines, idx):
    for j in range(idx, -1, -1):
        m = R6_FUNC.match(lines[j])
        if m: return m.group(1), j
        if re.match(r'^\}', lines[j]) and j != idx: return None, None
    return None, None

def _r6_assigns(var, lines, lo, hi):
    """Right-hand sides assigned to var in lines[lo:hi] (scalar, for-items, arrays)."""
    out = []
    rv = re.escape(var)
    i = lo
    while i < hi:
        ln = lines[i]
        if ln.lstrip().startswith("#"): i += 1; continue
        m = re.search(r'(?:^|[\s;(&|])(?:local\s+|readonly\s+|export\s+|declare\s+(?:-[A-Za-z]+\s+)*)?' + rv + r'\+?=(\((?!\()|(?:"[^"]*"|\'[^\']*\'|\$\([^)]*\)|[^\s;)"\'])*)', ln)
        if m:
            v = m.group(1)
            if v == "(":
                body = ln[m.end():]
                j = i
                while ")" not in body and j + 1 < hi:
                    j += 1; body += " " + lines[j]
                body = body.split(")")[0]
                out += [t for t in re.findall(R6_WORD, body)]
            else:
                out.append(v)
        m = re.search(r'\bfor\s+' + rv + r'\s+in\s+(.*?)(?:;\s*do\b|$)', ln)
        if m:
            body = m.group(1); j = i
            while body.rstrip().endswith("\\") and j + 1 < hi:
                j += 1; body = body.rstrip()[:-1] + " " + lines[j].split(";")[0]
            out += [t for t in re.findall(R6_WORD, body)]
        for mm in re.finditer(r'(?:^|[\s;&|({])(?:read|mapfile|readarray)((?:\s+[^;&|<>\s]+)+)', ln):
            if var in mm.group(1).split():
                out.append("\x00READ")
        k = ln.find("${" + var + ":=")
        if k >= 0:
            sp = _r6_brace(ln[k:])
            if sp: out.append(sp[0][len(var) + 2:])
        i += 1
    return out

_r6_ccache, _r6_gcache = {}, {}
def _r6_callers(fname):
    if fname in _r6_ccache: return _r6_ccache[fname]
    out = _r6_ccache[fname] = []
    pat = re.compile(r'(?:^|[\s;&|({`]|\$\()' + re.escape(fname) + r'\s+("[^"]*"|\'[^\']*\'|[^\s;&|)]+)')
    for p, lines in r6_text.items():
        for li, ln in enumerate(lines):
            if ln.lstrip().startswith("#") or R6_FUNC.match(ln): continue
            for m in pat.finditer(ln):
                pre = ln[:m.start()]
                if re.search(r'\b(?:declare\s+-[fF]|type|command\s+-v|unset\s+-f|export\s+-f)\s*$', pre): continue
                a = m.group(1)
                if re.match(r'^(?:[0-9]?[<>]|-)', a): continue
                out.append((p, li, a))
    return out

def _r6_func_outputs(fname, p):
    """Words a function prints with echo / printf '%s\\n' (for $(fname ...) targets)."""
    order = [p] + [q for q in r6_text if q != p]
    for q in order:
        lines = r6_text[q]
        for i, ln in enumerate(lines):
            m = R6_FUNC.match(ln)
            if not m or m.group(1) != fname: continue
            outs = []
            for k, b in enumerate(lines[i + 1:], i + 1):
                if re.match(r'^\}', b): break
                if re.search(r'>&2|2>&1\s*>\s*/dev/null', b): continue   # diagnostics, not the output
                for mm in re.finditer(r'\becho\s+("[^"]*"|[^\s;|&]+)|\bprintf\s+\'%s\\n\'\s+("[^"]*"|[^\s;|&]+)', b):
                    outs.append((mm.group(1) or mm.group(2), k))
            return q, outs
    return None, []

R7_ROOT_PREFIXES = ("/usr/", "/etc/", "/lib/", "/lib64/", "/opt/")   # FHS: package-installed, root-owned

def _r7_head_end(e):
    """Index after the code-relative head ($(...), ${...} or $0)."""
    if e.startswith("$("):
        d = 0
        for i, c in enumerate(e):
            if c == "(" and i and e[i - 1] == "$": d += 1
            elif c == ")":
                d -= 1
                if d == 0: return i + 1
        return None
    if e.startswith("${"):
        sp = _r6_brace(e)
        return None if sp is None else len(e) - len(sp[1])
    return 2   # $0

def _r7_code_rel_escape(e, p):
    """None when a code-relative target stays inside the code tree, else the reason.
    The file's own directory is the base (installed layout mirrors the tree); `..` in the
    head (`$(cd X/.. && pwd)`) and in the tail are applied; the result must not leave the
    tree and must start in one of its top-level directories."""
    end = _r7_head_end(e)
    if end is None:
        # value truncated by the assignment parser: only a visible climb is decidable
        return "code-relative expression climbs with .. (unparsed)" if ".." in e else None
    head, tail = e[:end], e[end:]
    extra = ""
    m = re.match(r'^\$\(\s*cd\s+(.*?)\s*&&', head)
    if m:
        arg = m.group(1)
        k = _r7_head_end(arg) if arg.startswith("$") else 0
        extra = arg[k or 0:]
    lit = re.split(r'[$`*?\[]', extra + tail, 1)[0]
    base = os.path.dirname(os.path.relpath(p, root))
    rel = posixpath.normpath(posixpath.join(base, "./" + lit.lstrip("/")))
    if rel == ".." or rel.startswith("../"): return f"climbs out of the code tree ({rel})"
    top = rel.split("/", 1)[0]
    if not os.path.isdir(os.path.join(root, top)):
        return f"resolves to {rel}, outside the code tree's directories"
    return None

CODE_REL = re.compile(r'^\$\((?:cd\s+"?\$\(\s*)?(?:dirname|realpath|readlink)\b|^\$\{BASH_SOURCE|^\$\{0[%#]|^\$0\b|^\$\(\s*cd\s')

def _r6_brace(e):
    """Split '${inner}rest' honouring nested ${...}; None when unbalanced."""
    depth = 0
    for i, c in enumerate(e):
        if c == "{" and i and e[i - 1] == "$": depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0: return e[2:i], e[i + 1:]
    return None

def _r6_resolve(expr, p, idx, depth, seen):
    """Yield ('ok'|'bad'|'unres', detail) for every value expr can take."""
    e = expr.replace('"', "").replace("'", "").strip()
    if depth > 10: yield ("unres", f"{expr}: resolution too deep"); return
    if not e: return   # an empty value: `source ""` fails, it runs nothing
    if e == "\x00READ": yield ("unres", "value read from input (read/mapfile), never a trusted path"); return
    if e.startswith("<("): yield ("unres", f"{expr}: source of a process substitution"); return
    if e.startswith("/"):
        lit = re.split(r'[$`*?\[]', e, 1)[0]
        norm = posixpath.normpath(lit) + ("/x" if lit.endswith("/") else "")
        hit = _r6_controlled(norm)
        if hit: yield ("bad", f"{e} -> {hit}"); return
        if not norm.startswith(R7_ROOT_PREFIXES) and norm.count("/") != 1:   # "/" itself is root's
            yield ("bad", f"{e} -> {norm} is not under a root-owned prefix ({', '.join(R7_ROOT_PREFIXES)})"); return
        yield ("ok", e); return
    if e.startswith(("./", "../")): yield ("unres", f"{expr}: relative path (depends on the working directory)"); return
    if CODE_REL.match(e):
        why = _r7_code_rel_escape(e, p)
        yield (("bad", f"{e} -> {why}") if why else ("ok", e)); return
    m = re.match(r'^\$\(\s*([A-Za-z_][A-Za-z0-9_]*)\b[^)]*\)(.*)$', e)
    if m:
        q, outs = _r6_func_outputs(m.group(1), p)
        if not outs: yield ("unres", f"{expr}: command substitution of {m.group(1)} (no printed path found)"); return
        for o, oi in outs:
            yield from _r6_resolve(o + m.group(2), q, oi, depth + 1, seen)
        return
    var, dflt, rest, alt = None, None, "", False
    if e.startswith("${"):
        sp = _r6_brace(e)
        if not sp: yield ("unres", f"{expr}: unbalanced ${{...}}"); return
        inner, rest = sp
        m = re.match(r'^([A-Za-z_][A-Za-z0-9_]*|[0-9])(?:(:?[-=+])(.*)|[%#/^,].*|\[[@*]\])?$', inner, re.S)
        if not m: yield ("unres", f"{expr}: unsupported expansion ${{{inner}}}"); return
        var, dflt = m.group(1), m.group(3)
        if m.group(2) and m.group(2).endswith("+"):
            # ${v:+word}: the value is word (or empty)
            if dflt: yield from _r6_resolve(dflt + rest, p, idx, depth + 1, seen)
            return
    else:
        m = re.match(r'^\$([A-Za-z_][A-Za-z0-9_]*|[0-9])(.*)$', e, re.S)
        if not m: yield ("unres", f"{expr}: not a path, variable or code-relative expression"); return
        var, rest = m.group(1), m.group(2)
    if var.isdigit():
        fname, _ = _r6_func_of(r6_text[p], idx)
        if not fname: yield ("unres", f"{expr}: positional parameter outside a function"); return
        calls = _r6_callers(fname)
        if not calls: yield ("unres", f"{expr}: no caller of {fname}()"); return
        if var != "1": yield ("unres", f"{expr}: parameter {var} of {fname}()"); return
        for cp, cli, arg in calls:
            key = (fname, arg)
            if key in seen: continue
            yield from _r6_resolve(arg + rest, cp, cli, depth + 1, seen | {key})
        return
    if dflt:
        yield from _r6_resolve(dflt + rest, p, idx, depth + 1, seen)
    lines = r6_text[p]
    fname, fstart = _r6_func_of(lines, idx)
    if (var, p, fname) in seen: return
    seen = seen | {(var, p, fname)}
    rhs = _r6_assigns(var, lines, fstart, idx + 1) if fname else []
    if not rhs: rhs = _r6_assigns(var, lines, 0, len(lines))
    if rhs:
        for r in rhs:
            yield from _r6_resolve(r.strip() + rest, p, idx, depth + 1, seen)
        return
    if var not in _r6_gcache:
        hits = []
        for q, ql in r6_text.items():
            if not any(var in x for x in ql): continue
            got = _r6_assigns(var, ql, 0, len(ql))
            if got: hits.append((q, got))
        _r6_gcache[var] = hits
    for q, got in _r6_gcache[var]:
        for r in got:
            yield from _r6_resolve(r.strip() + rest, q, len(r6_text[q]) - 1, depth + 1, seen | {(var, q, None)})
    if not _r6_gcache[var] and not dflt:
        yield ("unres", f"${{{var}}}: no assignment found")

r6_bad, r6_unres, r6_n = [], [], 0
for p in r6_files:
    lines = r6_text[p]
    for i, ln in enumerate(lines):
        s = ln.lstrip()
        if s.startswith("#"): continue
        sites = []
        for m in R6_SRC.finditer(ln):
            tgt = m.group(2) if m.group(2).startswith("<(") else _r7_word(ln, m.start(2))
            if not re.match(r'["\'/$~<]|\.\.?/', tgt): continue   # a bare word: prose, not a path
            sites.append((m.group(1), tgt, m.start(1)))
        for m in R7_EVAL.finditer(ln):
            sites.append(("eval", m.group(1), m.start()))
        for m in R7_RUN.finditer(ln):
            if re.search(r'[cns]', m.group(1) or ""): continue      # -c string / -n check / -s stdin
            if not re.match(r'["\'/$~]|\.\.?/', m.group(2)): continue
            sites.append(("sh", m.group(2), m.start()))
        for kind, tgt, at in sites:
            pre = ln[:at]
            if pre.count('"') % 2 == 1 and "$(" not in pre[pre.rfind('"'):]:
                continue   # inside a quoted string (prose), not a command
            r6_n += 1
            rel = os.path.relpath(p, root)
            res = list(_r6_resolve(tgt, p, i, 0, frozenset()))
            bad = [d for k, d in res if k == "bad"]
            unr = [d for k, d in res if k == "unres"]
            if bad: r6_bad.append(f"{rel}:{i+1} {kind} {tgt}: {bad[0]}")
            elif unr or not res: r6_unres.append(f"{rel}:{i+1} {kind} {tgt}: {unr[0] if unr else 'no value'}")
if r6_n == 0:
    no("R-7 found ZERO source statements - extraction is degenerate")
tag = "[FAIL]" if NO_SOURCE_MODE == "blocking" else "[REPORT]"
print(f"    scanned {len(r6_files)} shell files, {r6_n} source statements")
print(f"--- source of a path another account can change: {len(r6_bad)}")
for x in r6_bad: print(f"  {tag} {x}")
print(f"--- source target not provably root-owned (unresolved): {len(r6_unres)}")
for x in r6_unres: print(f"  {tag} {x}")
if r6_bad or r6_unres:
    print("        -> parse the file as data (nftban_config_kv_read <file> KEY...), never source it;")
    print("           or make the target provably root-owned (/usr/lib/nftban, /etc/nftban).")
    if NO_SOURCE_MODE == "blocking": fail = 1
else:
    ok("every source/. target resolves under a root-owned path")

print()
print("=== R-6: no root-owned directory under a recursive service-account file rule (v1.241 D22) ===")
# A recursive file rule owned by another account than root (file_permissions, recursive: true)
# re-owns every file below its path on install, upgrade and `permissions enforce`. A declared
# directory owned by root holds files root writes or consumes, so it must be excluded from such
# a rule (exclude: the path or an ancestor below the rule). Zero allowlist.
# Scope on purpose: directories OWNED by the service account where root is a co-writer are the D13
# class (root writes into nftban-owned dirs) and are not judged here.
sec, rules, rcur, inex, dirs6, dcur = None, [], None, False, {}, None
for ln in open(spec, encoding="utf-8"):
    ln = ln.rstrip("\n")
    m = re.match(r'^([a-z_]+):', ln)
    if m: sec = m.group(1); rcur = dcur = None; inex = False; continue
    if sec == "file_permissions":
        m = re.match(r'^  - path:\s*(\S+)', ln)
        if m: rcur = {"path": m.group(1), "ex": []}; rules.append(rcur); inex = False; continue
        if rcur is None: continue
        m = re.match(r'^    (owner|recursive):\s*"?([^"\s]+)"?', ln)
        if m: rcur[m.group(1)] = m.group(2); inex = False; continue
        m = re.match(r'^    exclude:\s*"?([^"\s]*)"?\s*$', ln)
        if m:
            inex = not m.group(1)
            if m.group(1): rcur["ex"].append(m.group(1))
            continue
        m = re.match(r'^      - "?([^"\s]+)"?', ln)
        if inex and m: rcur["ex"].append(m.group(1)); continue
        if re.match(r'^    \S', ln) and not ln.strip().startswith("#"): inex = False
    elif sec == "directories":
        m = re.match(r'^    - path:\s*(\S+)', ln)
        if m: dcur = dirs6.setdefault(m.group(1), {}); continue
        m = re.match(r'^      owner:\s*"?([^"\s]+)"?', ln)
        if dcur is not None and m: dcur["owner"] = m.group(1)
rec6 = [r for r in rules if r.get("recursive") == "true" and r.get("owner", "root") != "root"]
if not rec6 or not dirs6:
    no(f"PARSE_INCOMPLETE: {len(rec6)} recursive service-account rules, {len(dirs6)} directories parsed")
else:
    bad6 = []
    for r in rec6:
        for d, a in sorted(dirs6.items()):
            if a.get("owner") != "root" or not d.startswith(r["path"] + "/"): continue
            if any(d == e or d.startswith(e.rstrip("/") + "/") for e in r["ex"]): continue
            bad6.append((d, r["path"], r["owner"]))
    if bad6:
        no(f"{len(bad6)} root-owned directories sit under a recursive service-account file rule without an exclusion:")
        for d, rp, ow in bad6:
            print(f"        {d}  <- swept by file_permissions {rp} (owner {ow}, recursive)")
        print("        -> add the directory to that rule's exclude: list (and declare its files),")
        print("           or the service account owns what root writes there.")
    else:
        ok(f"no root-owned directory under the {len(rec6)} recursive service-account file rule(s) "
           f"without an exclusion ({len(dirs6)} directories checked)")

print()
print("=== RESULT: artifact class authority " + ("PASS" if not fail else "FAIL") + " ===")
sys.exit(fail)
PY
