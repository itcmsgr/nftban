#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 D23: `pro status` and `health` say why PRO sends nothing
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="pro_consent_wording_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 D23. Before, `nftban pro status` reported ACTIVE (pro_enabled true) from a token and a cached licence alone, also after an opt-out, and `nftban health` listed timer/vmagent FIX lines (systemctl enable --now ...) that push re-enabling. Runs the REAL nftban_pro_cmd_status and nftban_health_check_pro (service probes stubbed) on sandbox files. S: consent missing -> pro_enabled false, consent \"missing\", the status line is the strict upgrade message; consent=on (root) -> ACTIVE; legacy opt-out mark -> \"PRO disabled by the operator; nothing sent\". H: consent missing -> WARNING with exactly the upgrade message and no FIX line; opted out -> NOT_INSTALLED, no FIX line; consent=on (root) -> the existing checks run and report the consent. U (root): an account that cannot enter the consent directory sees \"cannot be read by this account\", not \"paused\". Set PCW_SUBJECT_ROOT to an older tree: S and H must FAIL there. Synthetic values; sandbox only."
# meta:input="cli/lib/nftban/cli/cmd_pro.sh,cli/lib/nftban/lib/nftban_pro.sh,cli/lib/nftban/core/nftban_health_checks_integrations.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,jq,mktemp,grep"
# meta:inventory.files=""
# meta:inventory.binaries="bash,jq,mktemp,grep"
# meta:inventory.env_vars="PCW_SUBJECT_ROOT,NFTBAN_PRO_CONSENT_FILE,NFTBAN_PRO_DATA_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (the consent=on and U arms run only as root)"
# meta:ta.id="pro_consent_wording_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="pro"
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
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBDIR="${PCW_SUBJECT_ROOT:-$(cd "$HERE/.." && pwd)}"
PASS=0; FAIL=0; SKIP=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }; sk(){ SKIP=$((SKIP+1)); echo "  [SKIP] $1"; }
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
ROOT=false; [[ $EUID -eq 0 ]] && ROOT=true
MISSING='PRO paused: consent not recorded after upgrade — run: nftban pro enroll (or nftban metrics enable --pro)'
OPTOUT='PRO disabled by the operator; nothing sent'
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
chmod 755 "$W"; mkdir -p "$W/bin" "$W/etc" "$W/pro/license"
printf '#!/bin/bash\nexit 3\n' > "$W/bin/systemctl"; chmod 755 "$W/bin/systemctl"
printf 'F2-SENTINEL-PRO-TOKEN-NOT-A-SECRET-0000' > "$W/etc/pro.token"; chmod 0640 "$W/etc/pro.token"
printf 'f2f2f2f2f2f2f2f2-5e5e5e5e\n' > "$W/etc/server_id"
printf '{"status":"active","plan":"t","expires_at":"2099-01-01"}\n' > "$W/pro/license/license.json"
[[ $ROOT == true ]] && chown root:root "$W/etc" && chmod 0755 "$W/etc"

ENV=(env -i PATH="$W/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$W" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc"
     NFTBAN_PRO_DATA_DIR="$W/pro" NFTBAN_PRO_TOKEN_FILE="$W/etc/pro.token" NFTBAN_PRO_SERVER_ID_FILE="$W/etc/server_id"
     NFTBAN_PRO_CONSENT_FILE="$W/etc/pro.consent")
