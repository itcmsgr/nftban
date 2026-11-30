#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.239 - Tunnel DNS parsers: per-server fixtures (BIND, Unbound, dnsmasq, resolved)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="tunnel_parsers_fixtures_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="TEST-TUNNEL-SUSPICION-COVERAGE-GAP item 1 (v1.239). Drives the REAL parsers in core/nftban_tunnel_parsers.sh on hermetic fixtures (fixtures/tunnel/, documentation IPs and example domains only). F1-F4: BIND (old 'queries: info:' and new prefix, IPv6 client, view clause), Unbound ([epoch], log-time-ascii and syslog-forwarded forms, IPv6 client), dnsmasq (syslog and RFC3339 time, IPv6 client, type=NN), systemd-resolved (journalctl stubbed on PATH, the parser's documented 'query ... from IP' form): the output must equal the .expected file byte for byte, so a dropped valid line, a wrong field or a malformed line let through all FAIL; malformed lines in each fixture (no #port, truncated query:, no 'from', non-query lines) must be skipped. R1 the resolved parser passes --since from since_ts. M1-M3 missing / unreadable (non-root only) / empty log: missing and unreadable return non-zero, empty returns 0 with no records. Y1 syslog time without a year: a line dated 2 days ahead is read as last year (out of the window), a line 1 h ahead stays this year (in). N1-N2 negative controls: a fixture with one valid line corrupted and an expected file with one field changed must both be reported as a mismatch by the same comparator. Known parser defects are NOT asserted here (reported to the lead): every parser hard-codes RCODE NOERROR, dnsmasq log-queries=extra lines are dropped, Unbound verbosity>=2 'resolving'/'response for' lines become pseudo-client records. Set TUN_PARSERS_SUBJECT_ROOT to another tree to run the same arms against it."
# meta:inventory.files="tunnel_parsers_fixtures_v1239_test.sh,fixtures/tunnel/bind_query.txt,fixtures/tunnel/bind_query.expected,fixtures/tunnel/unbound_query.txt,fixtures/tunnel/unbound_query.expected,fixtures/tunnel/dnsmasq_query.txt,fixtures/tunnel/dnsmasq_query.expected,fixtures/tunnel/resolved_journal.txt,fixtures/tunnel/resolved_journal.expected,cli/lib/nftban/core/nftban_tunnel_parsers.sh"
# meta:inventory.binaries="bash,gawk,awk,date,mktemp,diff,sed,chmod"
# meta:inventory.env_vars="TUN_PARSERS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="tunnel_parsers_fixtures_v1239_test"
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
set -Eeuo pipefail
IFS=$'\n\t'
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
ROOT="${TUN_PARSERS_SUBJECT_ROOT:-$REPO}"
PARSERS="$ROOT/cli/lib/nftban/core/nftban_tunnel_parsers.sh"
FX="$TEST_DIR/fixtures/tunnel"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

