#!/usr/bin/env bash
# =============================================================================
# NFTBan — P12-E01 + OPEN-STALE-CONFFILE-ARTIFACT-SEMANTIC-REENTRY: displaced config is reported
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="displaced-config-report-p12e01-v1240-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="P12-E01 + OPEN-STALE-CONFFILE-ARTIFACT-SEMANTIC-REENTRY (v1.240). Package-manager leftovers (.rpmsave/.rpmorig/.dpkg-old) under /etc/nftban are never loaded. Drives the REAL nftban_health_check_config against a sandbox config dir and asserts each displaced file is a WARNING with the right note (entries unique to a displaced whitelist/blacklist, older-release nftables.conf, absent active file), that patterns.d is left to BotScan, and that a clean dir reports nothing. Drives the REAL _collect_config_divergence (extracted from cmd_support.sh) and asserts the support bundle lists them. Report only: asserts no displaced file is moved or changed. In-memory/sandbox only; documentation IPs; no traffic, no firewall change."
# meta:inventory.files="cli/lib/nftban/core/nftban_health_checks_config.sh,cli/lib/nftban/cli/cmd_support.sh"
# meta:inventory.privileges="none"
# meta:ta.id="displaced_config_report_p12e01_v1240_test"
# meta:ta.owner="packaging"
# meta:ta.module="install-update-package"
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

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
HCFG="$REPO_ROOT/cli/lib/nftban/core/nftban_health_checks_config.sh"
SUPPORT="$REPO_ROOT/cli/lib/nftban/cli/cmd_support.sh"

PASS=0; FAIL=0
ok(){ echo "  ✅ $1"; PASS=$((PASS+1)); }
no(){ echo "  ❌ $1"; [ -n "${2:-}" ] && echo "       $2"; FAIL=$((FAIL+1)); }

W=$(mktemp -d)
_owner=$$
trap '[ "$$" = "$_owner" ] && rm -rf "$W"' EXIT

# ---- sandbox config dir (documentation IPs only) ---------------------------
mk_dirty() { # $1 = config dir
    local c="$1"
    mkdir -p "$c/whitelist.d" "$c/blacklist.d" "$c/conf.d/rbl" "$c/patterns.d/botscan"
    printf '# active\n192.0.2.1   # kept\n' > "$c/whitelist.d/99-manual.conf"
    printf '# saved\n192.0.2.1\n198.51.100.7  # gone\n\n203.0.113.0/24\n' > "$c/whitelist.d/99-manual.conf.rpmsave"
    # header-only active list: every saved entry is unique (empty-first-file awk trap)
    printf '# active, no entries\n' > "$c/blacklist.d/99-manual.conf"
    printf '198.51.100.9\n203.0.113.9\n' > "$c/blacklist.d/99-manual.conf.rpmsave"
    printf 'table ip nftban { }\n' > "$c/nftables.conf.rpmsave"
    printf 'RBL_ENABLED=true\n' > "$c/conf.d/rbl/main.conf.local.rpmsave"
    printf 'X=1\n' > "$c/conf.d/rbl/registry.conf"
    printf 'X=1\n' > "$c/conf.d/rbl/registry.conf.dpkg-old"
    printf 'X=1\n' > "$c/conf.d/rbl/rbls.conf.rpmorig"
    printf 'a|b\n' > "$c/patterns.d/botscan/scanner.patterns.rpmsave"
}

# shellcheck disable=SC2030,SC2031,SC2034  # globals read by the sourced health check, per subshell
run_health() { # $1 = config dir; prints "rc=N" then W:/E: issue lines
    (
        set +e
        HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2
        declare -A NFTBAN_HEALTH_ISSUES=() NFTBAN_HEALTH_RESULTS=()
        NFTBAN_HEALTH_ERRORS=(); NFTBAN_HEALTH_WARNINGS=()
        export NFTBAN_CONFIG_DIR="$1" NFTBAN_DATA_DIR="$W/data"
        # shellcheck disable=SC1090
        . "$HCFG"
        set +e
        nftban_health_check_config >/dev/null 2>&1
        echo "rc=$?"
        _m=""
        for _m in "${NFTBAN_HEALTH_WARNINGS[@]+"${NFTBAN_HEALTH_WARNINGS[@]}"}"; do echo "W:$_m"; done
        for _m in "${NFTBAN_HEALTH_ERRORS[@]+"${NFTBAN_HEALTH_ERRORS[@]}"}"; do echo "E:$_m"; done
    )
}

