#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - BotScan reads request and status from their own fields
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="botscan_line_fields_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="nftban_botscan_parse_line_g / nftban_botscan_parse_line on log lines of the usual forms (Apache and nginx, common and combined, own formats, IPv4, IPv6, host name in front, broken lines). The request is the first quoted field after the date, the status the number directly after it, the first field must be an address. F every line gives the wanted fields, the echo function gives the same as the inner one; T very long lines stay inside a time limit. In-memory unit test with reserved documentation IPs; no traffic, no firewall change. Set BSLINE_SUBJECT_ROOT to an older tree (e.g. v1.241.1): A05, A08, A09, A10, B01, B03, C02, F04 and G01 must FAIL there."
# meta:inventory.files="botscan_line_fields_v1242_test.sh"
# meta:inventory.binaries="bash,mktemp"
# meta:inventory.env_vars="BSLINE_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="botscan_line_fields_v1242_test"
# meta:ta.owner="security"
# meta:ta.module="botscan"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${BSLINE_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
echo "=== v1.242: BotScan reads request and status from their own fields ==="
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export NFTBAN_LIB_DIR="$LIB" NFTBAN_DATA_DIR="$W/data" BOTSCAN_PATTERNS_DIR="$W/patterns" BOTSCAN_STATE_FILE="$W/s.db" \
       BOTSCAN_LOG_FILE="$W/b.log" NFTBAN_CONFIG_DIR="$W/noetc" BOTSCAN_ENABLED=true
mkdir -p "$W/data" "$W/patterns"
# shellcheck source=/dev/null
source "$LIB/core/nftban_botscan.sh"
set +e

# <id> TAB <wanted: address|path|method|status|user agent, or - for "not a request"> TAB <log line>
while IFS=$'\t' read -r id want line; do
    [[ -n "$id" ]] || continue
    _BS_IP="" _BS_URL="" _BS_METHOD="" _BS_STATUS="" _BS_UA=""
    if nftban_botscan_parse_line_g "$line"; then got="$_BS_IP|$_BS_URL|$_BS_METHOD|$_BS_STATUS|$_BS_UA"; else got="-"; fi
    echo_got="$(nftban_botscan_parse_line "$line")" || echo_got="-"
    [[ "$got" == "$want" ]] && ok "F $id" || no "F $id" "got [$got] want [$want]"
    [[ "$echo_got" == "$got" ]] || no "F $id: the echo function differs" "[$echo_got] [$got]"
