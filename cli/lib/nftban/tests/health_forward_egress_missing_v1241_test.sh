#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - health WARN FWD-EGRESS-BRIDGE-MISSING (egress allow matches no interface)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="health_forward_egress_missing_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="FWD-EGRESS-BRIDGE-MISSING (v1.241, BUG-FWD-EGRESS-BOUND-TO-BRIDGE-NAME-COMPOSE-DOWN-UP-LOSES-EGRESS). nftban_health_check_forward_egress (core/nftban_health_checks_security.sh) reuses the Option A checker of lib/nftban_forward.sh and is read-only. Drives the REAL libs with stub ip / docker and a fixture store. Arms: H1 (negative) an egress allow whose interface exists -> OK, no warning; H2 a legacy allow whose interface is missing -> WARNING naming it + the status command; H3 a missing allow carrying a development-build 5th field whose network now uses a new bridge -> WARNING + Review, the new bridge is NOT named (owner 2026-12-13: the field is inert); H4 (negative) ip fails -> UNKNOWN, never OK, no warning; H5 the store cannot be read -> UNKNOWN; H6 no egress allow -> OK; H7 one OK and one missing allow -> exactly one warning, for the missing one; H8 read-only: the fix command is never run (stub nftban logs nothing) and the store is byte-identical; H9 nftban_health_check_all calls the check; H10 the terminal renderer shows a Forward Egress line for WARNING and for UNKNOWN, each with its issue. Negative controls: on a reference tree without the check, H3 fails (FWD_REF_ROOT); on a tree without the render entry, H10 fails (FWD_RENDER_REF_ROOT). In-memory/hermetic, documentation-style names, no traffic/firewall change."
# meta:input="cli/lib/nftban/core/nftban_health_checks_security.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,sha256sum,grep"
# meta:inventory.files="cli/lib/nftban/core/nftban_health_render.sh,cli/lib/nftban/core/nftban_health_checks_security.sh,cli/lib/nftban/core/nftban_health.sh,cli/lib/nftban/lib/nftban_forward.sh"
# meta:inventory.binaries="bash,mktemp,sha256sum,grep"
# meta:inventory.env_vars="FWD_REF_ROOT,FWD_RENDER_REF_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_forward_egress_missing_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="health"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }

echo "=== v1.241 health: FWD-EGRESS-BRIDGE-MISSING ==="
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin"
cat > "$SB/bin/ip" <<'EOF'
#!/usr/bin/env bash
[[ -f "$FIX/ip.fail" ]] && exit 1
case "$*" in
  "-o link show") i=1; while read -r n; do echo "$i: $n: <UP> mtu 1500"; i=$((i+1)); done < "$FIX/links"; exit 0 ;;
esac
exit 1
EOF
cat > "$SB/bin/docker" <<'EOF'
#!/usr/bin/env bash
[[ -f "$FIX/docker" ]] || exit 1
if [[ "$1 $2" == "network ls" ]]; then awk '{print substr($1,1,12)}' "$FIX/docker"; exit 0; fi
if [[ "$1 $2" == "network inspect" ]]; then
    awk '{printf "%s\t%s\t<no value>\t%s\t%s\n", $1, $2, $3, $4}' "$FIX/docker"; exit 0
fi
exit 1
EOF
printf '#!/bin/sh\necho "nftban $*" >> "$FIX/nftban.calls"\n' > "$SB/bin/nftban"
chmod 0755 "$SB/bin/ip" "$SB/bin/docker" "$SB/bin/nftban"

OLD="br-0123456789ab"; NEW="br-abcdef012345"
ID_NEW="abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
APP="docker:app:default:app_default"
mkfix(){ # <name> <store> <links (one per line)> [docker line]
    local d="$SB/$1"; mkdir -p "$d/etc/forward.d"
    printf '%s' "$2" > "$d/etc/forward.d/forward.conf"
    printf '%s\n' "$3" > "$d/links"
    [[ -n "${4:-}" ]] && printf '%s\n' "$4" > "$d/docker"
    printf '%s' "$d"
}
# hc <root> <fixture> <code> : sources the REAL health libs of <root>, runs <code>, prints
# "RC=<rc> RES=<result> NW=<#warnings>" then the warnings and the issue text.
hc(){
    env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$2" NFTBAN_CONFIG_DIR="$2/etc" NFTBAN_LIB_DIR="$1/cli/lib/nftban" \
        ROOT="$1" CODE="${3:-nftban_health_check_forward_egress}" bash -c '
        set -uo pipefail
        IFS=$'"'"'\n\t'"'"'
        HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2; HEALTH_CRITICAL=3; HEALTH_UNKNOWN=6
        declare -A NFTBAN_HEALTH_RESULTS=() NFTBAN_HEALTH_ISSUES=()
        declare -a NFTBAN_HEALTH_WARNINGS=() NFTBAN_HEALTH_ERRORS=()
        # shellcheck source=/dev/null
        source "$ROOT/cli/lib/nftban/core/nftban_health_checks_security.sh" >/dev/null 2>&1
        rc=0; eval "$CODE" || rc=$?
        echo "RC=$rc RES=${NFTBAN_HEALTH_RESULTS[forward_egress]:-unset} NW=${#NFTBAN_HEALTH_WARNINGS[@]}"
        printf "W: %s\n" "${NFTBAN_HEALTH_WARNINGS[@]+"${NFTBAN_HEALTH_WARNINGS[@]}"}"
        echo "I: ${NFTBAN_HEALTH_ISSUES[forward_egress]:-}"' 2>&1
}
UPL=$'uplink|eth0|lab|2026-12-13T00:00:00Z\n'
LINKS=$'lo\neth0\ndocker0\n'"$NEW"

