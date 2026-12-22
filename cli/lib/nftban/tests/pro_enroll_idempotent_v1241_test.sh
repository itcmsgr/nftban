#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 D23: `nftban pro enroll` on an enrolled host is idempotent
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="pro_enroll_idempotent_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 D23 (owner 2026-12-22): after the upgrade, PRO hosts re-record consent with `nftban pro enroll`. On a host that already has a valid stored token (root-owned, 0600/0640) and a server_id, enroll with no token argument reuses both: no prompt, the token file is not rewritten (same sha256 and inode), the server_id is unchanged, consent=on is recorded, and the portal sees exactly one GET to enroll/status with the same server_id per run (no POST, no body: the client creates nothing). Runs the REAL nftban_pro_cmd_enroll, nftban_pro_ensure_server_id and nftban_pro_record_consent with a recording curl stub (answers 200) and systemctl stub. E1 first re-enroll, E2 second re-enroll: identical state and calls. E3 a token given through NFTBAN_PRO_TOKEN still replaces the stored one. Root only (the stored token must be root-owned; the consent record is root's). Set PEI_SUBJECT_ROOT to an older tree: E1 must FAIL there (it prompts and stops). Synthetic token/id values; sandbox only, no network, no real systemd."
# meta:input="cli/lib/nftban/cli/cmd_pro.sh,cli/lib/nftban/lib/nftban_pro.sh,cli/lib/nftban/core/nftban_file_ops.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,jq,mktemp,stat,sha256sum"
# meta:inventory.files=""
# meta:inventory.binaries="bash,jq,mktemp,stat,sha256sum"
# meta:inventory.env_vars="PEI_SUBJECT_ROOT,NFTBAN_PRO_TOKEN_FILE,NFTBAN_PRO_SERVER_ID_FILE,NFTBAN_PRO_CONSENT_FILE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# meta:ta.id="pro_enroll_idempotent_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="pro"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="true"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUBJ="${PEI_SUBJECT_ROOT:-$(cd "$HERE/.." && pwd)}"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
[[ $EUID -eq 0 ]] || { echo "SKIP: needs root (root-owned stored token and consent record)"; exit 0; }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
chmod 755 "$W"; mkdir -p "$W/bin" "$W/etc" "$W/pro/license" "$W/run" "$W/rec"
chmod 755 "$W/etc"
cat > "$W/bin/curl" <<'STUB'
#!/usr/bin/env bash
u=""; o=""; prev=""; m=GET; body=no
for a in "$@"; do
    [[ "$a" == http://* || "$a" == https://* ]] && u="$a"
    [[ "$prev" == "-o" ]] && o="$a"
    [[ "$prev" == "-X" ]] && m="$a"
    [[ "$a" == -d || "$a" == --data* ]] && body=yes
    prev="$a"
done
printf '%s %s body=%s\n' "$m" "$u" "$body" >> "$REC/curl.log"
[[ -n "$o" && "$o" != /dev/null ]] && printf '{"status":"active","plan":"t","expires_at":"2099-01-01"}' > "$o"
printf 200
STUB
cat > "$W/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$REC/systemctl.log"
exit 0
STUB
chmod 755 "$W/bin/curl" "$W/bin/systemctl"

TOK="F2-SENTINEL-PRO-TOKEN-NOT-A-SECRET-0000"
printf '%s' "$TOK" > "$W/etc/pro.token"; chmod 0640 "$W/etc/pro.token"
printf 'f2f2f2f2f2f2f2f2-5e5e5e5e\n' > "$W/etc/server_id"; chmod 0640 "$W/etc/server_id"

# enroll [env...]: REAL enroll, stdin closed (a prompt reads nothing and stops)
enroll() {
    env -i PATH="$W/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$W" REC="$W/rec" NFTBAN_CONFIG_DIR="$W/etc" \
        NFTBAN_LIB_DIR="$SUBJ" NFTBAN_PRO_DATA_DIR="$W/pro" NFTBAN_PRO_TOKEN_FILE="$W/etc/pro.token" \
        NFTBAN_PRO_SERVER_ID_FILE="$W/etc/server_id" NFTBAN_RUN_DIR="$W/run" \
        NFTBAN_PRO_CONSENT_FILE="$W/etc/pro.consent" NFTBAN_PRO_STATUS_URL="https://pro.example.invalid/api/v1/enroll/status" \
        "$@" bash -c 'source "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1
                      source "$NFTBAN_LIB_DIR/cli/cmd_pro.sh" >/dev/null 2>&1
                      set +e +o pipefail
                      nftban_pro_cmd_enroll; echo "rc=$?"' </dev/null 2>&1
}
state() { echo "$(sha256sum < "$W/etc/pro.token") $(stat -c %i "$W/etc/pro.token") $(sha256sum < "$W/etc/server_id")"; }
S0=$(state)

echo "=== pro_enroll_idempotent_v1241 ==="
for run in 1 2; do
    : > "$W/rec/curl.log"
    out=$(enroll)
    calls=$(cat "$W/rec/curl.log")
    want="GET https://pro.example.invalid/api/v1/enroll/status?server_id=f2f2f2f2f2f2f2f2-5e5e5e5e body=no"
    if grep -qx "rc=0" <<<"$out" && [[ "$(state)" == "$S0" ]]; then
        ok "E$run re-enroll: rc 0; token file (sha, inode) and server_id unchanged"
    else
        no "E$run state/rc: $(grep -E 'rc=|ERROR|Token' <<<"$out" | tr '\n' '|') changed=$([[ "$(state)" == "$S0" ]] && echo no || echo yes)"
    fi
    [[ "$calls" == "$want" ]] && ok "E$run exactly one GET enroll/status with the same server_id, no body" \
        || no "E$run portal calls: $(tr '\n' '|' <<<"$calls")"
    grep -qx "consent=on" "$W/etc/pro.consent" 2>/dev/null && ok "E$run consent=on recorded" \
        || no "E$run consent: $(tr '\n' ' ' < "$W/etc/pro.consent" 2>/dev/null || echo none)"
done

echo "--- E3 an explicit new token still replaces the stored one ---"
NEW="F2-SENTINEL-PRO-TOKEN-NEW-NOT-A-SECRET-1111"
out=$(enroll NFTBAN_PRO_TOKEN="$NEW")
[[ "$(cat "$W/etc/pro.token")" == "$NEW" ]] && grep -qx "rc=0" <<<"$out" \
    && ok "E3 NFTBAN_PRO_TOKEN replaces the stored token" || no "E3: $(grep -E 'rc=|ERROR' <<<"$out" | tr '\n' '|')"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
