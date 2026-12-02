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
# meta:description="TEST-TUNNEL-SUSPICION-COVERAGE-GAP item 1 (v1.239). Drives the REAL parsers in core/nftban_tunnel_parsers.sh on hermetic fixtures (fixtures/tunnel/, documentation IPs and example domains only). F1-F4: BIND (old 'queries: info:' and new prefix, IPv6 client, view clause), Unbound ([epoch], log-time-ascii and syslog-forwarded forms, IPv6 client), dnsmasq (syslog and RFC3339 time, IPv6 client, type=NN), systemd-resolved (journalctl stubbed on PATH, the parser's documented 'query ... from IP' form): the output must equal the .expected file byte for byte, so a dropped valid line, a wrong field or a malformed line let through all FAIL; malformed lines in each fixture (no #port, truncated query:, no 'from', non-query lines) must be skipped. R1 the resolved parser passes --since from since_ts. M1-M3 missing / unreadable (non-root only) / empty log: missing and unreadable return non-zero, empty returns 0 with no records. Y1 syslog time without a year: a line dated 2 days ahead is read as last year (out of the window), a line 1 h ahead stays this year (in). N1-N2 negative controls: a fixture with one valid line corrupted and an expected file with one field changed must both be reported as a mismatch by the same comparator. v1.239 detector fixes (each arm FAILS on the coverage branch cbf8e10e = main behaviour): RC BUG-TUNNEL-PARSERS-NEVER-REPORT-NXDOMAIN dnsmasq_rcode / unbound_rcode / unbound_replies_only fixtures: the RCODE comes from the answer line matched to its query (dnsmasq by name, or serial+name in log-queries=extra; Unbound log-replies by client+name+type, FIFO; a reply-only Unbound log gives records of its own); RC2 NXDOMAIN is reported; RU1-RU3 BIND query log, Unbound without log-replies and systemd-resolved report RCODE_UNAVAILABLE on stderr; RU4 control: logs with answer lines do not. X1 BUG-TUNNEL-DNSMASQ-EXTRA-FORMAT-DROPPED: serial + client/port prefixed dnsmasq lines parsed (IPv4, IPv6, RFC3339), a non-IP 'from' skipped. V1 BUG-TUNNEL-UNBOUND-VERBOSE-LINES-BECOME-FAKE-CLIENTS: 'info: resolving', 'info: response for', 'info: IP A IN' and an invalid IPv4 are skipped (formats from fixtures, to be confirmed against real Unbound in the VM row). Set TUN_PARSERS_SUBJECT_ROOT to another tree to run the same arms against it."
# meta:inventory.files="tunnel_parsers_fixtures_v1239_test.sh,fixtures/tunnel/bind_query.txt,fixtures/tunnel/bind_query.expected,fixtures/tunnel/unbound_query.txt,fixtures/tunnel/unbound_query.expected,fixtures/tunnel/dnsmasq_query.txt,fixtures/tunnel/dnsmasq_query.expected,fixtures/tunnel/resolved_journal.txt,fixtures/tunnel/resolved_journal.expected,fixtures/tunnel/dnsmasq_rcode.txt,fixtures/tunnel/dnsmasq_rcode.expected,fixtures/tunnel/unbound_rcode.txt,fixtures/tunnel/unbound_rcode.expected,fixtures/tunnel/unbound_replies_only.txt,fixtures/tunnel/unbound_replies_only.expected,fixtures/tunnel/unbound_verbose.txt,fixtures/tunnel/unbound_verbose.expected,cli/lib/nftban/core/nftban_tunnel_parsers.sh"
# meta:inventory.binaries="bash,gawk,awk,date,mktemp,diff,sed,chmod,grep,cut,tr"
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

# ---------------------------------------------------------------- v1.239 detector fixes
# RC: BUG-TUNNEL-PARSERS-NEVER-REPORT-NXDOMAIN — the RCODE comes from the server's reply lines
for fx in dnsmasq_rcode:dnsmasq unbound_rcode:unbound unbound_replies_only:unbound; do
    f="${fx%%:*}"; srv="${fx#*:}"
    rc=0; run "nftban_tunnel_parse_${srv}" "$FX/$f.txt" 0 > "$SB/$f.out" 2>"$SB/$f.err" || rc=$?
    if [[ $rc -eq 0 ]] && same "$SB/$f.out" "$FX/$f.expected"; then
        ok "RC ${f}: records equal $f.expected (NXDOMAIN/SERVFAIL from the reply matched to its query; unanswered query NOERROR)"
    else
        no "RC ${f} records" "rc=$rc $(tr '\n' ' ' < "$SB/diff")"
    fi
