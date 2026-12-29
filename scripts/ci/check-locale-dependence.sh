#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - static check for logic that depends on language, locale or timezone
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="check-locale-dependence"
# meta:type="ci-guard"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="LOCALE-STATIC-CHECK. lib/env.sh sets LC_ALL=C.UTF-8 for everything that nftban starts, so a library is safe as long as every program that is STARTED BY SOMEBODY ELSE sets the locale too. The check therefore looks at the starting points and not at every grep in the libraries: ENTRY_NO_LOCALE a script that systemd, the package manager or an administrator starts and that sets no fixed locale; TRANSLATED_TEXT, LOCALE_RANGE a line in such a script that reads translated output or uses a letter range or case change; LOCAL_TIME_AS_UTC a time stamp that ends in Z but is local time (every shipped script); LOCALE_CHANGED a shipped script that selects a language; GO_NO_LOCALE a Go program that starts other programs without the locale; TEST_LOCALE_NOT_PROVEN a test that runs in another language and never checks that this language exists on the host. Counted baseline: data/locale-dependence-baseline.tsv, key = rule + file + line text. A new finding and a stale row fail. Static: reads files, runs nothing of them."
# meta:inventory.files="scripts/ci/data/locale-dependence-baseline.tsv,scripts/ci/lib/counted_baseline.py"
# meta:inventory.binaries="bash,python3"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
# Usage: check-locale-dependence.sh                   compare with the baseline (CI)
#        check-locale-dependence.sh --list            print the findings, exit 0
#        check-locale-dependence.sh --emit-baseline   print the baseline of the current tree
# Repair: source lib/env.sh or 'export LC_ALL=C.UTF-8' at the top of the script, or LC_ALL=C in
# front of the one command; date -u for a time stamp with Z.
# Not covered: a program started with a cleared environment (env -i, su -l) by a safe script.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
BASELINE="scripts/ci/data/locale-dependence-baseline.tsv"
work="$(mktemp -d)"; trap 'rm -rf -- "$work"' EXIT

python3 - > "$work/found" <<'PY' || { echo "FAIL: the scan could not run"; exit 2; }
import glob, os, re, sys
out = []
def add(line, rule, path, text): out.append("%s\t%s\t%s\t%s" % (line, rule, path, re.sub(r"\s+", " ", text).strip()))
def read(p): return open(p, encoding="utf-8", errors="replace").read().split("\n")
def is_shell(p):
    if not os.path.isfile(p): return False
    if p.endswith(".sh"): return True
    with open(p, "rb") as f: first = f.readline(120)
    return first.startswith(b"#!") and b"sh" in first

# --- what somebody else starts -------------------------------------------------
entries = set(p for p in glob.glob("cli/sbin/*") if is_shell(p))
entries |= {p for p in ["packaging/deb/" + s for s in ("preinst", "postinst", "prerm", "postrm")]
            + ["install.sh", "uninstall.sh", "install_prerequisites.sh"] if os.path.isfile(p)}
for unit in glob.glob("install/systemd/*.service"):
    for l in read(unit):
        if not re.match(r"^Exec\w+=", l): continue
        # a unit line that fixes the locale first fixes it for every file behind it
        l = re.split(r"\bexport LC_ALL=C(?:\.UTF-8)?\s*;", l)[0]
        for rest in re.findall(r"/usr/lib/nftban/([\w./-]+)", l):
            for cand in ("cli/lib/nftban/" + rest, "install/" + rest, "cli/" + rest, rest):
                if is_shell(cand): entries.add(cand); break
if len(entries) < 15: sys.exit("only %d starting points found: the scan is broken" % len(entries))

PIN = re.compile(r"^\s*(?:source|\.)\s+\S*lib/env\.sh|^\s*export\s+(?:\w+=\S*\s+)*LC_ALL=[\"']?C\b|^\s*LC_ALL=[\"']?C[\w.-]*[\"']?\s*;\s*export\s+LC_ALL")
FIXED = re.compile(r"\bLC_ALL=[\"']?C\b")
ERRTEXT = r"(?:No such file or directory|Permission denied|Operation not permitted|Device or resource busy|File exists|Connection refused|command not found)"
TOOLS = r"(?:ufw\s+status|free\b|lscpu|timedatectl|localectl|systemctl\s+status|apt(?:-get|-cache)?\s|dnf\s|yum\s|dpkg\s+-[sl]|rpm\s+-qi|df\s|last\b|who\b)"
TRANSLATED = [
    re.compile(r"(?:==|=~|\bgrep\b|\bcase\b|^\s*\*)[^#]*" + ERRTEXT),
    re.compile(r"(?:^|[\s;&|(!])" + TOOLS + r"[^|]*\|\s*(?:grep|awk|sed)\b[^|]*(?:[A-Z][a-z]{2,}|\b(?:in)?active\b|\binstalled\b)"),
    re.compile(r"\bdate\b[^|;)]*\+[^|;)]*%[aAbBhcxXpPr]"),
    re.compile(r"\bstat\b[^|;)]*%F"),
    re.compile(r"\bjournalctl\b(?!.*(?:-o\s*\w|--output))[^|]*\|\s*(?:awk|while|cut)\b"),
    re.compile(r"\bsort\b.*\b(?:comm|join|diff|cmp|sha\w*sum)\b|\b(?:comm|join|diff|cmp)\b.*\bsort\b"),
]
RANGES = [   # not tr: GNU tr works on bytes, its ranges do not depend on the locale
    re.compile(r"\$\{\w+(?:\[[^\]]*\])?(?:,,|\^\^)"),
    re.compile(r"(?:=~|\bgrep\b|\bsed\b).*\[[^\]]*(?:a-z|A-Z)"),
]
SAYS = re.compile(r"^\s*(?:echo|printf|log\w*|_log\w*|warn|error|info)\b[^|]*$")
SPEC = "packaging/build_nftban.sh"         # the RPM scriptlets are text inside this script
for p in sorted(entries | ({SPEC} if os.path.isfile(SPEC) else set())):
    L = read(p)
    if p == SPEC:
        a = next((i for i, l in enumerate(L) if l.startswith("%pretrans")), None)
        b = next((i for i, l in enumerate(L) if l.startswith("%files")), None)
        if a is None or b is None or b < a: sys.exit("RPM scriptlets not found in %s: the scan is broken" % SPEC)
        L = [l if a < i < b else "" for i, l in enumerate(L)]
    if any(PIN.search(l) for l in L): continue
    add("-", "ENTRY_NO_LOCALE", p, "started by systemd, a package manager or an administrator, sets no fixed locale")
    for i, l in enumerate(L, 1):
        if l.lstrip().startswith("#") or FIXED.search(l) or SAYS.match(l): continue
        if any(r.search(l) for r in TRANSLATED): add(i, "TRANSLATED_TEXT", p, l)
        elif any(r.search(l) for r in RANGES): add(i, "LOCALE_RANGE", p, l)