h3(){ # the arm that must fail without the check
    local root="$1" d r
    d="$(mkfix h3 "egress|$OLD|lab|2026-12-13T00:00:00Z|$APP"$'\n'"$UPL" "$LINKS" "$ID_NEW app_default app default")"
    r="$(hc "$root" "$d")"
    if [[ "$r" == *"RES=1 NW=1"* && "$r" == *"W: FWD-EGRESS-BRIDGE-MISSING: egress allow '$OLD' matches no interface"* \
          && "$r" == *"Review (not run): nftban firewall forward status"* && "$r" != *"Fix (printed"* && "$r" != *"$NEW"* ]]; then
        # v1.241 owner decision 2026-12-13: the 5th field is inert, so no replacement is named.
        ok "H3 missing allow with a (development-build) 5th field, network now on $NEW -> WARNING + Review; $NEW not named"
    else no "H3" "$(tr '\n' '|' <<<"$r")"; fi
}

d="$(mkfix h1 "egress|$NEW|lab|2026-12-13T00:00:00Z"$'\n'"$UPL" "$LINKS")"
r="$(hc "$REPO" "$d")"
[[ "$r" == *"RC=0 RES=0 NW=0"* ]] && ok "H1 (negative) allow whose interface exists -> OK, no warning" || no "H1" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix h2 "egress|$OLD|migrated|2026-12-05T12:29:42Z"$'\n'"$UPL" "$LINKS")"
r="$(hc "$REPO" "$d")"
[[ "$r" == *"RES=1 NW=1"* && "$r" == *"W: FWD-EGRESS-BRIDGE-MISSING: egress allow '$OLD' matches no interface"* && "$r" == *"Review (not run): nftban firewall forward status"* && "$r" != *"Fix (printed"* ]] \
    && ok "H2 legacy allow missing -> WARNING + status command (no replacement named)" || no "H2" "$(tr '\n' '|' <<<"$r")"

h3 "$REPO"

d="$(mkfix h4 "egress|$NEW|lab|2026-12-13T00:00:00Z"$'\n'"$UPL" "$LINKS")"; : > "$d/ip.fail"
r="$(hc "$REPO" "$d")"
[[ "$r" == *"RC=0 RES=6 NW=0"* && "$r" == *"I: UNKNOWN: the interfaces could not be listed"* ]] \
    && ok "H4 (negative) ip fails -> UNKNOWN (6), not OK, no warning" || no "H4" "$(tr '\n' '|' <<<"$r")"

if [[ $(id -u) -ne 0 ]]; then
    d="$(mkfix h5 "egress|$NEW|lab|2026-12-13T00:00:00Z"$'\n' "$LINKS")"; chmod 000 "$d/etc/forward.d/forward.conf"
    r="$(hc "$REPO" "$d")"; chmod 644 "$d/etc/forward.d/forward.conf"
    [[ "$r" == *"RES=6 NW=0"* && "$r" == *"I: UNKNOWN: the forwarding store could not be read"* ]] \
        && ok "H5 unreadable store -> UNKNOWN" || no "H5" "$(tr '\n' '|' <<<"$r")"
else echo "  [NOT_EXECUTED] H5 unreadable store (root reads mode-000 files)"; fi

d="$(mkfix h6 "$UPL" "$LINKS")"
r="$(hc "$REPO" "$d")"
[[ "$r" == *"RC=0 RES=0 NW=0"* ]] && ok "H6 no egress allow -> OK" || no "H6" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix h7 "egress|docker0|lab|2026-12-13T00:00:00Z"$'\n'"egress|$OLD|lab|2026-12-13T00:00:00Z"$'\n'"$UPL" "$LINKS")"
r="$(hc "$REPO" "$d")"
[[ "$r" == *"RES=1 NW=1"* && "$r" == *"'$OLD'"* && "$r" != *"'docker0' matches"* ]] \
    && ok "H7 one present + one missing -> exactly one warning, for the missing one" || no "H7" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix h8 "egress|$OLD|lab|2026-12-13T00:00:00Z|$APP"$'\n'"$UPL" "$LINKS" "$ID_NEW app_default app default")"
