#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# =============================================================================
# NFTBan v1.227 Lane-1 — MAIL-F1 netrc-host behavioral transport proof
# =============================================================================
# meta:name="mail_netrc_auth_transport_v1227_test"
# meta:type="test"
# meta:version="1.227.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="MAIL-F1 behavioral proof: drives the real nftban_mail_send curl-SMTP path with a fake curl that captures argv and the option source (-K). v1.242: user and password go to curl on a pipe for the one SMTP URL (before: a netrc file whose machine had to equal the host); asserts they arrive unchanged, are not in the arguments, output or files, and that an empty user gives no authentication. NO real network."
# meta:input="None (sources nftban_mail.sh read-only; fake curl on PATH; no network)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,grep,mktemp,awk"
# meta:inventory.files="cli/lib/nftban/core/nftban_mail.sh"
# meta:inventory.binaries="bash,grep,mktemp,awk"
# meta:inventory.env_vars="NFTBAN_MAIL_METHOD,NFTBAN_SMTP_HOST,NFTBAN_SMTP_PORT,NFTBAN_SMTP_USER,NFTBAN_SMTP_PASS,NFTBAN_MAIL_RECIPIENT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="mail_netrc_auth_transport_v1227_test"
# meta:ta.owner="mail"
# meta:ta.module="mail-smtp-netrc"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
MAIL_LIB="$ROOT/cli/lib/nftban/core/nftban_mail.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  [PASS] $1"; }
bad() { FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }
assert() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

echo "=== mail_netrc_auth_transport_v1227 ==="

# --- one hermetic send with a fake curl; returns the captured option source (NETRC) + argv paths ---
run_send() {
    # $1=SMTP_HOST  $2=SMTP_USER  $3=SMTP_PASS  -> sets globals CAP NETRC OUT
    local host="$1" user="$2" pass="$3"
    SB="$(mktemp -d)"; mkdir -p "$SB"/{data,run,log,state}
    CAP="$SB/curl.args"; NETRC="$SB/netrc.copy"
    cat > "$SB/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$CAP"
prev=""; for a in "\$@"; do [[ "\$prev" == "-K" ]] && { [[ -p "\$a" ]] && echo fifo > "$SB/kind"; cat "\$a" > "$NETRC"; }; prev="\$a"; done
exit 0
EOF
    chmod +x "$SB/curl"
    # shellcheck disable=SC2034  # OUT is a global consumed by the assertions after run_send returns
    OUT="$(
        PATH="$SB:$PATH" \
        NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTBAN_DATA_DIR="$SB/data" NFTBAN_RUN_DIR="$SB/run" \
        NFTBAN_LOG_DIR="$SB/log" NFTBAN_STATE_DIR="$SB/state" \
        NFTBAN_MAIL_METHOD="curl" NFTBAN_SMTP_HOST="$host" NFTBAN_SMTP_PORT="587" \
        NFTBAN_SMTP_USER="$user" NFTBAN_SMTP_PASS="$pass" NFTBAN_MAIL_RECIPIENT="to@example.test" \
        bash -c '
            set -Eeuo pipefail
            # shellcheck disable=SC1090
            source "'"$MAIL_LIB"'"
            nftban_mail_send "hermetic body" "to@example.test" 2>&1 || true
        '
    )"
}

# --- primary case: user and password reach curl, for the one URL it connects to ----
run_send "smtp.example.test" "test-user" 'test "secret" \ x'
assert "curl reached (argv captured)"                '[[ -s "$CAP" ]]'
assert "user and password given to curl, unchanged"  '[[ "$(cat "$NETRC")" == '"'"'user = "test-user:test \"secret\" \\ x"'"'"' ]]'
assert "CURL_SMTP_URL_HOST = connection host"        'grep -q "smtp://smtp.example.test:587\|smtps://smtp.example.test" "$CAP"'
assert "password and user not in curl arguments"     '! grep -q "secret\|test-user" "$CAP"'
assert "option source is a pipe, not a file"         '[[ "$(cat "$SB/kind")" == fifo ]]'
assert "PASSWORD_NOT_PRINTED_IN_DIAGNOSTICS"         '! grep -q "secret" <<<"$OUT"'
assert "no credential file left"                     '! grep -rq "secret" "$SB/run" "$SB/data" "$SB/log" "$SB/state"'
rm -rf "$SB"

# --- edge (b): empty USER -> no authentication -------------------------------------
run_send "smtp.example.test" "" ""
assert "EDGE_EMPTY_USER: curl reached"               '[[ -s "$CAP" ]]'
assert "EDGE_EMPTY_USER gives curl no user"          '[[ ! -s "$NETRC" ]]'
rm -rf "$SB"

echo ""
echo "=== mail_netrc_auth_transport_v1227: PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
