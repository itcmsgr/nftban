#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239 `nftban login status` Active Mode matches the daemon's mode
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="login_detect_mode_matches_daemon_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="v1.239 follow-up of BUG-LOGINMON-AUTO-MODE-WITH-SURICATA-HAS-NO-JOURNAL-WATCHER. The daemon (internal/loginmon/module.go detectMode) resolves LOGIN_MODE=auto with Suricata available to hybrid; the shell resolver nftban_login_detect_mode (core/nftban_login.sh), which feeds the 'Active Mode' line of `nftban login status` and the legacy alert monitor, still printed suricata. This test drives the shell resolver from the daemon's OWN mode table (TestDetectMode_AutoWithSuricataKeepsJournal in internal/loginmon/auto_mode_journal_watcher_v1239_test.go, which Go CI executes against detectMode) so the two cannot drift: every Go row is replayed through the shell with Suricata availability stubbed. Rows: auto+suricata -> hybrid, empty+suricata -> hybrid, auto without suricata -> classic, classic -> classic, hybrid -> hybrid, explicit suricata available -> suricata. One recorded divergence: explicit suricata with Suricata unavailable falls back to classic in the daemon but is refused (rc!=0) by the shell resolver (operator intent, unchanged); the test asserts that refusal so a change to either side is noticed. Also asserts (v1.241 row 1127, LOGIN_MODE deprecated) that `login status` prints no Active/Configured Mode line but nftband's input sources (the resolver feeds only the legacy `nftban login run`), and that nftban_login_init assigns it from nftban_login_detect_mode. Hermetic: sources the repo shell library with an empty temp config dir, Suricata availability and logging stubbed; no daemon, no root, no network, no firewall change."
# meta:input="None (repo source read-only; temp dir)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,grep,sed,awk"
# meta:inventory.files="cli/lib/nftban/core/nftban_login.sh,cli/lib/nftban/cli/cmd_login.sh,internal/loginmon/module.go,internal/loginmon/auto_mode_journal_watcher_v1239_test.go"
# meta:inventory.binaries="bash,grep,sed,awk"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,LOGIN_MODE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="login_detect_mode_matches_daemon_v1239_test"
# meta:ta.owner="core"
# meta:ta.module="login"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="policy-gates"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
CORE="$REPO_ROOT/cli/lib/nftban/core/nftban_login.sh"
CMD="$REPO_ROOT/cli/lib/nftban/cli/cmd_login.sh"
GO_MOD="$REPO_ROOT/internal/loginmon/module.go"
GO_TEST="$REPO_ROOT/internal/loginmon/auto_mode_journal_watcher_v1239_test.go"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

for f in "$CORE" "$CMD" "$GO_MOD" "$GO_TEST"; do
    [[ -f "$f" ]] || { echo "FAIL: missing $f"; exit 1; }
done

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT

echo "=== daemon mode table (Go) ==="
# Mode constant name -> value, from the daemon source (ModeAuto Mode = "auto").
declare -A GOVAL=()
while read -r name val; do
    GOVAL[$name]="$val"
done < <(sed -nE 's/^[[:space:]]*(Mode[A-Za-z]+)[[:space:]]+Mode[[:space:]]*=[[:space:]]*"([a-z]*)".*/\1 \2/p' "$GO_MOD")
[[ "${GOVAL[ModeAuto]:-}" == auto && "${GOVAL[ModeHybrid]:-}" == hybrid ]] \
    && ok "Mode constants read from module.go (${#GOVAL[@]})" \
    || no "Mode constants read from module.go" "got: ${!GOVAL[*]}"