done <<'LINES'
A01	192.0.2.10|/index.html|GET|200|Mozilla/5.0	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /index.html HTTP/1.1" 200 512 "-" "Mozilla/5.0"
A02	192.0.2.10|/index.html|GET|200|	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /index.html HTTP/1.1" 200 512
A03	192.0.2.10|/a|GET|304|Mozilla/5.0	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 304 - "-" "Mozilla/5.0"
A04	192.0.2.10|/a|GET|401|Mozilla/5.0	192.0.2.10 - John Doe [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 401 10 "-" "Mozilla/5.0"
A05	192.0.2.10|/a\"b|GET|404|Mozilla/5.0	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a\"b HTTP/1.1" 404 10 "-" "Mozilla/5.0"
A06	192.0.2.10|/a\x22b|GET|404|Mozilla/5.0	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a\x22b HTTP/1.1" 404 10 "-" "Mozilla/5.0"
A07	192.0.2.10|/a\\|GET|404|Mozilla/5.0	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a\\ HTTP/1.1" 404 10 "-" "Mozilla/5.0"
A08	192.0.2.10|/real\"|GET|404|Mozilla/5.0	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /real\" 200 1 \"GET /other HTTP/1.1" 404 10 "-" "Mozilla/5.0"
A09	192.0.2.10|/real|GET|404|Mozilla/5.0	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /real HTTP/1.1" 404 10 "\"GET /other HTTP/1.1\" 200 1" "Mozilla/5.0"
A10	192.0.2.10|/real|GET|404|\"GET /other HTTP/1.1\" 200 1	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /real HTTP/1.1" 404 10 "-" "\"GET /other HTTP/1.1\" 200 1"
A11	192.0.2.10|/real|GET|401|Mozilla/5.0	192.0.2.10 - \"GET /other HTTP/1.1\" 200 [27/Dec/2026:10:00:00 +0200] "GET /real HTTP/1.1" 401 10 "-" "Mozilla/5.0"
A12	192.0.2.10|/a|GET|200|Tool \"x\"	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 200 10 "-" "Tool \"x\""
A13	192.0.2.10|/a|GET|200|-	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 200 10 "-" "-"
A14	192.0.2.10|/xmlrpc.php|POST|200|Mozilla/5.0	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "POST /xmlrpc.php HTTP/2.0" 200 10 "-" "Mozilla/5.0"
B01	192.0.2.10|/a|GET|200|	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 200 10 "-" "Mozilla/5.0" 0.123
B02	192.0.2.10|/a|GET|200|198.51.100.7	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 200 10 "-" "Mozilla/5.0" "198.51.100.7"
B03	192.0.2.10|/a|GET|200|	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 200 10 "-" "Mozilla/5.0" "TLSv1.3" 443
C01	-	www.example.org:443 192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 200 10 "-" "Mozilla/5.0"
C02	-	example.org:443 192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 200 10 "-" "Mozilla/5.0"
D01	2001:db8::10|/a|GET|200|Mozilla/5.0	2001:db8::10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 200 10 "-" "Mozilla/5.0"
D02	2001:db8::10|/a|GET|200|Mozilla/5.0	[2001:db8::10]:44321 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 200 10 "-" "Mozilla/5.0"
D03	::ffff:192.0.2.10|/a|GET|200|Mozilla/5.0	::ffff:192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 200 10 "-" "Mozilla/5.0"
E01	-	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "-" 408 - "-" "-"
E02	-	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "\x16\x03\x01\x02\x00\x01" 400 157 "-" "-"
E03	192.0.2.10|/a|GET|400|-	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a" 400 10 "-" "-"
E04	192.0.2.10|/a|GET|404|Mozilla/5.0	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a b c HTTP/1.1" 404 10 "-" "Mozilla/5.0"
E05	-	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "get /a HTTP/1.1" 400 10 "-" "-"
E06	192.0.2.10|http://example.org/a|GET|404|Mozilla/5.0	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET http://example.org/a HTTP/1.1" 404 10 "-" "Mozilla/5.0"
E07	192.0.2.10|example.org:443|CONNECT|405|-	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "CONNECT example.org:443 HTTP/1.1" 405 10 "-" "-"
E08	-	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a/very/long
E09	192.0.2.10|/a|GET|404|	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 404 10 "-" "Mozil
E10	-	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "M-SEARCH * HTTP/1.1" 405 10 "-" "-"
F04	-	example.org@@443@@192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 200 10 "-" "Mozilla/5.0"
F05	-	www.example.org@@443@@192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 200 10 "-" "Mozilla/5.0"
G01	-	cafe.de:443 192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 200 10 "-" "Mozilla/5.0"
H01	192.0.2.10|/a|GET|404|Mozilla/5.0	192.0.2.10 - "" [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 404 10 "-" "Mozilla/5.0"
H02	192.0.2.10|/a|GET|401|Mozilla/5.0	192.0.2.10 - a\"b [27/Dec/2026:10:00:00 +0200] "GET /a HTTP/1.1" 401 10 "-" "Mozilla/5.0"
H03	-	192.0.2.10 - "" [27/Dec/2026:10:00:00 +0200] "" 400 0 "-" "-"
H04	-	192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] www.example.org "GET /a HTTP/1.1" 200 10 "-" "Mozilla/5.0"
LINES

# T: one long line of each kind; limit 2 s each, the usual value is under 0.1 s
B='192.0.2.10 - - [27/Dec/2026:10:00:00 +0200] "GET /'; E=' HTTP/1.1" 404 10 "-" "Mozilla/5.0"'
long(){ local n="$1" s e ms r; s="${EPOCHREALTIME/[.,]/}"; nftban_botscan_parse_line_g "$2"; r=$?; e="${EPOCHREALTIME/[.,]/}"; ms=$(( (e - s) / 1000 ))
    [[ "$ms" -lt 2000 && "$r" == "$3" ]] && ok "T $n: $ms ms" || no "T $n" "$ms ms rc=$r"; }
printf -v a '%060000d' 0; printf -v x '%05000d' 0; bb='\\'; bq='\"'
long "60,000 characters in the path" "$B$a$E" 0
long "10,000 backslashes in the path" "$B${x//0/"$bb"}$E" 0
long "5,000 escaped quotes in the path" "$B${x//0/"$bq"}$E" 0
long "60,000 characters, no request" "192.0.2.10 $a" 1
long "60,000 characters without a space" "$a" 1

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -eq 0 ]]; then echo "RESULT: PASS"; exit 0; fi
echo "RESULT: FAIL"; exit 1