echo "── H1  health diagnostics reports every displaced file ────────────────"
D="$W/dirty"; mk_dirty "$D"
SUM_BEFORE=$(cd "$D" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum)
OUT=$(run_health "$D")
want() { # $1 = fixed substring, $2 = label
    case "$OUT" in *"$1"*) ok "$2";; *) no "$2" "missing: $1";; esac
}
want "Displaced file NOT loaded: whitelist.d/99-manual.conf.rpmsave (2 entries not in the active list" \
     "whitelist .rpmsave: counts the 2 entries the active list lacks"
want "Displaced file NOT loaded: blacklist.d/99-manual.conf.rpmsave (2 entries not in the active list" \
     "blacklist .rpmsave vs header-only active list: both entries counted"
want "Displaced file NOT loaded: nftables.conf.rpmsave (older release ruleset; never restore it by hand" \
     "nftables.conf.rpmsave: older-release ruleset warning"
want "Displaced file NOT loaded: conf.d/rbl/main.conf.local.rpmsave (active file absent" \
     "conf.d/rbl/main.conf.local.rpmsave: active file absent"
want "Displaced file NOT loaded: conf.d/rbl/registry.conf.dpkg-old (same as the active file" \
     ".dpkg-old reported (DEB)"
want "Displaced file NOT loaded: conf.d/rbl/rbls.conf.rpmorig (active file absent" \
     ".rpmorig reported"
case "$OUT" in *"scanner.patterns.rpmsave"*) no "patterns.d reported twice (BotScan owns it)" "$OUT";;
               *) ok "patterns.d left to BotScan (no double report)";; esac
case "$OUT" in *"W:Config issues: "*"Displaced file"*) ok "reported as a health WARNING (not an ERROR)";;
               *) no "displaced files not in the health issues list" "$OUT";; esac
SUM_AFTER=$(cd "$D" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum)
[ "$SUM_BEFORE" = "$SUM_AFTER" ] && ok "report only: no file moved, created or changed" \
                                 || no "the check mutated the config dir" ""

echo "── H2  NEGATIVE CONTROL: a clean dir reports no displaced file ────────"
C="$W/clean"; mkdir -p "$C/whitelist.d" "$C/conf.d/rbl"
printf '192.0.2.1\n' > "$C/whitelist.d/99-manual.conf"
OUT=$(run_health "$C")
case "$OUT" in *"Displaced file"*) no "clean dir reported a displaced file" "$OUT";;
               *) ok "clean dir: nothing reported";; esac

echo "── S1  support bundle lists displaced files ───────────────────────────"
FN="$W/div.sh"
awk '/^_collect_config_divergence\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$SUPPORT" > "$FN"
if [ -s "$FN" ]; then
    ok "extracted the real _collect_config_divergence from cmd_support.sh"
else
    no "could not extract _collect_config_divergence" ""
fi
run_support() { # $1 = config dir, $2 = bundle dir
    (
        set +e
        _support_log(){ :; }
        export NFTBAN_CONFIG_DIR="$1"
        # shellcheck disable=SC1090
        . "$FN"
        _collect_config_divergence "$2"
    ) >/dev/null 2>&1
    cat "$2/config-divergence/config-divergence.txt" 2>/dev/null
}
SB=$(run_support "$D" "$W/b1")
SEC=$(printf '%s\n' "$SB" | awk '/^=== Displaced Files/{f=1;next} f&&/^===/{exit} f')
for rel in whitelist.d/99-manual.conf.rpmsave blacklist.d/99-manual.conf.rpmsave nftables.conf.rpmsave \
           conf.d/rbl/main.conf.local.rpmsave conf.d/rbl/registry.conf.dpkg-old conf.d/rbl/rbls.conf.rpmorig; do
    case "$SEC" in *"FOUND: $D/$rel "*) ok "support lists $rel";;
                   *) no "support bundle misses $rel" "$SEC";; esac
done
SB=$(run_support "$C" "$W/b2")
SEC=$(printf '%s\n' "$SB" | awk '/^=== Displaced Files/{f=1;next} f&&/^===/{exit} f')
case "$SEC" in *"None found"*) ok "support: clean dir says None found";;
               *) no "support: clean dir section wrong or missing" "$SEC";; esac

echo
echo "══ RESULT: PASS=$PASS FAIL=$FAIL ══"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
