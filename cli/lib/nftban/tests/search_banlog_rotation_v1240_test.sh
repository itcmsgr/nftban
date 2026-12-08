#!/usr/bin/env bash
# =============================================================================
# NFTBan - history readers see the rotation set the host has (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="search_banlog_rotation_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="BUG-SEARCH-MISSES-DATE-NAMED-ROTATED-BANS-LOG: nftban search read only bans.log.1 + bans.log, so on a dateext host (bans.log-YYYYMMDD, EL default; install/config/nftban.logrotate sets neither dateext nor nodateext) it found no ban older than the last rotation, and portscan stats read no previous rotation there. Fixtures of both naming styles, plain and .gz: R1 file order (numbered: higher N older; dated: earlier date older; dashed dateformat; foreign names ignored; bound). R2/R3 _search_banlog_last finds a permanent ban only in the oldest compressed copy, keeps time order (an UNBANNED in a newer copy cancels an older BANNED; a newer BANNED wins), for dated and numbered hosts. R4 the search text view shows the ban time from the dated .gz copy. R5 portscan stats reads bans.log-YYYYMMDD as the previous rotation. R6 (v1.240 mail-auth cap) a timed ban whose newest ledger line is the mail-auth 24 h ban shows a Reason line naming it and stating it covers all ports; another timed ban gets no such line. Temp files only, reserved documentation IPs, no traffic or firewall change."
#
# meta:inventory.files="search_banlog_rotation_v1240_test.sh"
# meta:inventory.binaries="bash,jq,gzip"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_LOG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="search_banlog_rotation_v1240_test"
# meta:ta.owner="cli"
# meta:ta.module="search"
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
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NFTBAN_LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"; export NFTBAN_LIB_DIR
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
NFTBAN_CONFIG_DIR="$tmp/etc"; export NFTBAN_CONFIG_DIR; mkdir -p "$NFTBAN_CONFIG_DIR"
NFTBAN_LOG_DIR="$tmp/log"; export NFTBAN_LOG_DIR; mkdir -p "$NFTBAN_LOG_DIR"
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
command -v jq >/dev/null 2>&1 || fail "jq is required"
command -v gzip >/dev/null 2>&1 || fail "gzip is required"

# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/cli/cmd_search.sh"
set +e +u; trap - ERR

now=$(date +%s)
# line <seconds ago> <source> <ip> <status> <timeout>  (internal/banlog format, 10 fields)
line() { printf '%s|%s|%s|UNK|%s|r|id|%s|manual\n' "$(date -d "@$(( now - $1 ))" '+%Y-%m-%d|%H:%M:%S')" "$2" "$3" "$4" "$5"; }
D200=$((200 * 86400)); D100=$((100 * 86400)); D20=$((20 * 86400))

# The same history in three rotated copies + the live log, oldest first:
#   oldest (.gz): 192.0.2.21 permanent ban (only record), 192.0.2.22 BANNED, 192.0.2.23 BANNED
#   middle (.gz): 192.0.2.22 UNBANNED (cancels), 192.0.2.23 BANNED again (the one to report)
#   newest plain: 192.0.2.24 permanent ban
#   live:         198.51.100.9 unrelated
write_set() { # <dir> <oldest name> <middle name> <newest name>
    local d="$1"
    mkdir -p "$d"
    { line "$D200" manual 192.0.2.21 BANNED 0; line "$D200" manual 192.0.2.22 BANNED 0
      line "$D200" login 192.0.2.23 BANNED 0; } | gzip -c > "$d/$2"
    { line "$D100" manual 192.0.2.22 UNBANNED 0; line "$D100" portscan 192.0.2.23 BANNED 0; } | gzip -c > "$d/$3"
    line "$D20" manual 192.0.2.24 BANNED 0 > "$d/$4"
    line 60 login 198.51.100.9 BANNED 3600 > "$d/bans.log"
}
DATED="$tmp/dated"; write_set "$DATED" bans.log-20260519.gz bans.log-20260828.gz bans.log-20261116
NUMB="$tmp/numbered"; write_set "$NUMB" bans.log.3.gz bans.log.2.gz bans.log.1