gomode() { # ModeX | Mode("y") -> value
    local t="$1"
    if [[ "$t" =~ ^Mode\(\"([a-z]*)\"\)$ ]]; then printf '%s' "${BASH_REMATCH[1]}"; return 0; fi
    [[ -n "${GOVAL[$t]+x}" ]] || return 1
    printf '%s' "${GOVAL[$t]}"
}

# Rows of TestDetectMode_AutoWithSuricataKeepsJournal: {"name", configured, suricata, want},
awk '/^func TestDetectMode_AutoWithSuricataKeepsJournal\(/{f=1} f&&/^}/{exit} f' "$GO_TEST" \
    | sed -nE 's/^[[:space:]]*\{"([^"]+)",[[:space:]]*([A-Za-z]+(\("[a-z]*"\))?),[[:space:]]*(true|false),[[:space:]]*([A-Za-z]+)\},.*/\1|\2|\4|\5/p' \
    > "$W/rows"
nrows=$(wc -l < "$W/rows")
[[ "$nrows" -ge 7 ]] && ok "Go table parsed: $nrows rows" || no "Go table parsed" "only $nrows rows (expected >= 7)"
grep -qE '^auto\+suricata\|ModeAuto\|true\|ModeHybrid$' "$W/rows" \
    && ok "Go table carries auto+suricata -> ModeHybrid" \
    || no "Go table carries auto+suricata -> ModeHybrid"

echo "=== shell resolver replays the Go table ==="
# Hermetic load: empty config dir; _source_local stubbed so env.sh is not needed.
mkdir -p "$W/etc"
# shellcheck disable=SC2329  # invoked by the sourced library
_source_local() { :; }
shell_mode() { # $1 configured mode ("" = unset), $2 true|false suricata -> prints mode; rc of resolver
    (
        # The library runs under set -u and reads these at load time; all point into $W.
        export NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" \
               NFTBAN_CACHE_DIR="$W/cache" NFTBAN_LOG_DIR="$W/log"
        # shellcheck source=/dev/null
        source "$CORE" >/dev/null 2>&1
        # shellcheck disable=SC2329  # stubs override the library after source
        nftban_login_suricata_available() { [[ "$SURI" == true ]]; }
        # shellcheck disable=SC2329
        nftban_login_log() { :; }
        SURI="$2"
        if [[ -n "$1" ]]; then export LOGIN_MODE="$1"; else unset LOGIN_MODE; fi
        nftban_login_detect_mode
    )
}

# Recorded divergence (operator intent, unchanged): explicit suricata + unavailable.
# Daemon: falls back to classic. Shell: refuses (rc != 0).
while IFS='|' read -r name conf suri want; do
    cv=$(gomode "$conf") || { no "$name: unknown Go mode token $conf"; continue; }
    wv=$(gomode "$want") || { no "$name: unknown Go mode token $want"; continue; }
    rc=0; got=$(shell_mode "$cv" "$suri" 2>/dev/null) || rc=$?
    if [[ "$cv" == suricata && "$suri" == false ]]; then
        [[ $rc -ne 0 ]] \
            && ok "$name: shell refuses explicit suricata when unavailable (daemon: $wv) — recorded divergence" \
            || no "$name: recorded divergence changed" "shell printed '$got' rc=0; daemon gives $wv — re-decide this row"
        continue
    fi
    [[ $rc -eq 0 && "$got" == "$wv" ]] \
        && ok "$name: LOGIN_MODE='${cv}' suricata=$suri -> $got (daemon $wv)" \
        || no "$name: LOGIN_MODE='${cv}' suricata=$suri" "shell '$got' rc=$rc, daemon $wv"
done < "$W/rows"

echo "=== the status line shows the resolver's answer ==="
grep -qE '_LOGIN_ACTIVE_MODE=\$\(nftban_login_detect_mode\)' "$CORE" \
    && ok "nftban_login_init assigns _LOGIN_ACTIVE_MODE from nftban_login_detect_mode" \
    || no "nftban_login_init assigns _LOGIN_ACTIVE_MODE from nftban_login_detect_mode"
# v1.241 row 1127 (LOGIN_MODE deprecated): `login status` prints no mode at all; it shows the
# input sources nftband reports (_nftban_login_input_sources_lines). This resolver feeds only the
# legacy monitor (`nftban login run`). Assert no status line renders a mode, ours or the daemon's.
grep -q '_nftban_login_input_sources_lines$' "$CMD" \
    && ! grep -qE 'echo "(Active|Configured) Mode: ' "$CMD" \
    && ok "cmd_login.sh status shows nftband's input sources and no Active/Configured Mode line" \
    || no "cmd_login.sh status shows nftband's input sources and no Active/Configured Mode line"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