done
grep -q '|NXDOMAIN$' "$SB/dnsmasq_rcode.out" 2>/dev/null && grep -q '|NXDOMAIN$' "$SB/unbound_rcode.out" 2>/dev/null \
    && ok "RC2 dnsmasq and Unbound parsers report NXDOMAIN (not a hard-coded NOERROR)" \
    || no "RC2 NXDOMAIN never reported"
# RU: a log without response codes says so (stderr RCODE_UNAVAILABLE); one with replies does not
grep -q '^RCODE_UNAVAILABLE ' "$SB/bind.err" && ok "RU1 BIND query log: RCODE_UNAVAILABLE reported ($(grep -m1 '^RCODE_UNAVAILABLE ' "$SB/bind.err"))" \
    || no "RU1 BIND: no RCODE_UNAVAILABLE" "err=[$(tr '\n' ' ' < "$SB/bind.err")]"
grep -q '^RCODE_UNAVAILABLE ' "$SB/unbound.err" && ok "RU2 Unbound log-queries only (no reply lines): RCODE_UNAVAILABLE reported" \
    || no "RU2 Unbound without replies: no RCODE_UNAVAILABLE" "err=[$(tr '\n' ' ' < "$SB/unbound.err")]"
STUB_PATH="$SB/bin" run nftban_tunnel_parse_resolved "$since_r" > /dev/null 2>"$SB/resolved.err" || true
grep -q '^RCODE_UNAVAILABLE ' "$SB/resolved.err" && ok "RU3 systemd-resolved journal: RCODE_UNAVAILABLE reported" \
    || no "RU3 resolved: no RCODE_UNAVAILABLE"
if ! grep -q '^RCODE_UNAVAILABLE ' "$SB/dnsmasq.err" "$SB/unbound_rcode.err" "$SB/dnsmasq_rcode.err" 2>/dev/null; then
    ok "RU4 control: logs that carry reply lines (dnsmasq, Unbound log-replies) report no RCODE_UNAVAILABLE"
else no "RU4 control: RCODE_UNAVAILABLE on a log with replies"; fi
# X1: BUG-TUNNEL-DNSMASQ-EXTRA-FORMAT-DROPPED — log-queries=extra lines (serial + client/port) parsed
cut -d'|' -f1-3 "$SB/dnsmasq_rcode.out" > "$SB/x1" 2>/dev/null || true
if grep -qxF '192.0.2.32|example.org|MX' "$SB/x1" && grep -qxF '192.0.2.33|example.org|MX' "$SB/x1" \
   && grep -qxF '2001:db8::33|x7.example.com|A' "$SB/x1" && ! grep -q 'badclient' "$SB/x1"; then
    ok "X1 dnsmasq log-queries=extra: 3 serial/client-prefixed queries parsed (IPv4, IPv6, RFC3339); a non-IP 'from' skipped"
else
    no "X1 dnsmasq extra format" "got=[$(tr '\n' ' ' < "$SB/x1")]"
fi
# V1: BUG-TUNNEL-UNBOUND-VERBOSE-LINES-BECOME-FAKE-CLIENTS — only lines whose client field is an IP
rc=0; run nftban_tunnel_parse_unbound "$FX/unbound_verbose.txt" 0 > "$SB/uv.out" 2>/dev/null || rc=$?
if [[ $rc -eq 0 ]] && same "$SB/uv.out" "$FX/unbound_verbose.expected"; then
    ok "V1 Unbound verbosity>=2: 'resolving', 'response for', 'IP A IN' and an invalid IP skipped; the one real query kept"
else
    no "V1 Unbound verbose lines" "rc=$rc $(tr '\n' ' ' < "$SB/diff")"
fi

echo ""
echo "RESULT: $([[ $FAIL -eq 0 ]] && echo PASS || echo FAIL) (pass=$PASS fail=$FAIL)"
[[ $FAIL -eq 0 ]]
