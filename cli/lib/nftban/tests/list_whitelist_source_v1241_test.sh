#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 UX-L1 U1 - `nftban list whitelist` shows the whitelist.d source
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="list_whitelist_source_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-20"
# meta:description="v1.241 UX-L1 U1 (UX-WHITELIST-LIST-NO-TIER-SOURCE-COLUMN). Sources the REAL cli/cmd_list.sh with a stub nft (in-memory fixture, documentation addresses only, no traffic or firewall change) and a sandbox NFTBAN_CONFIG_DIR/whitelist.d. S1: the text table has a Source column; each live whitelist element shows its whitelist.d file stem (00-system, 99-manual, 00-session; a /32 line matches the bare element). S2: an element in no file shows 'unmatched' and the footnote says runtime-only or merged range, with the count. S3: --json adds 'source' to whitelist entries (null for ban entries), the existing fields unchanged. S4: an unreadable whitelist.d gives 'unknown', never a file and never 'unmatched'. Set PRP_SUBJECT_ROOT to an older tree: S1-S4 FAIL there."
# meta:inventory.files="cli/lib/nftban/cli/cmd_list.sh"
# meta:inventory.binaries="bash,jq,mktemp"
# meta:inventory.env_vars="PRP_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="list_whitelist_source_v1241_test"
# meta:ta.owner="whitelist"
# meta:ta.module="whitelist"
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
IFS=$'\n\t'
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
ROOT="${PRP_SUBJECT_ROOT:-$REPO}"
LIB="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

echo "=== v1.241 U1: whitelist list Source column ==="
[[ -f "$LIB/cli/cmd_list.sh" ]] || { echo "  NOT_EXECUTED: subject missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }
command -v jq >/dev/null 2>&1 || { echo "  NOT_EXECUTED: jq missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }

SB="$(mktemp -d)"
trap 'chmod -R u+rwx "$SB" 2>/dev/null; rm -rf "$SB"' EXIT
mkdir -p "$SB/bin" "$SB/etc/whitelist.d"
cat > "$SB/bin/nft" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    "list set ip nftban whitelist_ipv4") echo "elements = { 192.0.2.1, 198.51.100.7,
		     203.0.113.9 }" ;;
    "list set ip6 nftban whitelist_ipv6") echo "elements = { 2001:db8::5 }" ;;
    *) exit 1 ;;
esac
exit 0
EOF
chmod 0755 "$SB/bin/nft"
printf '# host\n192.0.2.1 # system ip\n' > "$SB/etc/whitelist.d/00-system.conf"
printf '198.51.100.7/32 # operator\n' > "$SB/etc/whitelist.d/99-manual.conf"
printf '2001:DB8::5 # EXPIRES_AT=2099-01-01T00:00:00Z\n' > "$SB/etc/whitelist.d/00-session.conf"

run(){ # <args...>: nftban_cmd_list output (stdout)
    env -i PATH="$SB/bin:/usr/bin:/bin" LIB="$LIB" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" bash -c '
        # shellcheck source=/dev/null
        source "$LIB/cli/cmd_list.sh"
        set +e +u; trap - ERR
        nftban_cmd_list "$@"
    ' _ "$@" 2>/dev/null || true
}
row(){ grep -E "^  \S+ $1 " <<<"$2" | tr -s ' ' || true; }

t="$(run whitelist)"
r1="$(row '192\.0\.2\.1' "$t")"; r2="$(row '198\.51\.100\.7' "$t")"; r3="$(row '2001:db8::5' "$t")"
[[ "$t" == *"Source"* && "$r1" == *" 00-system "* && "$r2" == *" 99-manual "* && "$r3" == *" 00-session "* ]] \
    && ok "S1 Source column: 00-system, 99-manual (/32 line), 00-session (case-insensitive v6)" || no "S1" "$r1 | $r2 | $r3"
r4="$(row '203\.0\.113\.9' "$t")"
[[ "$r4" == *" unmatched "* && "$t" == *"unmatched (1): no whitelist.d line has this exact entry: a runtime-only"* ]] \
    && ok "S2 element in no file: 'unmatched' + footnote (runtime-only or merged range)" || no "S2" "$r4"

js="$(run whitelist --json)"
if jq -e '
    (.ips[] | select(.ip == "192.0.2.1") | .source == "00-system" and .set == "whitelist")
    and (.ips[] | select(.ip == "203.0.113.9") | .source == "unmatched")
    and (.ips[] | select(.ip == "2001:db8::5") | .source == "00-session" and .version == "ipv6")' <<<"$js" >/dev/null 2>&1; then
    ok "S3 --json: additive 'source' per whitelist entry, existing fields unchanged"
else
    no "S3 --json" "$js"
fi

chmod 000 "$SB/etc/whitelist.d"
t="$(run whitelist)"
r1="$(row '192\.0\.2\.1' "$t")"
[[ "$r1" == *" unknown "* && "$r1" != *"00-system"* && "$r1" != *unmatched* && "$t" == *"unknown: whitelist.d"* ]] \
    && ok "S4 unreadable whitelist.d: 'unknown', not a file and not 'unmatched'" || no "S4" "$r1"
chmod 0755 "$SB/etc/whitelist.d"

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
