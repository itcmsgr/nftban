#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 R6: polkit validator judges code, not comments
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="polkit-validator-static-truth-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="polkit_validator_static_truth_v1241_test"
# meta:ta.owner="security"
# meta:ta.module="polkit-validator"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="BUG-POLKIT-VALIDATE-FALSE-CRITICAL-FAILS-ON-EXACT-ALLOWLIST-AND-COMMENTS + RAT-020 (v1.241 R6). Up to v1.240 `nftban polkit validate` said RESULT: FAILED on the shipped, correct rules: Array.indexOf exact-allowlist checks were flagged as wildcards, the word pkexec in comments was flagged as a privilege-escalation reference, the unit list was stale (every newer unit an 'Extra unit') and a quoted comment phrase was parsed as a unit; the rules still granted nftban-login-monitor.service (removed v1.23.0). Sources the REAL validator (main not run) and runs its static checks on (a) the shipped rules with a unit-file directory built from install/systemd: no FAIL, no not-installed grant, no comment phrase as a unit; (b) planted unsafe rules (indexOf with a literal, startsWith, regex .test, an active pkexec grant): each must FAIL; (c) a grant for a unit that is not installed: WARN. Repo authority: every nftban unit granted by the shipped rules is in the install list. Run against the v1.240 tree the shipped-rules arms FAIL (negative control). Hermetic, no polkit or systemd contact."
# meta:inventory.files="cli/lib/nftban/tests/polkit_validator.sh,packaging/polkit-1/rules.d/10-nftban-systemd.rules,packaging/polkit-1/rules.d/20-nftban-auditor.rules,install/packaging/systemd/nftban-systemd-install.list"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
VALIDATOR="$LIB_DIR/tests/polkit_validator.sh"
RULES="$ROOT/packaging/polkit-1/rules.d"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

