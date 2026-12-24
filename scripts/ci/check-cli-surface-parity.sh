#!/usr/bin/env bash
# =============================================================================
# NFTBan CI guard — CLI surface parity (registry ↔ bash-completion ↔ dispatch)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="check-cli-surface-parity"
# meta:type="ci-guard"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="v1.205 CLI SURFACE PARITY guard. Authority rule: runtime shell dispatch (sbin/nftban + cmd_*.sh) is the source of truth; commands.registry.yml and bash-completion are validated against it. Classifies drift: MISSING_FROM_REGISTRY / STALE_IN_REGISTRY / MISSING_FROM_COMPLETION / RETIRED_IN_COMPLETION / ALIAS_NOT_MARKED / DEPRECATED_NOT_MARKED / INTERNAL_OR_TARGET_ONLY_ALLOWLISTED / PASS. Also: retired-gui completion check + duplicate-handler (grouped case-arm) scan. Fails CI on real drift."
# meta:inventory.files="commands.registry.yml, install/bash-completion/nftban, cli/sbin/nftban, cli/lib/nftban/cli/cmd_*.sh"
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

REGISTRY="commands.registry.yml"
COMPLETION="install/bash-completion/nftban"
SBIN="cli/sbin/nftban"

[ -f "$REGISTRY" ] || { echo "FAIL: $REGISTRY not found"; exit 2; }
[ -f "$COMPLETION" ] || { echo "FAIL: $COMPLETION not found"; exit 2; }

python3 - "$REGISTRY" "$COMPLETION" "$SBIN" <<'PY'
import sys, re, glob, os, subprocess
reg_path, comp_path, sbin_path = sys.argv[1], sys.argv[2], sys.argv[3]

# --- registry: top-level commands + aliases + deprecated (lightweight YAML scan; no pyyaml dep) ---
reg_cmds, reg_alias, reg_deprecated = set(), {}, set()
cur = None
with open(reg_path) as f:
    for line in f:
        m = re.match(r'^([a-z][a-z0-9_-]*):\s*$', line)
        if m:
            cur = m.group(1)
            if cur not in ("subcommands","options","arguments","examples","notes","values","global_options"):
                reg_cmds.add(cur)
            continue
        # top-level command alias line:  "  aliases: [\"cloudflare\"]" (2-space indent = command-level)
        a = re.match(r'^  aliases:\s*\[([^\]]*)\]', line)
        if a and cur:
            for tok in re.findall(r'[A-Za-z0-9_-]+', a.group(1)):
                reg_alias.setdefault(cur, set()).add(tok)
KNOWN_NONCMD = {"global","setup_discovery","global_options","standard_params"}
reg_cmds -= KNOWN_NONCMD

# --- completion: the top-level $commands="..." list ---
comp_cmds = set()
txt = open(comp_path).read()
m = re.search(r'local commands="([^"]*)"', txt)
if m:
    comp_cmds = set(m.group(1).split())
gui_in_completion = bool(re.search(r'\bgui\b', txt))

# --- intentional aliases (marked in registry) + internal/target-only allowlist ---
alias_flat = {al for s in reg_alias.values() for al in s}
ALLOW_INTERNAL = {"firewall-logs","menu","wizard","test","selftest","preflight","benchmark","rollback","scale","modes"}
# universal meta-verbs handled outside the per-command registry (global dispatch)
ALLOW_META = {"help"}
ALLOW_INTERNAL |= ALLOW_META

fails = []
def emit(cat, item, detail=""):
    print(f"  {cat}: {item}{(' — '+detail) if detail else ''}")
    if cat not in ("INTERNAL_OR_TARGET_ONLY_ALLOWLISTED","PASS"):
        fails.append((cat,item))

print("== top-level: completion vs registry ==")
# RETIRED_IN_COMPLETION: gui (retired v1.100.1b) must not appear
if gui_in_completion:
    emit("RETIRED_IN_COMPLETION", "gui", "retired v1.100.1b/#502 — remove from bash-completion")
else:
    print("  PASS: retired 'gui' absent from completion")

