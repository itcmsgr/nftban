#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239 health: feeds enforced but the kernel blacklist set is empty
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_feed_kernel_parity_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="v1.239 BUG-HEALTH-NO-FEED-KERNEL-PARITY-CHECK-EMPTY-FEED-SET-INVISIBLE (srv3 2026-11-28: feeds enforced, kernel blacklist sets flushed, health said OK). Drives the REAL nftban_health_check_modules with a sandbox NFTBAN_LIB_DIR (empty core module files, stubbed nftban-core: feeds effective = 2 feeds enforced) and a stubbed nft on PATH, counting through the REAL lib/nft_schema.sh nftban_nft_count_set_elements. Arms: (A) both kernel sets have 0 elements -> CRITICAL (3) with 'Feeds are enabled but the kernel blacklist set is empty' and 'Next: nftban sync'; (B) nft cannot read the sets -> WARNING (1) with UNKNOWN, never OK; (C) blacklist_ipv4 has elements -> OK (0), no feed issue. Sandbox only; no real nft, no firewall change; reserved documentation IPs."
# meta:input="None (repo source read-only; temp dirs)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,jq"
# meta:inventory.files="cli/lib/nftban/core/nftban_health_checks_modules.sh,cli/lib/nftban/lib/nft_schema.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFT_STUB_MODE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_feed_kernel_parity_v1239_test"
# meta:ta.owner="core"
# meta:ta.module="health"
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
REPO_LIB="$(cd "$TEST_DIR/.." && pwd)"
HMOD="$REPO_LIB/core/nftban_health_checks_modules.sh"
SCHEMA="$REPO_LIB/lib/nft_schema.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/lib/core" "$W/lib/bin" "$W/bin"
# The modules check sources these by name; empty files load cleanly (not under test here).
for m in nftban_output.sh nftban_report_port.sh nftban_report_module.sh nftban_report_fhs.sh \
         nftban_geoip_go.sh nftban_health.sh nftban_login_alert.sh nftban_mail.sh; do
    : > "$W/lib/core/$m"
done
cat > "$W/lib/bin/nftban-core" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "feeds effective"*) echo '{"master":true,"state":"CONSISTENT","enforced":["spamhaus_drop","tor_exits"],"reasons":[],"texts":[]'"${CORE_STUB_KERNEL:-}"'}' ;;
  "feeds status --json") echo '{"attention":[]}' ;;
  *) exit 1 ;;
esac
EOF
# nft stub: the JSON shape measured on lab2 (nft 1.0.9): an empty set has no "elem" key.
cat > "$W/bin/nft" <<'EOF'
#!/usr/bin/env bash
fam="$4" set="$6"
case "${NFT_STUB_MODE:-}" in
  deny) echo "Error: Operation not permitted" >&2; exit 1 ;;
  empty) elem="" ;;
  full) if [[ "$set" == blacklist_ipv4 ]]; then
            elem=', "elem": ["192.0.2.1", {"prefix": {"addr": "198.51.100.0", "len": 24}}]'
        else elem=""; fi ;;
  *) exit 1 ;;
esac
printf '{"nftables": [{"metainfo": {"version": "1.0.9", "json_schema_version": 1}}, {"set": {"family": "%s", "name": "%s", "table": "nftban", "type": "x", "handle": 1, "flags": ["interval", "timeout"]%s}}]}\n' "$fam" "$set" "$elem"
EOF
chmod 755 "$W/lib/bin/nftban-core" "$W/bin/nft"

# Prints "<rc>|<NFTBAN_HEALTH_ISSUES[modules]>" for one nft mode.
check(){
    NFT_STUB_MODE="$1" PATH="$W/bin:$PATH" NFTBAN_LIB_DIR="$W/lib" SCHEMA="$SCHEMA" HMOD="$HMOD" bash -c '
set -Eeuo pipefail
declare -A NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES
declare -a NFTBAN_HEALTH_WARNINGS=() NFTBAN_HEALTH_ERRORS=()
readonly HEALTH_OK=0 HEALTH_WARNING=1 HEALTH_ERROR=2 HEALTH_CRITICAL=3
source "$SCHEMA"
source "$HMOD"
rc=0; nftban_health_check_modules || rc=$?
printf "%s|%s\n" "$rc" "${NFTBAN_HEALTH_ISSUES[modules]:-}"' 2>&1
}

echo "=== A: feeds enforced, kernel blacklist sets empty (srv3) ==="
out=$(check empty)
[[ "${out%%|*}" == 3 ]] && ok "status CRITICAL (3)" || no "status CRITICAL" "$out"
[[ "$out" == *"Feeds are enabled but the kernel blacklist set is empty"* && "$out" == *"Next: nftban sync"* ]] \
  && ok "says the set is empty and gives one next command" || no "empty-set text" "$out"

echo "=== B: kernel unreadable ==="
out=$(check deny)
[[ "${out%%|*}" == 1 && "$out" == *"UNKNOWN"*"NOT confirmed"* ]] && ok "UNKNOWN -> WARNING (1), never OK" || no "unreadable kernel" "$out"

echo "=== C: kernel set populated ==="
out=$(check full)
[[ "$out" == "0|" ]] && ok "OK (0), no feed issue" || no "populated set" "$out"

echo "=== D: v1.242 the set is not empty, but the stored feed entries are not in it ==="
export CORE_STUB_KERNEL=',"kernel":{"v4":{"stored":15071,"loaded":0},"v6":{"stored":0,"loaded":0}}'
out=$(check full)
[[ "$out" == "3|"*"only 0 of 15071 stored IPv4 feed entries are in the kernel"*"Next: nftban sync"* ]] \
  && ok "country ranges in the set do not hide missing feeds: CRITICAL (3)" || no "missing feeds hidden" "$out"
export CORE_STUB_KERNEL=',"kernel":{"v4":{"stored":15071,"loaded":15071},"v6":{"stored":40,"loaded":0}}'
out=$(check full)
[[ "$out" == "3|"*"only 0 of 40 stored IPv6 feed entries"* ]] && ok "empty IPv6 feed set is seen" || no "IPv6" "$out"
export CORE_STUB_KERNEL=',"kernel":{"v4":{"stored":15071,"loaded":15071},"v6":{"stored":40,"loaded":40}}'
out=$(check full)
[[ "$out" == "0|" ]] && ok "all entries present: OK (0)" || no "false alarm" "$out"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
