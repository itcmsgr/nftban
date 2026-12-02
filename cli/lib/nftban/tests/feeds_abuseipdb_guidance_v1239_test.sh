#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239 AbuseIPDB operator guidance in the CLI (owner 2026-11-29, §1.1c / §1.7)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="feeds_abuseipdb_guidance_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="v1.239 (owner 2026-11-29, V1239 TODO 1.1c and 1.7 CLI hints). CLI wording only. setup ends with an outcome block built from the one status reader (active only when enforced: accepted N of N, applied at, downloads left, next automatic refresh, No action needed); the enable prompt says it downloads the list and applies it to the firewall; disable says the API key is still saved and how to remove it; key set over a saved key says it replaced it and suggests test; key remove refuses while the feed is enabled (before anything is deleted, also with --yes) and after a deletion prints only API key removed from this server; feeds list shows the AbuseIPDB key state and the setup command when not selected and no (deferred) label (next allowed request and scheduled instead); abuseipdb update after a documented core deferral with a current list says not due yet with exit 0, any other error keeps the core text and exit status. The key is never printed. Behavioural, stubbed (fake nftban-core prints recorded JSON and messages); no network, no firewall change; the key is a test fixture."
# meta:input="None (repo source read-only; temp dirs)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,grep,awk,jq"
# meta:inventory.files="cli/lib/nftban/cli/cmd_feeds.sh"
# meta:inventory.binaries="bash,grep,awk,jq"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="feeds_abuseipdb_guidance_v1239_test"
# meta:ta.owner="core"
# meta:ta.module="feeds"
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
IFS=$'\n\t'
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

CMD_FEEDS="$REPO_ROOT/cli/lib/nftban/cli/cmd_feeds.sh"
[[ -f "$CMD_FEEDS" ]] || { echo "missing: $CMD_FEEDS"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "jq required"; exit 1; }

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/lib/bin"
KEY="fixturekey$(printf 'q%.0s' {1..24})"   # test fixture, not a credential

# fake nftban-core: argv log; key status from $W/kst; status JSON from $W/status.json;
# `feeds update` behaviour from $W/update_mode (ok | deferred | failed)
cat > "$W/lib/bin/nftban-core" <<'CORE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$W_LOG/argv"
case "$*" in
    "feeds abuseipdb-key status") echo "API key file: /etc/nftban/abuseipdb.key: $(cat "$W_LOG/kst")" ;;
    "feeds abuseipdb-key set") cat > "$W_LOG/stdin"; echo "API key stored in /etc/nftban/abuseipdb.key (root:root 0600; not shown). Check it with: nftban feeds abuseipdb test" ;;
    "feeds abuseipdb-key remove") echo "API key removed (/etc/nftban/abuseipdb.key). If the AbuseIPDB feed stays enabled, its next refresh fails and status shows it." ;;
    "feeds abuseipdb-test") echo "AbuseIPDB key test"; echo "  Result:  key accepted (HTTP 200)" ;;
    "feeds status --feed abuseipdb --json"|"feeds status --json") cat "$W_LOG/status.json" ;;
    "feeds update ABUSEIPDB")
        case "$(cat "$W_LOG/update_mode")" in
            ok) echo "  ✅ Downloaded: 10000 IPs/CIDRs" ;;
            deferred)
                echo "  ⏸️  Deferred: next permitted request 2026-11-29 16:00 UTC (in 5h59m)"
                echo "Error: ABUSEIPDB not refreshed: request deferred (see: nftban-core feeds status)" >&2
                exit 1 ;;
            failed)
                echo "Error: download failed for ABUSEIPDB (snapshot kept, last successful refresh unchanged)" >&2
                exit 1 ;;
        esac ;;
esac
exit 0
CORE
chmod 0755 "$W/lib/bin/nftban-core"
export W_LOG="$W"

