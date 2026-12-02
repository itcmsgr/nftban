#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239: `nftban tunnel status` shows the last scan's failure and NXDOMAIN note
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="tunnel_status_scan_result_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="BUG-TUNNEL-STATUS-HIDES-SCAN-ERRORS-AND-SIGNAL-WARNINGS. _tunnel_cmd_status read only the last '|INFO|Scan complete' line, so the 'DNS log unavailable' ERROR and the 'NXDOMAIN signal unavailable' WARN written by the v1.239 scan fixes were invisible. Drives the REAL _tunnel_cmd_status (cli/cmd_tunnel.sh) with its helpers stubbed against fixture tunnel logs: a failure newer than a success shows FAILED + the reason + the next command; a success newer than a failure shows the plain time; the NXDOMAIN note of the same run is shown, an older one is not; --json is valid JSON with last_scan_ok / last_scan_error / nxdomain_signal_note. Sandbox only; no network, no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_tunnel.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,mktemp,grep,jq"
# meta:inventory.files="cli/lib/nftban/cli/cmd_tunnel.sh"
# meta:inventory.binaries="bash,awk,mktemp,grep,jq"
# meta:inventory.env_vars="NFTBAN_TUNNEL_LOG,NFTBAN_TUNNEL_ENABLED"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="tunnel_status_scan_result_v1239_test"
# meta:ta.owner="tunnel"
# meta:ta.module="tunnel-dns-parsers"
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
FN="$W/fn.sh"
# The function's JSON heredoc has a column-0 "}" too, so cut at the next section marker, not at the first "}".
awk '/^_tunnel_cmd_status\(\)/{f=1} f&&/^# =+$/{exit} f{print}' "$LIB/cli/cmd_tunnel.sh" > "$FN"
grep -q '^_tunnel_cmd_status()' "$FN" || { echo "FATAL: _tunnel_cmd_status not found"; exit 1; }

# run <log content file> [--json] -> output in $OUT
run(){ local logf="$1"; shift
    OUT=$(env -i PATH="/usr/bin:/bin" NFTBAN_TUNNEL_LOG="$logf" NFTBAN_TUNNEL_ENABLED=YES FN="$FN" bash -c '
        systemctl(){ return 3; }
        nftban_tunnel_detect_dns_source(){ TUNNEL_DNS_TYPE=dnsmasq; TUNNEL_DNS_LOG_PATH=/var/log/dnsmasq.log; return 0; }
        nftban_tunnel_state_dir(){ echo /nonexistent; }
        nftban_tunnel_load_scores(){ :; }
        source "$FN"; _tunnel_cmd_status "$@"' _ "$@" 2>&1); }

echo "=== A. a failed scan newer than a success is shown as FAILED ==="
cat > "$W/a.log" <<'EOF'
2026-11-30 10:00:00|INFO|Scan complete — 120 queries, 0 high
2026-11-30 10:05:00|ERROR|DNS log unavailable: /var/log/dnsmasq.log (not found)
EOF
run "$W/a.log"
[[ "$OUT" == *"FAILED at 2026-11-30 10:05:00: DNS log unavailable: /var/log/dnsmasq.log (not found)"* ]] && ok "FAILED + time + reason" || no "failure not shown" "$(grep -m1 'Last scan' <<<"$OUT")"
[[ "$OUT" == *"then run: nftban tunnel scan"* ]] && ok "next command named" || no "next command missing"
run "$W/a.log" --json
jq -e . >/dev/null 2>&1 <<<"$OUT" && ok "--json is valid JSON" || no "--json invalid" "$OUT"
[[ "$(jq -r '.last_scan_ok' <<<"$OUT" 2>/dev/null)" == "false" ]] && ok "last_scan_ok false" || no "last_scan_ok" "$(jq -c '{last_scan_ok,last_scan_error}' <<<"$OUT" 2>/dev/null)"
[[ "$(jq -r '.last_scan_error' <<<"$OUT" 2>/dev/null)" == "DNS log unavailable: /var/log/dnsmasq.log (not found)" ]] && ok "last_scan_error carries the reason" || no "last_scan_error"

echo "=== B. a success newer than a failure is a plain success ==="
cat > "$W/b.log" <<'EOF'
2026-11-30 10:05:00|ERROR|DNS log unavailable: /var/log/dnsmasq.log (not readable)
2026-11-30 10:10:00|INFO|Scan complete — 80 queries, 0 high
EOF
run "$W/b.log"
[[ "$OUT" == *"Last scan:"*"2026-11-30 10:10:00"* && "$OUT" != *"FAILED"* ]] && ok "plain last-scan time, no FAILED" || no "B" "$(grep -m1 'Last scan' <<<"$OUT")"
run "$W/b.log" --json
[[ "$(jq -r '.last_scan_ok, .last_scan_error' <<<"$OUT" 2>/dev/null | tr '\n' ' ')" == "true null " ]] && ok "json: ok true, error null" || no "json B" "$(jq -c '{last_scan_ok,last_scan_error}' <<<"$OUT" 2>/dev/null)"

echo "=== C. the NXDOMAIN note of the SAME run is shown; an older one is not ==="
cat > "$W/c.log" <<'EOF'
2026-11-30 09:00:00|WARN|NXDOMAIN signal unavailable for bind logs: old note (queries scored as NOERROR)
2026-11-30 09:00:00|INFO|Scan complete — 10 queries, 0 high
2026-11-30 10:20:00|WARN|NXDOMAIN signal unavailable for bind logs: the query log has no response code (queries scored as NOERROR)
2026-11-30 10:20:00|INFO|Scan complete — 90 queries, 0 high
EOF
run "$W/c.log"
[[ "$OUT" == *"Note:"*"the query log has no response code"* && "$OUT" != *"old note"* ]] && ok "same-run note shown, older note not" || no "C" "$(grep -m1 'Note' <<<"$OUT")"
cat > "$W/c2.log" <<'EOF'
2026-11-30 09:00:00|WARN|NXDOMAIN signal unavailable for bind logs: old note (queries scored as NOERROR)
2026-11-30 10:20:00|INFO|Scan complete — 90 queries, 0 high
EOF
run "$W/c2.log" --json
[[ "$(jq -r '.nxdomain_signal_note' <<<"$OUT" 2>/dev/null)" == "null" ]] && ok "json: no note from an older run" || no "json C2" "$(jq -c '.nxdomain_signal_note' <<<"$OUT" 2>/dev/null)"

echo "=== D. a quote in a message keeps the JSON valid ==="
printf '%s\n' '2026-11-30 11:00:00|ERROR|DNS log unavailable: /var/log/"odd".log (not found)' > "$W/d.log"
run "$W/d.log" --json
jq -e . >/dev/null 2>&1 <<<"$OUT" && ok "valid JSON with a quote in the reason" || no "json D invalid" "$OUT"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
