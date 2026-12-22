#!/usr/bin/env bash
# =============================================================================
# NFTBan - community and PRO consents are independent and checked in every sender (v1.241 row 516)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="pro_community_consent_matrix_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="Row 516, PRO side: `nftban pro disable` keeps the token and writes status.json reason=user_disabled, but nothing read it, so the PRO senders (token-gated only) still sent on a manual service start, and a license check on a valid license called nftban_pro_enable_remote and rewrote status.json to enabled. Runs the REAL nftban_pro.sh senders with a recording curl and a recording systemctl on PATH. Matrix over the four consent combinations (community off/on x PRO off/on; PRO off = token kept + the `pro disable` status.json): community submit and send-test send only when community is on; PRO inventory submit and license check send only when PRO is on; each consent is read by its own senders only. Plus: a license-check run with a valid cached license after `pro disable` sends nothing, starts nothing and leaves status.json user_disabled; nftban_pro_enable_remote refuses past the mark; nftban_pro_clear_operator_disabled (explicit re-consent) removes it. v1.241 D23: PRO on = a recorded consent record (the harness stands in for a trusted root-owned pro.consent by overriding nftban_pro_consent_state; the ownership checks are covered by pro_consent_gate_v1241_test); PRO off = no consent record plus the legacy mark. R1: clearing the legacy mark sends only with consent recorded. Synthetic token/id values; in-memory sandbox, no network, no real systemd."
# meta:input="cli/lib/nftban/lib/nftban_pro.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,mkdir,cat,chmod,grep,find,wc,rm,jq"
# meta:inventory.files="cli/lib/nftban/lib/nftban_pro.sh"
# meta:inventory.binaries="bash,mktemp,mkdir,cat,chmod,grep,find,wc,rm,jq"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_PRO_CONSENT_FILE,NFTBAN_PRO_DATA_DIR,NFTBAN_PRO_TOKEN_FILE,NFTBAN_PRO_SERVER_ID_FILE,NFTBAN_RUN_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="pro_community_consent_matrix_v1241_test"
# meta:ta.owner="privacy"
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
LIB="$(cd "$HERE/.." && pwd)/lib/nftban_pro.sh"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin"
# Recording curl: one file per call (the URL is the last http(s) argument); never sends.
# Answers like the server would for each endpoint so the senders reach their normal end.
cat > "$W/bin/curl" <<'STUB'
#!/usr/bin/env bash
u=""; o=""; prev=""
for a in "$@"; do
    [[ "$a" == http://* || "$a" == https://* ]] && u="$a"
    [[ "$prev" == "-o" ]] && o="$a"
    prev="$a"
done
n=$(find "$REC" -name 'curl.*' | wc -l)
printf '%s\n' "$u" > "$REC/curl.$((n + 1))"
[[ -n "$o" && "$o" != /dev/null ]] && printf '{"status":"active","plan":"t","expires_at":"2099-01-01"}' > "$o"
printf 200
STUB
cat > "$W/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$REC/systemctl.log"
case "$1" in is-active) echo inactive; exit 3 ;; is-enabled) echo disabled; exit 1 ;; esac
exit 0
STUB
chmod 755 "$W/bin/curl" "$W/bin/systemctl"

DISABLED_JSON='{
  "enabled": false,
  "reason": "user_disabled",
  "disabled_at": "2026-12-21T00:00:00Z"
}'

run() { # run <case> <community on|off> <pro on|off> <snippet>
    local d="$W/$1"; rm -rf "$d"; mkdir -p "$d/etc/conf.d" "$d/pro" "$d/run" "$d/rec"
    printf 'COMMUNITY_STATS_ENABLED=%s\nCOMMUNITY_STATS_ID="0f2e0f2e-1111-4222-8333-944445555666"\n' \
        "$([[ "$2" == on ]] && echo yes || echo no)" > "$d/etc/conf.d/community_stats.conf"
    printf 'F2-SENTINEL-PRO-TOKEN-NOT-A-SECRET-0000\n' > "$d/etc/pro.token"
    printf 'f2f2f2f2f2f2f2f2-5e5e5e5e\n' > "$d/etc/server_id"
    [[ "$3" == off ]] && printf '%s\n' "$DISABLED_JSON" > "$d/pro/status.json"
    env -i PATH="$W/bin:/usr/bin:/bin" HOME="$d" REC="$d/rec" NFTBAN_CONFIG_DIR="$d/etc" \
        NFTBAN_PRO_DATA_DIR="$d/pro" NFTBAN_PRO_TOKEN_FILE="$d/etc/pro.token" \
        NFTBAN_PRO_SERVER_ID_FILE="$d/etc/server_id" NFTBAN_RUN_DIR="$d/run" SNIP="$4" \
        NFTBAN_PRO_CONSENT_FILE="$d/etc/pro.consent" PRO_ON="$3" \
        bash -c 'source "$1" >/dev/null 2>&1
                 # v1.241 D23: PRO on = consent recorded (stands in for a root-owned record).
                 [[ "$PRO_ON" == on ]] && nftban_pro_consent_state() { echo on; }
                 NFTBAN_COMMUNITY_CONF="$NFTBAN_CONFIG_DIR/conf.d/community_stats.conf"
                 set +e +o pipefail
                 eval "$SNIP"' _ "$LIB" 2>&1
}
sent() { # sent <case> <host-substring> -> number of recorded calls to that host
    local n=0 f
    for f in "$W/$1"/rec/curl.*; do [[ -f "$f" ]] && grep -q "$2" "$f" && n=$((n + 1)); done
    echo "$n"
}