# --- every shipped script ------------------------------------------------------
shipped = set(entries)
for top in ("cli/lib/nftban", "install", "packaging"):
    for dp, dn, fn in os.walk(top):
        dn[:] = sorted(d for d in dn if d != "tests")
        shipped |= {os.path.join(dp, f) for f in fn if is_shell(os.path.join(dp, f))}
ZLOCAL = re.compile(r"\bdate\b(?!.*(?:\s-u\b|--utc\b|\bTZ=)).*\+[^|;)]*%[ST]Z")
CHANGE = re.compile(r"(?:^|[\s;(])(?:export\s+)?(?:LC_\w+|LANG|LANGUAGE)=[\"']?(?!C\b|POSIX\b)[a-z]{2}_[A-Z]{2}|\bunset\s[^;#]*\bLC_ALL\b")
for p in sorted(shipped):
    for i, l in enumerate(read(p), 1):
        if l.lstrip().startswith("#"): continue
        if ZLOCAL.search(l) and not re.search(r"\bTZ=UTC", l): add(i, "LOCAL_TIME_AS_UTC", p, l)
        if CHANGE.search(l): add(i, "LOCALE_CHANGED", p, l)

# --- Go programs that start other programs ------------------------------------
mod = next((l.split()[1] for l in read("go.mod") if l.startswith("module ")), "")
def runs_programs(d, seen):
    if d in seen: return False
    seen.add(d)
    for f in glob.glob(d + "/*.go"):
        if f.endswith("_test.go"): continue
        t = "\n".join(read(f))
        if '"os/exec"' in t: return True
        if any(runs_programs(x, seen) for x in re.findall(r'"' + re.escape(mod) + r'/([\w./-]+)"', t)): return True
    return False
for main in sorted(glob.glob("cmd/*/main.go")):
    if not re.search(r'os\.Setenv\("LC_ALL", "C', "\n".join(read(main))) and runs_programs(os.path.dirname(main), set()):
        add("-", "GO_NO_LOCALE", main, "starts other programs, main() does not set LC_ALL")

# --- tests in another language (register finding QA3-004) ----------------------
OTHER = re.compile(r"\b(?:el_GR|de_DE|zh_CN|tr_TR|fr_FR|ja_JP|ru_RU)\b")
PROOF = re.compile(r"\blocale\s+(?:-a|charmap)|\blocaledef\b")
for p in sorted(glob.glob("cli/lib/nftban/tests/*.sh")):
    L = [l for l in read(p) if not l.lstrip().startswith("#")]
    if any(re.search(r"\b(?:LC_ALL|LANG)=", l) for l in L) and any(OTHER.search(l) for l in L) and not any(PROOF.search(l) for l in L):
        add("-", "TEST_LOCALE_NOT_PROVEN", p, "runs in another language without checking that the host has it")
print("\n".join(out))
PY

case "${1:-}" in
    --list) awk -F'\t' 'NF {printf "%s %s:%s %s\n", $2, $3, $1, $4}' "$work/found"; exit 0 ;;
    --emit-baseline) python3 scripts/ci/lib/counted_baseline.py "$BASELINE" --emit < "$work/found"; exit 0 ;;
    "") ;;
    *) echo "usage: $0 [--list|--emit-baseline]" >&2; exit 2 ;;
esac
echo "=== locale dependence: findings per rule ==="
awk -F'\t' 'NF {n[$2]++} END {for (r in n) print "  " r ": " n[r]}' "$work/found" | LC_ALL=C sort
rc=0; python3 scripts/ci/lib/counted_baseline.py "$BASELINE" < "$work/found" || rc=$?
if [[ $rc -eq 0 ]]; then echo "RESULT: PASS - no new dependence on language, locale or timezone"
else echo "RESULT: FAIL - set LC_ALL=C (or source lib/env.sh), use date -u for Z; after a repair remove the row from $BASELINE"; fi
exit "$rc"