ENFORCED='{"generated_at":"2026-11-29T10:02:00Z","master":true,"feeds":[{"feed":"abuseipdb","enabled":true,"state":"fresh","state_text":"fresh","last_success_at":"2026-11-29T10:00:30Z","credential":"ok","provider":{"requested_confidence_minimum":90,"requested_limit":10000,"received":10000,"accepted":9998,"rejected":2,"min_score":90,"max_score":100,"quota_known":true,"quota_limit":5,"quota_remaining":4},"last_attempt":{"at":"2026-11-29T10:00:30Z","ok":true},"next_permitted_retry":"2026-11-29T16:00:30Z","next_update_at":"2026-11-30T03:20:00Z","next_update_text":"2026-11-30 03:20 + up to 15 min (host time; daily feeds timer)","enforcement":"enforced","enforcement_text":"included in the last successful full sync (2026-11-29 10:01 UTC)"}],"last_full_sync":{"at":"2026-11-29T10:01:10Z","ok":true,"last_ok_at":"2026-11-29T10:01:10Z","recorded":true}}'
PENDING=$(jq -c '.feeds[0].enforcement="pending_sync" | .feeds[0].enforcement_text="selected by the feed authority; not yet included in a successful full sync (last successful: never)"' <<<"$ENFORCED")
FAILED_BACKOFF=$(jq -c '.feeds[0].last_attempt.ok=false' <<<"$ENFORCED")
NOTSEL='{"feeds":[{"feed":"abuseipdb","enabled":false,"state":"disabled","credential":"absent","last_success_at":null}]}'