SENDERS='
    nftban_community_submit >/dev/null 2>&1
    nftban_community_send_test >/dev/null 2>&1
    nftban_pro_submit_inventory true >/dev/null 2>&1
    nftban_pro_check_license >/dev/null 2>&1
    true'

echo "=== pro_community_consent_matrix_v1241 ==="
for combo in "off off" "on off" "off on" "on on"; do
    read -r c p <<<"$combo"
    k="m_${c}_${p}"
    run "$k" "$c" "$p" "$SENDERS" >/dev/null
    cs="$(sent "$k" stats.nftban.com)"; ps="$(sent "$k" pro.nftban.com)"
    if [[ "$c" == on ]]; then want_c=2; else want_c=0; fi   # submit + send-test
    if [[ "$p" == on ]]; then want_p=2; else want_p=0; fi   # inventory + license
    [[ "$cs" == "$want_c" ]] && ok "community=$c pro=$p: community sends $cs (want $want_c)" \
        || no "community=$c pro=$p: community sends $cs (want $want_c)"
    [[ "$ps" == "$want_p" ]] && ok "community=$c pro=$p: PRO sends $ps (want $want_p)" \
        || no "community=$c pro=$p: PRO sends $ps (want $want_p)"
done

# L1: license-check (timer entry) with a VALID cached license after `pro disable`
out="$(run l1 off off '
    printf "{\"status\":\"active\",\"plan\":\"t\",\"expires_at\":\"2099-01-01\"}\n" > "$NFTBAN_PRO_DATA_DIR/license.json"
    nftban_pro_license_check_timer; echo "rc=$?"')"
[[ "$(sent l1 nftban.com)" == 0 ]] && ok "L1 license-check after pro disable sends nothing" || no "L1 sent: ${out//$'\n'/|}"
grep -q "PRO disabled by the operator; nothing sent" <<<"$out" && grep -qx "rc=0" <<<"$out" \
    && ok "L1 says PRO disabled by the operator, rc 0" || no "L1 output: ${out//$'\n'/|}"
grep -q '"reason": "user_disabled"' "$W/l1/pro/status.json" && ! grep -q '"enabled": true' "$W/l1/pro/status.json" \
    && ok "L1 status.json stays user_disabled" || no "L1 status.json: $(tr '\n' ' ' < "$W/l1/pro/status.json")"
grep -q "vmagent" "$W/l1/rec/systemctl.log" 2>/dev/null && no "L1 touched vmagent" || ok "L1 no vmagent start/enable"

# L2: nftban_pro_enable_remote itself refuses past the mark (any caller)
out="$(run l2 off off 'nftban_pro_enable_remote; echo "rc=$?"')"
grep -q '"reason": "user_disabled"' "$W/l2/pro/status.json" && grep -q "nothing sent" <<<"$out" \
    && ok "L2 enable_remote keeps the operator mark" || no "L2: ${out//$'\n'/|} / $(tr '\n' ' ' < "$W/l2/pro/status.json")"

# L3: a license that turns invalid does not overwrite the operator mark
out="$(run l3 off off 'nftban_pro_disable_remote; echo "rc=$?"')"
grep -q '"reason": "user_disabled"' "$W/l3/pro/status.json" && ok "L3 disable_remote keeps the operator mark" \
    || no "L3 status.json: $(tr '\n' ' ' < "$W/l3/pro/status.json")"

# R1: explicit re-consent clears the mark; PRO then sends again
out="$(run r1 off off 'nftban_pro_clear_operator_disabled; echo "rc=$?"; nftban_pro_consent_state() { echo on; }; nftban_pro_submit_inventory true >/dev/null 2>&1; true')"
[[ ! -f "$W/r1/pro/status.json" ]] && grep -qx "rc=0" <<<"$out" && [[ "$(sent r1 pro.nftban.com)" == 1 ]] \
    && ok "R1 re-consent (mark cleared + consent recorded) sends again" || no "R1: ${out//$'\n'/|} sent=$(sent r1 pro.nftban.com)"

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
