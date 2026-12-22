#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239: `nftban pro enroll` validates before it writes, reads the real HTTP code,
#          and refuses a token on the command line
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="pro_enroll_token_truth_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="BUG-PRO-CLI-TOKEN-BILLING-TEXTS-POINT-TO-NONEXISTENT-SELF-SERVICE (F), BUG-PRO-ENROLL-HTTP-CODE-CAPTURE-CURL-F-APPENDS-000, BUG-PRO-ENROLL-WRITES-TOKEN-BEFORE-VALIDATION, BUG-PRO-ENROLL-TOKEN-ON-ARGV-ACCEPTED (E1 core review 2026-11-28, lead-verified). Drives the REAL nftban_pro_cmd_enroll + _pro_write_token_secure from cli/cmd_pro.sh with a fake curl on PATH that behaves like curl (-f: exit 22 after printing the code on >=400; no HTTP answer: prints 000, exit 7). Cases: --token VALUE refused (rc 2, nothing written); 401 reaches the 401 branch and leaves an existing token unchanged; 200 writes the new token; network error keeps an existing token and saves a new one only when none is stored; an unexpected code writes nothing. v1.241 D23: 200 records consent=on through nftban_pro_record_consent (stubbed here); 401 records none. Non-vacuity: v1.238.4 fails (401 read as 401000; token written before validation; --token accepted). Sandbox only; fake tokens; no network, no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_pro.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,mktemp,jq"
# meta:inventory.files="cli/lib/nftban/cli/cmd_pro.sh"
# meta:inventory.binaries="bash,awk,mktemp,jq"
# meta:inventory.env_vars="NFTBAN_PRO_TOKEN,NFTBAN_PRO_TOKEN_FILE,NFTBAN_PRO_DATA_DIR,NFTBAN_RUN_DIR,NFTBAN_PRO_STATUS_URL,NFTBAN_PRO_TIMEOUT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="pro_enroll_token_truth_v1239_test"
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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/bin" "$W/run" "$W/data" "$W/etc"
# Fake curl: honours -f like curl (on >= 400 it prints the -w code, then exits 22); FAKE_CODE=000 = no answer.
cat > "$W/bin/curl" <<'EOF'
#!/usr/bin/env bash
f=0; out=""; w=""
while [[ $# -gt 0 ]]; do case "$1" in -sf|-fs|-f) f=1;; -o) out="$2"; shift;; -w) w="$2"; shift;; esac; shift; done
code="${FAKE_CODE:-200}"
if [[ "$code" == 000 ]]; then [[ -n "$w" ]] && printf '000'; exit 7; fi
[[ -n "$out" ]] && printf '{"plan":"pro","status":"active","expires_at":"2099-01-01","reason":"test"}' > "$out"
[[ -n "$w" ]] && printf '%s' "$code"
(( f == 1 && code >= 400 )) && exit 22
exit 0
EOF
chmod +x "$W/bin/curl"
FUNCS="$W/funcs.sh"
# v1.241: enroll takes its temporaries from nftban_mktemp, which the real CLI has from env.sh
# (lib/nft_writers.sh); the extracted functions get it the same way.
printf 'source %q\n' "$LIB/lib/nft_writers.sh" > "$FUNCS"
awk '/^_pro_write_token_secure\(\)|^nftban_pro_cmd_enroll\(\)/{f=1} f{print} f&&/^}/{f=0}' "$LIB/cli/cmd_pro.sh" >> "$FUNCS"
grep -q '^nftban_pro_cmd_enroll()' "$FUNCS" || { echo "FATAL: nftban_pro_cmd_enroll not found"; exit 1; }
OLD="OLD-token-0123456789abcdef-stored"; NEW="NEW-token-0123456789abcdef-offered"
# run <label> <code> <existing:yes|no> [args…]
run(){ local label="$1" code="$2" existing="$3"; shift 3
    rm -f "$W/etc/pro.token"; [[ "$existing" == yes ]] && printf '%s' "$OLD" > "$W/etc/pro.token"
    env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" FAKE_CODE="$code" NFTBAN_PRO_TOKEN="$NEW" \
        NFTBAN_PRO_TOKEN_FILE="$W/etc/pro.token" NFTBAN_PRO_DATA_DIR="$W/data" NFTBAN_RUN_DIR="$W/run" \
        NFTBAN_PRO_STATUS_URL="https://pro.example.invalid/api/v1/enroll/status" NFTBAN_PRO_TIMEOUT=2 \
        FUNCS="$FUNCS" LABEL="$label" bash -c 'source "$FUNCS"; nftban_pro_ensure_server_id(){ echo "srv-0000000000000000-00000000"; }; nftban_pro_record_consent(){ echo "$1" > "$HOME/$LABEL.consent"; }; nftban_pro_cmd_enroll "$@"' _ "$@" \
        > "$W/$label.out" 2>&1; echo $? > "$W/$label.rc"; }
tok(){ [[ -f "$W/etc/pro.token" ]] && cat "$W/etc/pro.token" || echo ABSENT; }

echo "=== A. --token VALUE is refused ==="
run A 200 no --token "$NEW"
[[ "$(cat "$W/A.rc")" == 2 ]] && ok "rc 2" || no "rc $(cat "$W/A.rc")"
[[ "$(tok)" == ABSENT ]] && ok "nothing written" || no "token written from argv"
grep -q -- '--token-file' "$W/A.out" && ok "names the safe alternatives" || no "no alternative named"
grep -qF "$NEW" "$W/A.out" && no "the refusal echoes the supplied token" || ok "the refusal never shows the supplied token"
run A2 200 no --token="$NEW"
[[ "$(cat "$W/A2.rc")" == 2 && "$(tok)" == ABSENT ]] && ! grep -qF "$NEW" "$W/A2.out" && ok "--token=VALUE form refused too, token not shown" || no "--token=VALUE form" "$(head -3 "$W/A2.out")"

echo "=== B. 401 reaches the 401 branch; the stored token is unchanged ==="
run B 401 yes
grep -q 'Invalid Token (401)' "$W/B.out" && ok "401 branch reached" || no "401 branch not reached" "$(grep -m1 -E 'Enrollment' "$W/B.out")"
[[ "$(tok)" == "$OLD" ]] && ok "stored token unchanged" || no "stored token is now: $(tok)"
[[ "$(cat "$W/B.rc")" == 1 ]] && ok "rc 1" || no "rc $(cat "$W/B.rc")"

echo "=== C. 200 writes the new token ==="
run C 200 yes
[[ "$(cat "$W/C.rc")" == 0 ]] && ok "rc 0" || no "rc $(cat "$W/C.rc")"
[[ "$(tok)" == "$NEW" ]] && ok "new token stored" || no "token is: $(tok)"
# v1.241 D23: a successful enrolment records the operator's consent; other codes record nothing.
[[ "$(cat "$W/C.consent" 2>/dev/null)" == on ]] && ok "200 records consent=on" || no "200 consent record: $(cat "$W/C.consent" 2>/dev/null || echo none)"
[[ ! -e "$W/B.consent" ]] && ok "401 records no consent" || no "401 recorded consent"

echo "=== D. network error: an existing token is kept; a first token is saved ==="
run D 000 yes
[[ "$(tok)" == "$OLD" ]] && ok "existing token not replaced by an unverified one" || no "existing token replaced"
[[ "$(cat "$W/D.rc")" == 1 ]] && ok "rc 1 (retry later)" || no "rc $(cat "$W/D.rc")"
run D2 000 no
[[ "$(tok)" == "$NEW" ]] && ok "first token saved (unverified) for a later retry" || no "first token not saved"

echo "=== E. unexpected code writes nothing ==="
run E 500 yes
[[ "$(tok)" == "$OLD" ]] && ok "stored token unchanged on HTTP 500" || no "token changed on 500"
grep -q 'Unexpected Error (HTTP 500)' "$W/E.out" && ok "reports the real code 500" || no "code shown" "$(grep -m1 Unexpected "$W/E.out")"

echo "=== F. no message points to a self-service, billing or token page that does not exist (portal B10) ==="
if grep -nE 'pro\.nftban\.com(/billing|/settings/tokens)|Get (your|a new) token at' "$LIB/cli/cmd_pro.sh" >/dev/null; then
    no "nonexistent page still named" "$(grep -nE 'pro\.nftban\.com(/billing|/settings/tokens)|Get (your|a new) token at' "$LIB/cli/cmd_pro.sh" -m1)"
else ok "texts describe the on-request process"; fi

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