echo "=== v1.239: tunnel DNS parsers on per-server fixtures ==="
command -v gawk >/dev/null 2>&1 || { echo "  NOT_EXECUTED: gawk not installed"; echo "RESULT: NOT_EXECUTED"; exit 3; }
[[ -f "$PARSERS" && -d "$FX" ]] || { echo "  NOT_EXECUTED: subject or fixtures missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }

SB="$(mktemp -d)"
trap 'chmod -R u+rwX "$SB" 2>/dev/null || true; rm -rf "$SB"' EXIT
export LC_ALL=C TZ=UTC

# run <fn> <args...> : the real parser in a clean environment; stdout = records, rc kept
run() {
    env -i PATH="${STUB_PATH:+$STUB_PATH:}/usr/bin:/bin" LC_ALL=C TZ=UTC bash -c 'source "$1"; shift; "$@"' _ "$PARSERS" "$@"
}
# same <actual> <expected> : byte-identical
same() { diff -u "$2" "$1" > "$SB/diff" 2>&1; }

for srv in bind unbound dnsmasq; do
    rc=0; run "nftban_tunnel_parse_${srv}" "$FX/${srv}_query.txt" 0 > "$SB/$srv.out" 2>"$SB/$srv.err" || rc=$?
    n_exp=$(grep -c . "$FX/${srv}_query.expected" || true)
    n_in=$(grep -c . "$FX/${srv}_query.txt" || true)
    if [[ $rc -eq 0 ]] && same "$SB/$srv.out" "$FX/${srv}_query.expected"; then
        ok "F ${srv}: ${n_exp} records from ${n_in} lines equal ${srv}_query.expected (fields, IPv6 client, malformed/non-query lines skipped)"
    else
        no "F ${srv} records" "rc=$rc $(tr '\n' ' ' < "$SB/diff")"
    fi
done

# systemd-resolved: journalctl stubbed; it records its arguments and prints the fixture
mkdir -p "$SB/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" > "%s/jargs"\ncat "%s"\n' "$SB" "$FX/resolved_journal.txt" > "$SB/bin/journalctl"
chmod +x "$SB/bin/journalctl"
since_r=$(date -u -d '2026-11-30 10:00:00' +%s)
rc=0; STUB_PATH="$SB/bin" run nftban_tunnel_parse_resolved "$since_r" > "$SB/resolved.out" || rc=$?
if [[ $rc -eq 0 ]] && same "$SB/resolved.out" "$FX/resolved_journal.expected"; then
    ok "F resolved: records equal resolved_journal.expected (line without client / without a domain skipped)"
else
    no "F resolved records" "rc=$rc $(tr '\n' ' ' < "$SB/diff")"
fi
jargs=$(cat "$SB/jargs" 2>/dev/null || true)
[[ "$jargs" == *"-u systemd-resolved --since 2026-11-30 10:00:00"* ]] \
    && ok "R1 resolved: journalctl gets -u systemd-resolved --since <since_ts as UTC time>" \
    || no "R1 resolved --since" "args=[$jargs]"

# missing / unreadable / empty
rc=0; run nftban_tunnel_parse_unbound "$SB/absent.log" 0 > "$SB/m.out" || rc=$?
[[ $rc -ne 0 && ! -s "$SB/m.out" ]] && ok "M1 missing log: rc=$rc (non-zero), no records" || no "M1 missing log" "rc=$rc"
if [[ "$(id -u)" -ne 0 ]]; then
    cp "$FX/bind_query.txt" "$SB/unreadable.log"; chmod 000 "$SB/unreadable.log"
    rc=0; run nftban_tunnel_parse_bind "$SB/unreadable.log" 0 > "$SB/u.out" || rc=$?
    [[ $rc -ne 0 && ! -s "$SB/u.out" ]] && ok "M2 unreadable log (mode 000, non-root): rc=$rc (non-zero), no records" || no "M2 unreadable log" "rc=$rc"
else
    echo "  - M2 unreadable log: NOT_EXECUTED as root (root reads mode 000); run as an unprivileged user"
fi
: > "$SB/empty.log"
rc=0; run nftban_tunnel_parse_dnsmasq "$SB/empty.log" 0 > "$SB/e.out" || rc=$?
[[ $rc -eq 0 && ! -s "$SB/e.out" ]] && ok "M3 empty log: rc=0, 0 records" || no "M3 empty log" "rc=$rc"

# syslog year rollover (relative to the real clock: the parser takes the year from systime())
now=$(date +%s)
{ printf '%s r1 dnsmasq[7]: query[A] ahead2d.example.com from 192.0.2.60\n' "$(date -d "@$((now + 2*86400))" '+%b %e %H:%M:%S')"
  printf '%s r1 dnsmasq[7]: query[A] ahead1h.example.com from 192.0.2.61\n' "$(date -d "@$((now + 3600))" '+%b %e %H:%M:%S')"
} > "$SB/year.log"
run nftban_tunnel_parse_dnsmasq "$SB/year.log" $((now - 300)) > "$SB/y.out" 2>/dev/null || true
if [[ "$(cat "$SB/y.out")" == "192.0.2.61|ahead1h.example.com|A|NOERROR" ]]; then
    ok "Y1 syslog without year: +2 days read as last year (out), +1 h this year (in)"
else
    no "Y1 year rollover" "got=[$(tr '\n' ' ' < "$SB/y.out")]"
fi

# negative controls: the comparator must catch a lost line and a changed field
sed 's/192\.0\.2\.10#53001/192.0.2.10/' "$FX/bind_query.txt" > "$SB/bind_broken.log"
run nftban_tunnel_parse_bind "$SB/bind_broken.log" 0 > "$SB/nb.out" || true
if same "$SB/nb.out" "$FX/bind_query.expected"; then no "N1 control: corrupted valid line not detected"
else ok "N1 control: a valid BIND line without #port is dropped and the comparator reports it"; fi
sed '1s/|A|/|AAAA|/' "$FX/dnsmasq_query.expected" > "$SB/dnsmasq_wrong.expected"
if same "$SB/dnsmasq.out" "$SB/dnsmasq_wrong.expected"; then no "N2 control: changed field not detected"
else ok "N2 control: one changed QTYPE in the expected file is reported as a mismatch"; fi

echo ""
echo "RESULT: $([[ $FAIL -eq 0 ]] && echo PASS || echo FAIL) (pass=$PASS fail=$FAIL)"
[[ $FAIL -eq 0 ]]