fns=$(awk '/^_NFTBAN_ABUSEIPDB_FEED=/ {print} /^_NFTBAN_ABUSEIPDB_SETTABLE=/ {print}
           /^(_nftban_abuseipdb_[a-z_]+|nftban_feeds_abuseipdb)\(\) \{/ {f=1} f {print} f && /^\}/ {f=0}' "$CMD_FEEDS")
# run <kst> <status-json> <update_mode> <feed ENABLED> <enable rc> args... -> combined output; rc kept
run(){
    printf '%s' "$1" > "$W/kst"; printf '%s' "$2" > "$W/status.json"; printf '%s' "$3" > "$W/update_mode"
    local en="$4" erc="$5"; shift 5
    : > "$W/argv"; rm -f "$W/stdin" "$W/calls"
    FEN="$en" ERC="$erc" NFTBAN_CORE_BIN="$W/lib/bin/nftban-core" bash -c '
        nftban_feeds_get_property(){ [[ "$2" == ENABLED ]] && echo "$FEN" || echo "v-$1-$2"; }
        nftban_feeds_enable_json(){ echo "ENABLE $*" >> "$W_LOG/calls"; echo "TCP Input: 1017"; return "$ERC"; }
        nftban_feeds_disable_json(){ echo "DISABLE $*" >> "$W_LOG/calls"; }
        eval "$1"; shift; nftban_feeds_abuseipdb "$@"' _ "$fns" "$@" 2>&1
}
nokey(){ grep -qF "$KEY" <<<"$1" && no "$2: the key was printed" || ok "$2: the key is never printed"; }

echo "=== 1. setup ends with an outcome block (status reader only) ==="
rc=0; out=$(printf '%s\n' "$KEY" | run absent "$ENFORCED" ok false 0 setup --yes) || rc=$?
[[ $rc -eq 0 && "$out" == *"✓ AbuseIPDB is active on this server."* ]] && ok "setup says the feed is active (enforced)" || no "active line" "rc=$rc"
[[ "$out" == *"Accepted:               9998 of 10000 addresses in this download"* ]] && ok "accepted N of N (this download)" || no "accepted line"
[[ "$out" == *"Applied at:             2026-11-29 10:01 UTC"* ]] && ok "applied at = last successful full sync" || no "applied at line"
[[ "$out" == *"Downloads left:         4 of 5"* ]] && ok "downloads left from the provider quota" || no "quota line"
[[ "$out" == *"Next automatic refresh: 2026-11-30 03:20 + up to 15 min"* ]] && ok "next automatic refresh" || no "next refresh line"
[[ "${out##*$'\n'}" == "No action needed. To check this feed later: nftban feeds abuseipdb status" ]] && ok "ends with No action needed + the status command" || no "last line" "${out##*$'\n'}"
nokey "$out" "setup"
rc=0; out=$(printf '%s\n' "$KEY" | run absent "$PENDING" ok false 0 setup --yes) || rc=$?
[[ "$out" != *"✓ AbuseIPDB is active"* && "$out" == *"AbuseIPDB is enabled but not active yet: selected by the feed authority"* ]] \
    && ok "not enforced yet: no ✓, says why and what to run" || no "pending outcome" "$out"
rc=0; out=$(printf '%s\n' "$KEY" | run absent "$ENFORCED" ok false 1 setup --yes) || rc=$?
[[ $rc -eq 1 && "$out" != *"✓"* && "$out" == *"Enabling AbuseIPDB did not complete. Check it: nftban feeds abuseipdb status"* ]] \
    && ok "enable failed: rc kept, no ✓, next command" || no "enable failed" "rc=$rc"

echo "=== 2. enable prompt ==="
rc=0; out=$(run ok "$ENFORCED" ok false 0 setup </dev/null) || rc=$?
[[ "$out" == *"Enable AbuseIPDB now? This downloads its IP list and applies it to this server's firewall."* ]] \
    && ok "enable prompt names the download and the firewall" || no "enable prompt" "$out"
[[ ! -s "$W/calls" ]] && ok "no terminal, no --yes: nothing enabled" || no "enabled without confirmation"

echo "=== 3. disable: the key is still saved ==="
rc=0; out=$(run ok "$ENFORCED" ok true 0 disable --yes </dev/null) || rc=$?
[[ $rc -eq 0 && "$out" == *"AbuseIPDB feed disabled. Your API key is still saved. To delete it from this server: nftban feeds abuseipdb key remove"* ]] \
    && ok "disable with a saved key says how to delete it" || no "disable ok" "rc=$rc"
rc=0; out=$(run absent "$ENFORCED" ok true 0 disable --yes </dev/null) || rc=$?
[[ $rc -eq 0 && "$out" == *"AbuseIPDB feed disabled."* && "$out" != *"still saved"* ]] && ok "disable without a key does not claim one is saved" || no "disable absent" "$out"

echo "=== 4. key set over a saved key ==="
rc=0; out=$(printf '%s\n' "$KEY" | run ok "$ENFORCED" ok true 0 key set) || rc=$?
[[ $rc -eq 0 && "$out" == *"Replaced the saved API key"* && "$out" == *"nftban feeds abuseipdb test"* ]] && ok "says replaced and suggests test" || no "replace" "rc=$rc $out"
grep -qF "$KEY" "$W/stdin" && ok "the key reaches nftban-core on stdin" || no "key not on stdin"
grep -qF "$KEY" "$W/argv" && no "key in argv" || ok "the key never appears in argv"
nokey "$out" "key set (replace)"
rc=0; out=$(printf '%s\n' "$KEY" | run absent "$ENFORCED" ok true 0 key set) || rc=$?
[[ $rc -eq 0 && "$out" != *"Replaced"* && "$out" == *"API key stored"* ]] && ok "first key: no 'replaced'" || no "first key" "$out"
nokey "$out" "key set (first)"

echo "=== 5. key remove ==="
rc=0; out=$(run ok "$ENFORCED" ok true 0 key remove --yes </dev/null) || rc=$?
[[ $rc -ne 0 && "$out" == *"Disable the feed first: nftban feeds abuseipdb disable"* ]] && ok "feed enabled: refused with the disable command (also with --yes)" || no "remove refused" "rc=$rc $out"
grep -qF "abuseipdb-key remove" "$W/argv" && no "the key was deleted while the feed is enabled" || ok "nothing deleted while the feed is enabled"
rc=0; out=$(run ok "$ENFORCED" ok false 0 key remove --yes </dev/null) || rc=$?
[[ $rc -eq 0 && "$out" == "API key removed from this server." ]] && ok "after deletion only: API key removed from this server." || no "remove output" "rc=$rc out=$out"
grep -qF "feeds abuseipdb-key remove" "$W/argv" && ok "deletion delegated to nftban-core" || no "remove not delegated"

echo "=== 6. feeds list: ABUSEIPDB row hint; no '(deferred)' on a fresh feed ==="
lfns=$(awk '/^(nftban_feeds_list|_nftban_feeds_status_json|_nftban_feeds_refresh_short)\(\) \{/ {f=1} f {print} f && /^\}/ {f=0}' "$CMD_FEEDS")
listrun(){  # <status json> <abuseipdb ENABLED>
    printf '%s' "$1" > "$W/status.json"; : > "$W/argv"
    AEN="$2" NFTBAN_LIB_DIR="$W/lib" NFTBAN_DATA_DIR="$W/data" bash -c '
        nftban_feeds_get_stats(){ echo "1 selected"; }
        _nftban_feeds_master_effective(){ echo "on"; }
        nftban_feeds_get_categories(){ echo protection; }
        nftban_feeds_get_by_category(){ echo ABUSEIPDB; }
        nftban_feeds_get_property(){ case "$2" in ENABLED) echo "$AEN";; INTERVAL) echo DAILY;; *) echo "";; esac; }
        eval "$1"; nftban_feeds_list' _ "$lfns" 2>&1
}
out=$(listrun "$NOTSEL" false)
_hint=$(grep -A3 -F 'ABUSEIPDB' <<<"$out")
[[ "$_hint" == *"API key: absent"* ]] && ok "not selected: key state on the row" || no "key state" "$out"
[[ "$_hint" == *"→ Ask your server administrator to run"* && "$_hint" == *"nftban feeds abuseipdb setup."* ]] && ok "not selected: the setup step for the administrator" || no "setup hint" "$_hint"
[[ "$out" != *"sudo"* ]] && ok "no sudo hint (owner wording 2026-11-30)" || no "sudo still shown"
out=$(listrun "$ENFORCED" true)
[[ "$out" != *"(deferred)"* ]] && ok "fresh feed not labelled (deferred)" || no "(deferred) shown"
[[ "$out" == *"last 11-29 10:00 · next allowed request 11-29 16:00"* && "$out" == *"scheduled 11-30 03:20 UTC"* ]] \
    && ok "next allowed request + scheduled shown" || no "next allowed/scheduled" "$out"