# The validator without its trailing `main "$@"`, so its functions can be called.
sed '/^main "\$@"$/d' "$VALIDATOR" > "$W/validator_lib.sh"
mkdir -p "$W/units"
for u in "$ROOT"/install/systemd/*.service "$ROOT"/install/systemd/*.timer; do : > "$W/units/$(basename "$u")"; done

# run_checks <rules-dir> <check...>: prints the check output, then "COUNTS fail=N warn=N"
run_checks() {
    local dir="$1"; shift
    NFTBAN_POLKIT_UNIT_DIRS="$W/units" bash -c '
        source "$1" || exit 97
        dir="$2"; shift 2
        find_rule_file() { [[ -f "$dir/$1" ]] && echo "$dir/$1"; }
        FOUND_RULE_PATHS=()
        for f in "$dir"/*.rules; do FOUND_RULE_PATHS+=("$f"); done
        for c in "$@"; do "$c" || true; done
        echo "COUNTS fail=$FAIL_COUNT warn=$WARN_COUNT"
    ' _ "$W/validator_lib.sh" "$dir" "$@" 2>&1 | sed 's/\x1b\[[0-9;]*m//g'
}
counts() { sed -n 's/^COUNTS //p' <<<"$1"; }

echo "[1] shipped rules: correct policy, no false FAIL"
out=$(run_checks "$RULES" static_check_wildcards static_check_pkexec static_check_unit_whitelist)
[[ "$(counts "$out")" == fail=0* ]] && ok "wildcards + pkexec + unit whitelist: 0 FAIL" || { bad "shipped rules FAIL: $(counts "$out")"; grep -E '^\[FAIL\]|Line:' <<<"$out" | sed 's/^/        /'; }
grep -q 'not installed' <<<"$out" && bad "a granted NFTBan unit is not shipped: $(grep 'not installed' <<<"$out")" || ok "every granted NFTBan unit is a shipped unit"
grep -qiE 'no pkexec|nft polkit' <<<"$out" && bad "a comment phrase was parsed as a unit" || ok "no comment phrase parsed as a unit"
grep -q 'nftban-login-monitor' "$RULES/10-nftban-systemd.rules" && bad "RAT-020: rules still grant nftban-login-monitor.service" || ok "RAT-020: no grant for nftban-login-monitor.service"

echo "[2] planted unsafe rules must FAIL"
plant() {  # plant <name> <js line>
    mkdir -p "$W/p_$1"
    printf 'polkit.addRule(function (action, subject) {\n    var unit = action.lookup("unit");\n    %s\n    return polkit.Result.NOT_HANDLED;\n});\n' "$2" > "$W/p_$1/10-nftban-systemd.rules"
}
plant indexof   'if (unit.indexOf("nftban") === 0) { return polkit.Result.YES; }'
plant starts    'if (unit.startsWith("nftban")) { return polkit.Result.YES; }'
plant regex     'if (/^nftban/.test(unit)) { return polkit.Result.YES; }'
plant mixed     'var ok = ["a.service"]; if (ok.indexOf(unit) >= 0 || unit.indexOf("nftban") >= 0) { return polkit.Result.YES; }'
for p in indexof starts regex mixed; do
    out=$(run_checks "$W/p_$p" static_check_wildcards)
    [[ "$(counts "$out")" != fail=0* ]] && ok "planted $p -> FAIL" || bad "planted $p was accepted"
done
mkdir -p "$W/p_pkexec"
printf 'polkit.addRule(function (action, subject) {\n    if (action.id == "org.freedesktop.policykit.exec") {\n        return polkit.Result.YES;\n    }\n});\n' > "$W/p_pkexec/10-nftban-systemd.rules"
out=$(run_checks "$W/p_pkexec" static_check_pkexec)
[[ "$(counts "$out")" != fail=0* ]] && ok "active pkexec grant -> FAIL" || bad "active pkexec grant was accepted"
# control: the same word only in a comment is not a finding
mkdir -p "$W/p_comment"
printf '// NO pkexec privileges; never unit.indexOf("nftban")\npolkit.addRule(function (action, subject) {\n    var allowedUnits = [ "nftband.service" ];\n    var unit = action.lookup("unit");\n    /* old: unit.startsWith("nftban") */\n    if (allowedUnits.indexOf(unit) >= 0) { return polkit.Result.YES; }\n});\n' > "$W/p_comment/10-nftban-systemd.rules"
out=$(run_checks "$W/p_comment" static_check_wildcards static_check_pkexec)
[[ "$(counts "$out")" == fail=0* ]] && ok "same words only in comments + exact allowlist -> no FAIL" || bad "comment words flagged: $(grep -E '^\[FAIL\]|Line:' <<<"$out" | tr '\n' ' ')"

echo "[3] a grant without an installed unit is reported"
mkdir -p "$W/p_ghost"
sed 's|"nftband.service",|"nftband.service",\n            "nftban-ghost.service",|' "$RULES/10-nftban-systemd.rules" > "$W/p_ghost/10-nftban-systemd.rules"
out=$(run_checks "$W/p_ghost" static_check_unit_whitelist)
grep -q 'Granted unit is not installed: nftban-ghost.service' <<<"$out" && ok "nftban-ghost.service -> WARN not installed" || bad "ghost grant not reported"

echo "[4] repo authority: every granted nftban unit is in the install list"
list="$ROOT/install/packaging/systemd/nftban-systemd-install.list"
granted=$(NFTBAN_POLKIT_UNIT_DIRS="$W/units" bash -c 'source "$1"; extract_js_array "$2" allowedUnits' _ "$W/validator_lib.sh" "$RULES/10-nftban-systemd.rules" 2>/dev/null)
miss=0
while IFS= read -r u; do
    [[ "$u" =~ ^nftban ]] || continue
    grep -qxF -- "$u" "$list" || { bad "granted but not shipped: $u"; miss=1; }
done <<<"$granted"
[[ -n "$granted" && $miss -eq 0 ]] && ok "all granted nftban units are shipped ($(grep -c '^nftban' <<<"$granted") units)"

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