for c in sorted(comp_cmds):
    if c in reg_cmds: continue
    if c in alias_flat:
        print(f"  ALIAS_OK: {c} (marked alias in registry)"); continue
    if c in ALLOW_INTERNAL:
        emit("INTERNAL_OR_TARGET_ONLY_ALLOWLISTED", c); continue
    emit("MISSING_FROM_REGISTRY" if c!="gui" else "RETIRED_IN_COMPLETION", c, "in completion, not a registry command/alias")

for c in sorted(reg_cmds):
    if c in comp_cmds or c in alias_flat: continue
    if c in ALLOW_INTERNAL: continue
    emit("MISSING_FROM_COMPLETION", c, "registry command not offered in completion")

# --- dispatcher: what cli/sbin/nftban can actually reach (v1.235) ---
# GATE-CLI-SURFACE-PARITY-CHECKER-READS-NO-DISPATCHER: this guard names the
# dispatcher as its authority and was handed its path, but never opened it, so a
# registry/completion command with no handler passed as "parity clean". A
# command is DISPATCHABLE when the dispatcher auto-loads cli/cmd_<cmd>.sh for it
# (the main path), maps it to another file in an explicit special case, or
# handles it in one of its own case arms.
sbin_txt = open(sbin_path, errors="ignore").read()
special = dict(re.findall(r'\[\[ "\$cmd" == "([a-z0-9_-]+)" \]\]; then\s*\n\s*cmd_file="\$\{NFTBAN_LIB_DIR\}/cli/(cmd_[a-z0-9_]+\.sh)"', sbin_txt))
arm_labels = set()
for lab in re.findall(r'^\s*([a-z-][a-z0-9|_-]*)\)\s*$', sbin_txt, re.M):
    arm_labels.update(lab.split("|"))
def dispatchable(c):
    if c in special and os.path.isfile(os.path.join("cli/lib/nftban/cli", special[c])):
        return True
    if os.path.isfile(f"cli/lib/nftban/cli/cmd_{c}.sh"):
        return True
    return c in arm_labels

print("== dispatcher: every registry/completion command must be reachable ==")
for c in sorted((reg_cmds | comp_cmds) - KNOWN_NONCMD):
    if c in alias_flat or c in ALLOW_INTERNAL:
        continue
    if dispatchable(c):
        continue
    emit("UNREACHABLE_IN_DISPATCHER", c, "no cli/cmd_<cmd>.sh, no special case, no dispatcher case arm")
print(f"  INFO: dispatcher reach — {len(special)} special-case file mappings, {len(arm_labels)} case-arm labels")

# --- the other direction (v1.242, GATE-CLI-PARITY-DISPATCH-TO-REGISTRY-UNCHECKED) ---
# Every name that the dispatcher accepts must be a registry command or alias. Two levels:
#   nftban <command>         a cli/cmd_<command>.sh with its entrypoint, a special case, or an arm of
#                            the dispatch cases in main(). Exceptions only in DISPATCH_ONLY below.
#   nftban <command> <verb>  the arms of the case on the first argument in nftban_cmd_<command>().
#                            Verbs that were unregistered before this check are counted in
#                            data/cli-unregistered-verbs-baseline.tsv; a new one fails.
def lines_of(path):
    """Source lines with comments and heredoc bodies emptied (line numbers stay)."""
    out, term = [], None
    for l in open(path, errors="ignore").read().split("\n"):
        if term is not None:
            if l.strip() == term: term = None
            out.append(""); continue
        code = re.sub(r'"(?:[^"\\]|\\.)*"', '""', l)
        if not l.lstrip().startswith("#") and re.search(r"(?<!<)<<(?!<)-?\s*['\"\\]?[A-Za-z_\"]", code):
            d = re.search(r"(?<!<)<<(?!<)-?\s*['\"\\]?([A-Za-z_]\w*)", l)
            term = d.group(1) if d else None
        out.append("" if l.lstrip().startswith("#") else l)
    return out
def body(L, name):
    for i, l in enumerate(L):
        if re.match(r'^(?:function\s+)?' + re.escape(name) + r'\s*\(\)', l):
            for j in range(i + 1, len(L)):
                if L[j].rstrip() == "}": return L[i:j + 1], i + 1
    return None, 0