[[ "$out" != *"Ask your server administrator to run"* ]] && ok "selected: no setup hint" || no "hint on a selected feed"

echo "=== 7. update right after enable ==="
rc=0; out=$(run ok "$ENFORCED" deferred true 0 update) || rc=$?
[[ $rc -eq 0 && "$out" == *"AbuseIPDB: not due yet: next request after 2026-11-29 16:00 UTC; the current list stays in force."* && "$out" != *"Error:"* ]] \
    && ok "deferred with a current list: not due yet, rc 0" || no "deferred" "rc=$rc $out"
rc=0; out=$(run ok "$FAILED_BACKOFF" deferred true 0 update) || rc=$?
[[ $rc -eq 1 && "$out" == *"request deferred"* ]] && ok "deferred after a failed attempt: core text and rc kept" || no "deferred after failure" "rc=$rc"
rc=0; out=$(run ok "$ENFORCED" failed true 0 update) || rc=$?
[[ $rc -eq 1 && "$out" == *"Error: download failed for ABUSEIPDB"* ]] && ok "failed download: core text and rc kept" || no "failed" "rc=$rc"
rc=0; out=$(run ok "$ENFORCED" ok true 0 update) || rc=$?
[[ $rc -eq 0 && "$(cat "$W/argv")" == "feeds update ABUSEIPDB" ]] && ok "update delegates to the single-feed update" || no "update argv" "$(cat "$W/argv")"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
