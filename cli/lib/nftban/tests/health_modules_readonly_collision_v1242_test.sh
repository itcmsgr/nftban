#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: the module check of status --json reports no error that does not exist
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_modules_readonly_collision_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="health_modules_readonly_collision_v1242_test"
# meta:ta.owner="health"
# meta:ta.module="health"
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
# meta:description="STATUS-JSON-HEALTH-ERRORS-ON-HEALTHY-HOST. status loads core/nftban_stats.sh (readonly NFTBAN_BAN_LOG); the module check then loads core/nftban_login_alert.sh in a subshell, which set the same name again, so a healthy host had 'Module has syntax errors: nftban_login_alert.sh' and health.exit_code 2. L: loads the REAL files in this order and then every module of the check's own list. O: the ban log path stays the one of the stats configuration, and is the default when login_alert is loaded alone. N: a module that really has a syntax error is still an error. S: no other name that one shipped library declares readonly is assigned without a guard by another one (scan of core, cli, lib; the setup scripts run alone). Files only; no traffic, no firewall change."
# meta:inventory.files="cli/lib/nftban/core/nftban_login_alert.sh,cli/lib/nftban/core/nftban_stats.sh,cli/lib/nftban/core/nftban_health_checks_modules.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

HM="$LIB/core/nftban_health_checks_modules.sh"
mkdir -p "$W/log" "$W/data" "$W/cache" "$W/conf"
# Args: LIB_DIR. Prints "rc|issue text" of the real module check after the real stats library.
check() {
    env -i PATH="$PATH" HOME="$W" NFTBAN_LIB_DIR="$1" NFTBAN_LOG_DIR="$W/log" NFTBAN_DATA_DIR="$W/data" \
        NFTBAN_CACHE_DIR="$W/cache" NFTBAN_CONFIG_DIR="$W/conf" NFTBAN_STATE_DIR="$W/data" bash -c '
        source "$NFTBAN_LIB_DIR/core/nftban_stats.sh" >/dev/null 2>&1 || true
        [[ -n "${NFTBAN_BAN_LOG:-}" ]] || { echo "PRECONDITION|stats library did not set NFTBAN_BAN_LOG"; exit 0; }
        set +e; trap - ERR EXIT
        declare -A NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES
        declare -a NFTBAN_HEALTH_WARNINGS=() NFTBAN_HEALTH_ERRORS=()
        HEALTH_OK=0 HEALTH_WARNING=1 HEALTH_ERROR=2 HEALTH_CRITICAL=3
        source "'"$HM"'"; set +e
        nftban_health_check_modules >/dev/null 2>&1; echo "$?|${NFTBAN_HEALTH_ISSUES[modules]:-}"' 2>/dev/null
}
echo "=== L: the real libraries in the order of status --json ==="
out="$(check "$LIB")"
[[ "$out" == [0-9]*"|"* ]] && ok "L0 the check ran" || bad "L0 no result: '$out'"
[[ "$out" != *"syntax errors"* ]] && ok "L1 no module is reported with syntax errors" || bad "L1 $out"

echo "=== O: the path of the ban log ==="
p() { env -i PATH="$PATH" HOME="$W" NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$W/log" NFTBAN_CONFIG_DIR="$W/conf" bash -c "$1"' source "$NFTBAN_LIB_DIR/core/nftban_login_alert.sh" >/dev/null 2>&1; printf %s "$NFTBAN_BAN_LOG"' 2>/dev/null; }
[[ "$(p '')" == "$W/log/bans.log" ]] && ok "O1 login_alert alone: the default path" || bad "O1 '$(p '')'"
[[ "$(p 'readonly NFTBAN_BAN_LOG=/x/custom.log;')" == /x/custom.log ]] && ok "O2 after the stats library: its path is kept" || bad "O2 '$(p 'readonly NFTBAN_BAN_LOG=/x/custom.log;')'"

echo "=== N: a real syntax error is still reported ==="
mkdir -p "$W/lib"; cp -r "$LIB/core" "$LIB/lib" "$LIB/helpers" "$W/lib/" 2>/dev/null
printf 'if then fi (\n' >> "$W/lib/core/nftban_login_alert.sh"
out="$(check "$W/lib")"
[[ "${out%%|*}" == 2 && "$out" == *"syntax errors: nftban_login_alert.sh"* ]] && ok "N1 broken module: error 2, named" || bad "N1 '$out'"

echo "=== S: no other collision ==="
# Args: DIR. "NAME readonly-file assigning-file" for every unguarded pair in different files.
collisions() {
    ( cd "$1" && awk '
        FNR == 1 { doc = "" }
        doc != "" { t = $0; gsub(/^[ \t]+/, "", t); if (t == doc) doc = ""; next }
        match($0, /<<-?[ ]*["\047]?[A-Za-z_]+/) { doc = substr($0, RSTART, RLENGTH); gsub(/[^A-Za-z_]/, "", doc) }
        /^(readonly|declare -g?r[aA]?|declare -r) / {
            l = $0; sub(/^(readonly|declare) +/, "", l); while (l ~ /^-/) sub(/^-[a-zA-Z]+ +/, "", l)
            split(l, a, /[= (]/); ro[a[1]] = FILENAME }
        /^(export |declare -g )?[A-Za-z_][A-Za-z_0-9]*=/ {
            l = $0; sub(/^(export |declare -g )/, "", l); split(l, a, "="); as[a[1] SUBSEP FILENAME] = 1 }
        END { for (k in as) { split(k, x, SUBSEP); if ((x[1] in ro) && ro[x[1]] != x[2]) print x[1], ro[x[1]], x[2] } }
    ' core/*.sh cli/*.sh lib/*.sh )
}
out="$(collisions "$LIB")"
[[ -z "$out" ]] && ok "S1 none in core, cli and lib" || bad "S1 $out"
mkdir -p "$W/s/core" "$W/s/cli" "$W/s/lib"; echo 'readonly AB_C="1"' > "$W/s/core/a.sh"; echo 'AB_C="2"' > "$W/s/lib/b.sh"; : > "$W/s/cli/c.sh"
[[ "$(collisions "$W/s")" == "AB_C core/a.sh lib/b.sh" ]] && ok "S2 the scan finds a collision (not blind)" || bad "S2 '$(collisions "$W/s")'"
echo "=== health_modules_readonly_collision_v1242: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