LABEL = re.compile(r'''^\s*\(?((?:"[^"]*"|'[^']*'|[^\s"'()|]+)(?:\s*\|\s*(?:"[^"]*"|'[^']*'|[^\s"'()|]+))*)\s*\)''')
def outer_cases(B):
    """(subject, [(line offset, label)]) for the case statements that are not inside another case."""
    stack, out = [], []
    for i, l in enumerate(B):
        s = l
        m = re.match(r'^\s*case\s+(.+?)\s+in\b\s*(.*)$', s)
        if m:
            stack.append([m.group(1).strip('"'), [], True])
            s = m.group(2)
        if stack and stack[-1][2] and s.strip():
            m = LABEL.match(s)
            if m:
                stack[-1][1] += [(i, x.strip().strip("\"'")) for x in m.group(1).split("|")]
                stack[-1][2] = False
        if stack and re.search(r';;&?\s*(?:#.*)?$|;&\s*$', s): stack[-1][2] = True
        if stack and re.search(r'(?:^|;)\s*esac\b', s):
            done = stack.pop()
            if not stack: out.append((done[0], done[1]))
    return out
WORD = re.compile(r'^[a-z][a-z0-9_-]*$')
DISPATCH_ONLY = {
    "hello": "the screen of nftban without arguments",
    "init": "forwarded to nftban-core", "ports": "forwarded to nftban-core",
    "analytics": "forwarded to nftban-core", "profile-sync": "forwarded to nftban-core",
    "install": "help text only, the package does it", "uninstall": "help text only, the package does it",
    "rebuild": "help text only, the package does it",
}
reg_sub, cur, insub, sub = {}, None, False, None
for line in open(reg_path):
    m = re.match(r'^([a-z][a-z0-9_-]*):\s*$', line)
    if m: cur, insub, sub = m.group(1), False, None; reg_sub[cur] = set(); continue
    if cur and re.match(r'^  \S', line): insub, sub = line.startswith("  subcommands:"), None; continue
    if not insub: continue
    m = re.match(r'^    ([A-Za-z0-9_-]+):\s*(.*)$', line)
    if m: sub = m.group(1); reg_sub[cur].add(sub)
    a = re.match(r'^      aliases:\s*\[([^\]]*)\]', line) or (m and re.search(r'\baliases:\s*\[([^\]]*)\]', m.group(2)))
    if a and sub: reg_sub[cur] |= set(re.findall(r'[A-Za-z0-9_-]+', a.group(1)))

print("== registry: every command and verb of the dispatcher must be registered ==")
main_body, _ = body(lines_of(sbin_path), "main")
top = {}
for subject, labels in outer_cases(main_body or []):
    if subject == "$cmd":
        for _, lab in labels:
            if WORD.match(lab): top[lab] = "arm in main()"
for m in re.finditer(r'^\s+([a-z|-]+)\)\s*\n\s*/usr/lib/nftban/bin/nftban-core "\$@"',
                     "\n".join(x for x in main_body or [] if x.strip()), re.M):
    for lab in m.group(1).split("|"): top[lab] = "forwarded to nftban-core"
for c in special: top[c] = special[c]
verbs, modules = [], 0
for path in sorted(glob.glob("cli/lib/nftban/cli/cmd_*.sh")):
    token = os.path.basename(path)[4:-3]
    B, first = body(lines_of(path), "nftban_cmd_" + token)
    if B is None: continue                      # a library of another module, not a command
    name = token.replace("_", "-")
    top.setdefault(name, os.path.basename(path))
    m = re.search(r'\b(\w+)="?\$\{?1(?:[:}"\s]|$)', "\n".join(B))
    subjects = {"$1", "${1:-}"} | ({"$" + m.group(1)} if m else set())
    found, seen, cases = 0, set(), outer_cases(B)
    if not any(s in subjects and any(WORD.match(x) for _, x in labs) for s, labs in cases):
        subjects |= {"$subcmd", "$action"}      # taken from the arguments in a loop (fhs, profile)
    for subject, labels in cases:
        if subject not in subjects: continue
        for off, lab in labels:
            if not WORD.match(lab): continue
            found += 1
            if lab != "help" and lab not in reg_sub.get(name, set()) and lab not in seen:
                seen.add(lab); verbs.append((name, lab, first + off, path))
    modules += found > 0