status() { "${ENV[@]}" bash -c 'source "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/cmd_pro.sh" >/dev/null 2>&1; set +e; nftban_pro_cmd_status "$@"' _ "$@" 2>/dev/null; }
health() { "${ENV[@]}" NFTBAN_PRO_ENABLED=true bash -c '
    declare -A NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES; declare -a NFTBAN_HEALTH_WARNINGS NFTBAN_HEALTH_ERRORS
    HEALTH_OK=0 HEALTH_WARNING=1 HEALTH_ERROR=2 HEALTH_CRITICAL=3 HEALTH_NOT_INSTALLED=4
    source "$NFTBAN_LIB_DIR/core/nftban_health_checks_integrations.sh" >/dev/null 2>&1
    nftban_service_is_active(){ return 1; }; nftban_service_exists(){ return 0; }; nftban_timer_is_active(){ return 1; }
    set +e; nftban_health_check_pro >/dev/null 2>&1; echo "rc=$?"; printf "%s\n" "${NFTBAN_HEALTH_ISSUES[pro]:-}"
    [[ $- == *e* ]] && echo "ERREXIT-LEAKED"' 2>/dev/null; }

echo "=== S. nftban pro status ==="
rm -f "$W/etc/pro.consent"
# As root the sandbox directory is root's, so the record is "missing"; otherwise the directory
# is not root's and the state is "unsafe": nothing is sent either way.
WANT_ST=missing; WANT_LINE="  Status: $MISSING"
[[ $ROOT == true ]] || { WANT_ST=unsafe; WANT_LINE="  Status: PRO paused: consent record is not trusted"; }
j=$(status --json)
[[ "$(jq -r '.pro_enabled' <<<"$j")" == false && "$(jq -r '.consent' <<<"$j")" == "$WANT_ST" ]] \
    && ok "S no trusted consent: pro_enabled false, consent \"$WANT_ST\"" || no "S json: $(jq -c '{pro_enabled,consent}' <<<"$j" 2>/dev/null || echo "$j" | head -2)"
grep -qF "$WANT_LINE" <<<"$(status | grep 'Status:')" && ok "S no trusted consent: the paused line" || no "S text: $(status | grep 'Status:')"
if [[ $ROOT == true ]]; then
    printf 'consent=on\n' > "$W/etc/pro.consent"; chmod 0644 "$W/etc/pro.consent"
    [[ "$(status --json | jq -r '.pro_enabled')" == true ]] && grep -qx "  Status: ACTIVE" <<<"$(status)" \
        && ok "S consent=on: ACTIVE" || no "S on: $(status | grep 'Status:')"
    printf '{"enabled": false, "reason": "user_disabled"}\n' > "$W/pro/status.json"
    grep -qxF "  Status: $OPTOUT" <<<"$(status)" && [[ "$(status --json | jq -r '.consent')" == off ]] \
        && ok "S legacy opt-out wins over consent=on" || no "S opt-out: $(status | grep 'Status:')"
    rm -f "$W/pro/status.json" "$W/etc/pro.consent"
else
    sk "S consent=on/opt-out need a root-owned record"
fi

echo "=== H. nftban health (PRO block) ==="
out=$(health)
grep -q ERREXIT-LEAKED <<<"$out" && no "H the check changed the caller's shell options (errexit on)" || ok "H the caller's shell options are kept"
[[ "$(head -1 <<<"$out")" == rc=1 ]] && grep -qF "${WANT_LINE#  Status: }" <<<"$(sed -n 2p <<<"$out")" && ! grep -q 'FIX' <<<"$out" \
    && ok "H no trusted consent: WARNING, the paused line, no FIX line" || no "H missing: $(tr '\n' '|' <<<"$out" | head -c 400)"
printf '{"enabled": false, "reason": "user_disabled"}\n' > "$W/pro/status.json"
out=$(health)
[[ "$(head -1 <<<"$out")" == rc=4 && "$(sed -n 2p <<<"$out")" == "$OPTOUT" ]] && ! grep -q 'FIX' <<<"$out" \
    && ok "H opted out: NOT_INSTALLED, the opt-out line, no FIX line" || no "H off: $(tr '\n' '|' <<<"$out" | head -c 400)"
rm -f "$W/pro/status.json"
if [[ $ROOT == true ]]; then
    printf 'consent=on\n' > "$W/etc/pro.consent"; chmod 0644 "$W/etc/pro.consent"
    out=$(health)
    grep -q '✓ PRO consent: recorded' <<<"$out" && grep -q 'nftban-pro-license.timer' <<<"$out" \
        && ok "H consent=on: the existing checks run" || no "H on: $(tr '\n' '|' <<<"$out" | head -c 400)"
    rm -f "$W/etc/pro.consent"

    echo "=== U. an account that cannot enter the consent directory ==="
    printf 'consent=on\n' > "$W/etc/pro.consent"; chmod 0700 "$W/etc"
    m=$(runuser -u nobody -- env NFTBAN_PRO_CONSENT_FILE="$W/etc/pro.consent" NFTBAN_PRO_DATA_DIR="$W/pro" \
        bash -c 'source "$1" >/dev/null 2>&1; set +e; nftban_pro_consent_given 2>&1; echo "rc=$?"' _ "$LIBDIR/lib/nftban_pro.sh")
    grep -q 'cannot be read by this account' <<<"$m" && grep -qx 'rc=1' <<<"$m" \
        && ok "U unreadable record: says so (not \"paused\"), nothing sent" || no "U: $(tr '\n' '|' <<<"$m")"
    chmod 0755 "$W/etc"
else
    sk "H consent=on and U need root"
fi

echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[[ $FAIL -eq 0 ]]