# --- R2/R3: _search_banlog_last across the rotation set ----------------------------------
check_set() { # <label> <dir>
    local label="$1" d="$2" r want
    NFTBAN_LOG_DIR="$d"
    r=$(_search_banlog_last 192.0.2.21)
    want="$(date -d "@$(( now - D200 ))" '+%Y-%m-%d %H:%M:%S')|0|manual"
    [[ "$r" == "$want" ]] || fail "$label: ban only in the oldest .gz copy: got '$r' want '$want'"
    r=$(_search_banlog_last 192.0.2.22)
    [[ -z "$r" ]] || fail "$label: UNBANNED in a newer copy must cancel the older ban: '$r'"
    r=$(_search_banlog_last 192.0.2.23)
    want="$(date -d "@$(( now - D100 ))" '+%Y-%m-%d %H:%M:%S')|0|portscan"
    [[ "$r" == "$want" ]] || fail "$label: the newer ban wins: got '$r' want '$want'"
    r=$(_search_banlog_last 192.0.2.24)
    [[ "${r##*|}" == "manual" ]] || fail "$label: ban in the newest plain copy: '$r'"
    r=$(_search_banlog_last 198.51.100.9)
    [[ "${r#*|}" == "3600|login" ]] || fail "$label: ban in the live log: '$r'"
    r=$(_search_banlog_last 203.0.113.99)
    [[ -z "$r" ]] || fail "$label: an address with no record: '$r'"
}
check_set "R2 dated (dateext)" "$DATED"
pass "R2 dateext host: bans in bans.log-YYYYMMDD(.gz) found, time order kept"
check_set "R3 numbered" "$NUMB"
pass "R3 numbered host: bans in bans.log.N(.gz) found, time order kept"

# --- R1: rotated file order and bound -----------------------------------------------------
declare -F nftban_banlog_rotated_files >/dev/null || fail "nftban_banlog_rotated_files not defined (lib/cmd_common.sh)"
got=$(nftban_banlog_rotated_files "$DATED/bans.log" | sed "s|$DATED/||" | tr '\n' ' ')
[[ "$got" == "bans.log-20260519.gz bans.log-20260828.gz bans.log-20261116 " ]] || fail "R1 dated order: '$got'"
got=$(nftban_banlog_rotated_files "$NUMB/bans.log" | sed "s|$NUMB/||" | tr '\n' ' ')
[[ "$got" == "bans.log.3.gz bans.log.2.gz bans.log.1 " ]] || fail "R1 numbered order: '$got'"
M="$tmp/misc"; mkdir -p "$M"
for n in bans.log bans.log-2026-11-01 bans.log-2026-10-01.gz bans.log.10.gz bans.log.9.gz bans.log.lock bans.log.bak bans.log-old; do : > "$M/$n"; done
got=$(nftban_banlog_rotated_files "$M/bans.log" | sed "s|$M/||" | tr '\n' ' ')
[[ "$got" == "bans.log.10.gz bans.log.9.gz bans.log-2026-10-01.gz bans.log-2026-11-01 " ]] || fail "R1 mixed/dashed/foreign: '$got'"
got=$(nftban_banlog_rotated_files "$DATED/bans.log" 2 | sed "s|$DATED/||" | tr '\n' ' ')
[[ "$got" == "bans.log-20260828.gz bans.log-20261116 " ]] || fail "R1 bound keeps the newest: '$got'"
got=$(nftban_banlog_rotated_files "$tmp/none/bans.log")
[[ -z "$got" ]] || fail "R1 no rotated copies -> nothing: '$got'"
pass "R1 rotated copies listed oldest first (numbered, dated, dashed, mixed), foreign names ignored, bounded"

# --- R4: the text view on a dateext host shows the ban time from the .gz copy -------------
mkdir -p "$tmp/bin"
cat > "$tmp/bin/nft" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    "-j list set ip nftban blacklist_manual_ipv4")
        echo '{"nftables": [{"metainfo": {"version": "1.0.9", "release_name": "Old Doc Yak #3", "json_schema_version": 1}}, {"set": {"family": "ip", "name": "blacklist_manual_ipv4", "table": "nftban", "type": "ipv4_addr", "handle": 1, "flags": ["timeout"], "elem": ["192.0.2.21"]}}]}' ;;
esac
exit 0
STUB
chmod 755 "$tmp/bin/nft"; PATH="$tmp/bin:$PATH"; export PATH
NFTBAN_LOG_DIR="$DATED"
out=$(_display_results "192.0.2.21" $'FOUND\nnftban:blacklist:manual' "" 2>&1)
grep -qF "Banned:  $(date -d "@$(( now - D200 ))" '+%Y-%m-%d %H:%M')" <<< "$out" || fail "R4 permanent ban time from the dated .gz copy not shown: $out"
grep -qF "Expires: never (permanent)" <<< "$out" || fail "R4 'never' not shown: $out"
pass "R4 search text view: permanent ban time read from bans.log-YYYYMMDD.gz"