# The scan itself must have worked: these are always there.
for probe, there in (("command ban", "ban" in top), ("arm verify in main()", "verify" in top),
                     ("nftban-core forward", "ports" in top), ("verbs in at least 30 modules", modules >= 30)):
    if not there: emit("SCAN_BROKEN", probe, "the dispatcher could not be read")
for c in sorted(top):
    if c in reg_cmds or c in alias_flat or c in ALLOW_META: continue
    if c in DISPATCH_ONLY: print(f"  DISPATCH_ONLY: {c} — {DISPATCH_ONLY[c]}"); continue
    emit("MISSING_FROM_REGISTRY", c, f"the dispatcher accepts it ({top[c]}), the registry has no command or alias")
print(f"  INFO: {len(top)} commands and {modules} modules with verbs read from the dispatcher")
rows = "".join(f"{ln}\tVERB_NOT_IN_REGISTRY\t{p}\tnftban {n} {v}\n" for n, v, ln, p in verbs)
if os.environ.get("CLI_PARITY_FINDINGS"):
    open(os.environ["CLI_PARITY_FINDINGS"], "w").write(rows)
sys.stdout.flush()
r = subprocess.run([sys.executable, "scripts/ci/lib/counted_baseline.py", "scripts/ci/data/cli-unregistered-verbs-baseline.tsv"],
                   input=rows, text=True)
if r.returncode: fails.append(("VERB_BASELINE", "new, stale or wrong rows, see above"))

print("== required confirmed fixes (v1.205 / FULL_CLI_SURFACE_PARITY_AUDIT) ==")
def reg_has_subcmd(cmd, sub, flag=None):
    # scan the registry block for 'cmd:' then its subcommands for 'sub:' (+ optional flag line)
    block=[]; cap=False
    for line in open(reg_path):
        if re.match(rf'^{cmd}:\s*$', line): cap=True; continue
        if cap and re.match(r'^[a-z][a-z0-9_-]*:\s*$', line): break
        if cap: block.append(line)
    body="".join(block)
    ms=re.search(rf'^    {sub}:\s*$(.*?)(?=^    [a-z]|\Z)', body, re.M|re.S)
    if not ms: return False
    if flag and flag not in ms.group(1): return False
    return True
checks = [
  ("firewall rebuild present", reg_has_subcmd("firewall","rebuild")),
  ("firewall restore present", reg_has_subcmd("firewall","restore")),
  ("firewall record present",  reg_has_subcmd("firewall","record")),
  ("trust aliases includes cloudflare", "cloudflare" in reg_alias.get("trust",set())),
  ("geoban update aliases includes refresh", reg_has_subcmd("geoban","update","refresh")),
  ("fhs check deprecated", reg_has_subcmd("fhs","check","deprecated: true")),
  ("port list deprecated", reg_has_subcmd("port","list","deprecated: true")),
]
for name,ok in checks:
    if ok: print(f"  PASS: {name}")
    else: emit("ALIAS_NOT_MARKED" if "alias" in name or "deprecated" in name else "MISSING_FROM_REGISTRY", name, "expected by audit")

print("== duplicate-handler (grouped case-arm) scan — informational unless unmarked ==")
dups=0
for sh in glob.glob("cli/lib/nftban/cli/cmd_*.sh"):
    for ln in open(sh, errors="ignore"):
        m=re.match(r'^\s*([a-z][a-z0-9_-]*(?:\|[a-z][a-z0-9_-]*){1,})\)\s*$', ln)
        if m and "|" in m.group(1):
            verbs=m.group(1).split("|")
            if len(verbs)>=2:
                dups+=1
                # informational; registry alias/deprecated markers are the resolution
print(f"  INFO: {dups} grouped case-arms (multiple verbs → one handler) across cmd_*.sh — resolve via registry alias/deprecated markers (guard does not fail on these)")

print()
if fails:
    print(f"RESULT: DRIFT_FOUND — {len(fails)} blocking item(s):")
    for c,i in fails: print(f"  - {c}: {i}")
    sys.exit(1)
print("RESULT: PASS — CLI surface parity clean (registry ↔ completion ↔ dispatcher ↔ confirmed fixes)")
PY