s0=$(sha256sum < "$d/etc/forward.d/forward.conf"); l0=$(find "$d/etc" | sort)
for _ in 1 2 3 4 5; do hc "$REPO" "$d" >/dev/null; done
[[ ! -e "$d/nftban.calls" && "$s0" == "$(sha256sum < "$d/etc/forward.d/forward.conf")" && "$l0" == "$(find "$d/etc" | sort)" ]] \
    && ok "H8 read-only: fix command never run (stub nftban not called), store byte-identical, nothing created" || no "H8" "calls=$(cat "$d/nftban.calls" 2>/dev/null | tr '\n' '|')"

# all_calls NAME RC: the real nftban_health_check_all with every check replaced; the check NAME answers RC.
all_calls() {
    bash -c 'src=$1; HEALTH_DISABLED=5; declare -A NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES; NFTBAN_HEALTH_ERROR_COUNT=0; NFTBAN_HEALTH_WARNING_COUNT=0
        eval "$(sed -n "/^_nftban_health_run_if_on()/,/^}/p; /^nftban_health_check_all()/,/^}/p" "$src")"
        for f in $(grep -oE "nftban_health_(check|init)[a-z0-9_]*" "$src" | sort -u) $(sed -n "s/^ *_nftban_health_run_if_on \([a-z0-9_]*\).*/nftban_health_check_\1/p" "$src"); do
            [[ "$f" == nftban_health_check_all ]] || eval "$f() { :; }"; done
        _nftban_health_derive_counts() { echo "errors=$errors warnings=$warnings"; }
        eval "nftban_health_check_$2() { echo called; return $3; }"
        nftban_health_check_all' _ "$REPO/cli/lib/nftban/core/nftban_health.sh" "$1" "$2" 2>&1 | paste -sd' ' || true
}
r="$(all_calls forward_egress 1)"; if [[ "$r" == "called errors=0 warnings=1" ]]; then
    ok "H9 nftban_health_check_all calls nftban_health_check_forward_egress and counts its warning"
else no "H9 the check is not called by nftban_health_check_all"; fi

# H10 the terminal renderer shows the check as a line: WARNING and UNKNOWN, each with its issue.
rend(){ # <root> <result> <issue>
    env -i PATH="/usr/bin:/bin" ROOT="$1" RES="$2" ISS="$3" bash -c '
        HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2; HEALTH_CRITICAL=3; HEALTH_UNKNOWN=6
        declare -A NFTBAN_HEALTH_RESULTS=([forward_egress]="$RES") NFTBAN_HEALTH_ISSUES=([forward_egress]="$ISS")
        declare -a NFTBAN_HEALTH_WARNINGS=() NFTBAN_HEALTH_ERRORS=()
        NFTBAN_HEALTH_ERROR_COUNT=0; NFTBAN_HEALTH_WARNING_COUNT=0; NFTBAN_HEALTH_TOTAL_CHECKS=1
        # shellcheck source=/dev/null
        source "$ROOT/cli/lib/nftban/core/nftban_health_render.sh" >/dev/null 2>&1
        nftban_health_render_terminal 2>/dev/null' 2>&1
}
h10(){
    local root="$1" w u
    w="$(rend "$root" 1 "1 egress allow(s) match no interface")"
    u="$(rend "$root" 6 "UNKNOWN: the interfaces could not be listed (ip -o link failed)")"
    if grep -qE '^  Forward Egress\.* WARNING$' <<<"$w" && grep -qF '    Issue: 1 egress allow(s) match no interface' <<<"$w" \
       && grep -qE '^  Forward Egress\.* UNKNOWN$' <<<"$u" && grep -qF '    Issue: UNKNOWN: the interfaces could not be listed' <<<"$u"; then
        ok "H10 terminal render: 'Forward Egress ... WARNING' and '... UNKNOWN', each with its issue line"
    else no "H10 render" "$(grep -i 'forward' <<<"$w$u" | tr '\n' '|')"; fi
}
h10 "$REPO"

if [[ -n "${FWD_RENDER_REF_ROOT:-}" ]]; then
    echo "--- negative control: render reference tree $FWD_RENDER_REF_ROOT (H10 must FAIL) ---"
    p0=$PASS; f0=$FAIL
    h10 "$FWD_RENDER_REF_ROOT" >/dev/null
    nf=$((FAIL - f0)); PASS=$p0; FAIL=$f0
    if [[ $nf -eq 1 ]]; then ok "negative control: H10 fails on the render reference tree"; else no "negative control: H10 passed on the render reference tree"; fi
fi

if [[ -n "${FWD_REF_ROOT:-}" ]]; then
    echo "--- negative control: reference tree $FWD_REF_ROOT (H3 must FAIL) ---"
    p0=$PASS; f0=$FAIL
    h3 "$FWD_REF_ROOT" >/dev/null
    nf=$((FAIL - f0)); PASS=$p0; FAIL=$f0
    if [[ $nf -eq 1 ]]; then ok "negative control: H3 fails on the reference tree"; else no "negative control: H3 passed on the reference tree"; fi
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