# --- R5: portscan stats reads bans.log-YYYYMMDD as the previous rotation -------------------
SB="$tmp/ps"; mkdir -p "$SB/lib/core" "$SB/log"
: > "$SB/lib/core/nftban_portscan.sh"   # stub core module: stats needs nothing from it
pline() { printf '%s|portscan|%s|UNK|BANNED|r|id|3600|temp\n' "$(date -d "@$(( now - $1 ))" '+%Y-%m-%d|%H:%M:%S')" "$2"; }
{ pline 172800 192.0.2.31; pline 50000 203.0.113.41; } > "$SB/log/bans.log-$(date -d "@$(( now - 40000 ))" '+%Y%m%d')"
pline 3600 203.0.113.42 > "$SB/log/bans.log"
common_lib="$NFTBAN_LIB_DIR/lib/cmd_common.sh"; ps_cli="$NFTBAN_LIB_DIR/cli/cmd_portscan.sh"
# shellcheck disable=SC2016  # $1/$2 expand in the child shell
out=$(NFTBAN_LIB_DIR="$SB/lib" NFTBAN_LOG_DIR="$SB/log" NFTBAN_DATA_DIR="$tmp/psdata" TZ=UTC \
    timeout 20 bash -c '
    source "$1" >/dev/null 2>&1 || { echo "SOURCE_FAILED"; exit 99; }
    source "$2" >/dev/null 2>&1 || { echo "SOURCE_FAILED"; exit 99; }
    rc=0; nftban_cmd_portscan stats --json || rc=$?; echo "RC=$rc"' _ \
    "$common_lib" "$ps_cli" 2>&1) || true
js="${out%RC=*}"
jq -e '.data.stats.last_24h == 2 and .data.stats.reason == null' <<< "$js" >/dev/null 2>&1 || fail "R5 portscan stats must count the ban in bans.log-YYYYMMDD (want last_24h 2): $out"
pass "R5 portscan stats: previous rotation bans.log-YYYYMMDD read (complete 24 h, 2 bans)"
# --- R6: v1.240 mail-auth cap: a timed ban whose newest ledger line is the mail-auth 24 h ban --
# says so in the text view, and that it covers all ports (owner GO 2026-12-08).
MA="$tmp/mailauth"; mkdir -p "$MA"
mline() { printf '%s|login|198.51.100.70|UNK|BANNED|%s|id%s|%s|%s\n' "$(date -d "@$(( now - $1 ))" '+%Y-%m-%d|%H:%M:%S')" "$2" "$1" "$3" "$4"; }
{ mline 900 dovecot_auth_fail 900 temp
  mline 400 "mail-auth repeat offender: 20 mail-auth bans in 24h - 24h ban, all ports" 86400 escalated
  mline 300 ssh_failed_password 900 temp | sed 's/198.51.100.70/198.51.100.71/'; } > "$MA/bans.log"
printf '%s\n' '#!/usr/bin/env bash' \
    'case "$*" in' \
    '    "-j list set ip nftban blacklist_manual_ipv4")' \
    '        echo '"'"'{"nftables": [{"set": {"family": "ip", "name": "blacklist_manual_ipv4", "table": "nftban", "type": "ipv4_addr", "handle": 1, "flags": ["timeout"], "elem": [{"elem": {"val": "198.51.100.70", "timeout": 86400, "expires": 86000}}, {"elem": {"val": "198.51.100.71", "timeout": 900, "expires": 600}}]}}]}'"'"' ;;' \
    'esac' 'exit 0' > "$tmp/bin/nft"
NFTBAN_LOG_DIR="$MA"
out=$(_display_results "198.51.100.70" $'FOUND\nnftban:blacklist:manual' "" 2>&1)
grep -qF "Type: Temporary ban (timeout" <<< "$out" || fail "R6 the 24 h ban is a timed ban: $out"
grep -qF "Reason: mail-auth repeat offender: 20 mail-auth bans in 24h - 24h ban, all ports" <<< "$out" || fail "R6 mail-auth 24 h reason not shown: $out"
grep -qF "drops ALL traffic from this address, not only the mail ports" <<< "$out" || fail "R6 all-ports scope not shown: $out"
out=$(_display_results "198.51.100.71" $'FOUND\nnftban:blacklist:manual' "" 2>&1)
grep -qF "Reason:" <<< "$out" && fail "R6 a non-mail-auth timed ban must not get the mail-auth line: $out"
pass "R6 search text view: mail-auth 24 h ban named, all ports stated; other timed bans unchanged"
echo "ALL PASS"
