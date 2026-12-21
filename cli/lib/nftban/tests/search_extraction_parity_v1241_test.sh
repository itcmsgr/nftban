#!/usr/bin/env bash
# =============================================================================
# NFTBan - nftban search: byte-identical behaviour around the reader extraction (v1.241 F1)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="search_extraction_parity_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="v1.241 F1 (FEAT-FORENSIC-INDEPENDENT-READ-ONLY-MODULE, FR-F1-12): the per-IP readers of cmd_search.sh move to lib/nftban_ip_evidence.sh. This harness drives the real nftban_cmd_search for the pinned cases SR-01..SR-19 (human, --json, jq absent, json_output undefined, --no-interactive, invalid query, feeds/CIDR, IPv6, GeoIP/GeoBan, BotGuard cache, well-known advisory, port query, help) against PATH stubs (nft, date, nftban-core) and a sandbox tree, and compares stdout, stderr and rc of every case byte for byte with goldens captured on the pre-extraction base (fixtures/search_parity_v1241/BASE names the base commit and the sha256 of its cmd_search.sh). SR-00: the harness is run twice and must give identical results. Goldens are never regenerated in the extraction commit. In-memory/sandbox test, reserved documentation IPs (plus one shipped well-known resolver for SR-17), no traffic or firewall change."
#
# meta:inventory.files="search_extraction_parity_v1241_test.sh,fixtures/search_parity_v1241/*"
# meta:inventory.binaries="bash,jq,sha256sum,cmp"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_LOG_DIR,NFTBAN_DATA_DIR,NFTBAN_FEEDS_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="search_extraction_parity_v1241_test"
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
# Usage:
#   search_extraction_parity_v1241_test.sh                 compare with the goldens (CI)
#   search_extraction_parity_v1241_test.sh --capture DIR   write goldens to DIR (base only)
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
GOLDEN_DIR="$SCRIPT_DIR/fixtures/search_parity_v1241"
MODE="check"; CAPTURE_DIR=""
if [[ "${1:-}" == "--capture" ]]; then
    MODE="capture"; CAPTURE_DIR="${2:?--capture needs a directory}"
fi
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
for t in jq sha256sum cmp timeout; do
    command -v "$t" >/dev/null 2>&1 || { echo "SKIP: $t not present"; exit 0; }
done
REAL_DATE="$(command -v date)"
REAL_BASH="$(command -v bash)"
# The stub-free PATH must not hold an nft binary (nft lives in /usr/sbin on EL and Debian).
for d in /usr/bin /bin; do
    [[ -x "$d/nft" ]] && fail "INVALID ENVIRONMENT: $d/nft exists; the no-nft case would not be hermetic"
done

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
# FIXED clock: 2026-12-13T10:00:00Z.
FAKE_NOW="$(TZ=UTC "$REAL_DATE" -d '2026-12-13T10:00:00Z' +%s)"

# ---------------------------------------------------------------------------------------
# One sandbox per run. Every output is normalised by replacing the sandbox path with @SB@.
# ---------------------------------------------------------------------------------------
build_sandbox() {
    local SB="$1"
    rm -rf "$SB"; mkdir -p "$SB/etc/geoban.d" "$SB/etc/ports.d" "$SB/log" "$SB/data/state" "$SB/feeds" "$SB/bin" "$SB/nojq"

    # date stub: "now" is FAKE_NOW unless the caller names a date (-d/--date/-r).
    cat > "$SB/bin/date" <<'EOF'
#!/bin/bash
for a in "$@"; do
    case "$a" in -d|--date|-d*|--date=*|-r|--reference|--reference=*) exec "$REAL_DATE" "$@" ;; esac
done
exec "$REAL_DATE" -d "@${FAKE_NOW}" "$@"
EOF
    # nft stub, nftables 1.0.9 shapes (same as search_ban_status_unavailable_v1240_test.sh).
    # NFT_MODE: ok | eperm | notable | lookuperr.  State: $SB/nft.state lines
    #   <set> <element> [timeout expires]   (an element with "/" is a range of an interval set)
    #   get <set> <ip>                      (get element succeeds: covered by a range entry)
    cat > "$SB/bin/nft" <<'EOF'
#!/bin/bash
st="$NFT_STATE"
case "$NFT_MODE" in
    eperm) echo "Operation not permitted (you must be root)" >&2
           echo "netlink: Error: cache initialization failed: Operation not permitted" >&2; exit 1 ;;
    notable) echo "Error: No such file or directory" >&2; echo "list set ip nftban whitelist_ipv4" >&2; exit 1 ;;
esac
if [[ "$1" == "-t" && "$2" == "list" && "$3" == "set" ]]; then exit 0; fi
if [[ "$1" == "get" && "$2" == "element" ]]; then
    set_name="$5"; ip="${6:-}"; ip="${ip#\{ }"; ip="${ip% \}}"
    if [[ "$NFT_MODE" == "lookuperr" && "$set_name" == blacklist_ipv* ]]; then
        echo "netlink: Error: Could not receive: Message too long" >&2; exit 1
    fi
    if [[ "$ip" == */* && "$set_name" == blacklist_manual_* ]]; then
        echo "Error: You must add 'flags interval' to your set declaration if you want to add prefix elements" >&2; exit 1
    fi
    while read -r a b c; do
        [[ "$a" == "$set_name" && "$b" == "$ip" ]] && { echo "table ip nftban { }"; exit 0; }
        [[ "$a" == "get" && "$b" == "$set_name" && "$c" == "$ip" ]] && { echo "table ip nftban { }"; exit 0; }
    done < "$st"
    echo "Error: Could not process rule: No such file or directory" >&2
    echo "get element ip nftban $set_name { $ip }" >&2
    exit 1
fi
if [[ "$1" == "-j" && "$2" == "list" && "$3" == "set" ]]; then
    fam="$4"; set_name="$6"; elems=""
    while read -r a b c d; do
        [[ "$a" == "$set_name" ]] || continue
        if [[ "$b" == */* ]]; then e="{\"prefix\": {\"addr\": \"${b%/*}\", \"len\": ${b#*/}}}"
        elif [[ -n "$c" ]]; then e="{\"elem\": {\"val\": \"$b\", \"timeout\": $c, \"expires\": $d}}"
        else e="\"$b\""; fi
        elems="${elems:+$elems, }$e"
    done < "$st"
    echo "{\"nftables\": [{\"metainfo\": {\"version\": \"1.0.9\", \"release_name\": \"Old Doc Yak #3\", \"json_schema_version\": 1}}, {\"set\": {\"family\": \"$fam\", \"name\": \"$set_name\", \"table\": \"nftban\", \"type\": \"ipv4_addr\", \"handle\": 1, \"flags\": [\"timeout\"], \"elem\": [${elems}]}}]}"
    exit 0
fi
if [[ "$1" == "list" && "$2" == "set" ]]; then
    # nft joins its argv into one command line: "ip nftban" may arrive as one word.
    # shellcheck disable=SC2206
    w=($*)
    case "${w[4]:-}" in
        tcp_ports_in) echo "table ip nftban { set tcp_ports_in { type inet_service; elements = { 22, 443 } } }" ;;
        *) echo "table ip nftban { set $5 { type inet_service; } }" ;;
    esac
    exit 0
fi
exit 0
EOF
    # nftban-core stub (GeoIP lookup + feed CIDR check). CORE_MODE: fail | geo_de | cidr
    cat > "$SB/bin/nftban-core" <<'EOF'
#!/bin/bash
case "$CORE_MODE:$1" in
    geo_de:geoip) echo '{"ip":"x","country_code":"DE","country_name":"Germany"}'; exit 0 ;;
    cidr:check)   echo "🔴 Found in feeds (CIDR) feed: blocklist_de"; exit 0 ;;
esac
exit 1
EOF
    chmod 0755 "$SB/bin/date" "$SB/bin/nft" "$SB/bin/nftban-core"
    # PATH without nft (SR-06a): the date and nftban-core stubs only.
    mkdir -p "$SB/nonft"
    ln -s "$SB/bin/date" "$SB/nonft/date"; ln -s "$SB/bin/nftban-core" "$SB/nonft/nftban-core"

    # PATH without jq (SR-08): every /usr/bin entry except jq, as symlinks.
    local f
    for f in /usr/bin/*; do
        [[ "${f##*/}" == "jq" ]] && continue
        ln -s "$f" "$SB/nojq/${f##*/}" 2>/dev/null || true
    done

    # bans.log (DATE|TIME|SOURCE|IP|COUNTRY|STATUS|REASON|BAN_ID|TIMEOUT|CLASS, local time = UTC).
    {
        echo "2026-12-01|08:00:00|manual|203.0.113.31|UNK|BANNED|operator|id1|0|manual"
        echo "2026-12-10|01:00:00|login|203.0.113.32|UNK|BANNED|ssh failures|id2|900|temp"
        echo "2026-12-11|01:00:00|login|203.0.113.32|UNK|BANNED|ssh failures|id3|900|temp"
        echo "2026-12-12|01:00:00|login|203.0.113.32|UNK|BANNED|ssh failures|id4|900|temp"
        echo "2026-12-13|09:30:00|login|203.0.113.30|UNK|BANNED|ssh failures|id5|3600|temp"
    } > "$SB/log/bans.log"
    # Permanent-ban tracking state (escalated permanent, v1.237+ record).
    printf '%s\n' '{"updated_at":"2026-12-12T02:00:00Z","bans":{"203.0.113.32":{"ip":"203.0.113.32","added_at":"2026-12-12T02:00:00Z","source":"login","protected":false,"age_source":"ban-time-v1237"}}}' \
        > "$SB/data/state/permanent_bans.json"
    # Feeds: exact match for 203.0.113.50 / 2001:db8::50.
    printf '%s\n' "203.0.113.50" "2001:db8::50" > "$SB/feeds/blocklist_de.txt"
    printf '%s\n' "198.51.100.200" > "$SB/feeds/other_feed.txt"
    # GeoBan: DE banned.
    : > "$SB/etc/geoban.d/50-ban-DE.conf"
    # ports.d: 22 TCP.
    printf '%s\n' "22|T|ssh" > "$SB/etc/ports.d/10-ssh.conf"
    # Kernel state.
    {
        echo "whitelist_ipv4 192.0.2.20"
        echo "blacklist_manual_ipv4 203.0.113.30 3600 1800"
        echo "blacklist_manual_ipv4 203.0.113.31"
        echo "blacklist_manual_ipv4 203.0.113.32"
        echo "blacklist_ipv4 198.51.100.0/24"
        echo "get blacklist_ipv4 198.51.100.40"
    } > "$SB/nft.state"

    # Driver: the real cmd_search.sh, sourced as the dispatcher does; IPC is a stub.
    cat > "$SB/driver.sh" <<'EOF'
# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/lib/nftban_botguard_explain.sh"
nft_ipc_request() {
    [[ "$BG_MODE" == "reply" ]] || return 1
    printf '%s' '{"success":true,"data":{"ip":"192.0.2.30","family":"ipv4","request_class":"scanner","state":"blocked_temporarily","temporary":true,"present":true,"reason":"batch_signal:ban","evidence_summary":"e","ttl_remaining_ms":3600000,"cache_available":true,"durable_authority":"not_evaluated","source":"botguard_decision_cache"}}'
}
# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/cli/cmd_search.sh"
[[ "${SR_NO_JSON_OUTPUT:-0}" == "1" ]] && unset -f json_output
rc=0
nftban_cmd_search "$@" || rc=$?
exit "$rc"
EOF
}

# run_case <SB> <outdir> <name> <env assignments...> -- <search args...>
run_case() {
    local SB="$1" outdir="$2" name="$3"; shift 3
    local -a envs=()
    while [[ $# -gt 0 && "$1" != "--" ]]; do envs+=("$1"); shift; done
    shift
    local path="$SB/bin:/usr/bin:/bin"
    local e
    for e in "${envs[@]}"; do
        case "$e" in
            PATHMODE=nojq) path="$SB/bin:$SB/nojq" ;;
            PATHMODE=none) path="$SB/nonft:/usr/bin:/bin" ;;
        esac
    done
    local rc=0
    env -i HOME="$SB" PATH="$path" LC_ALL=C.UTF-8 LANG=C.UTF-8 TZ=UTC TERM=dumb \
        REAL_DATE="$REAL_DATE" FAKE_NOW="$FAKE_NOW" \
        NFTBAN_LIB_DIR="$LIBROOT" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LOG_DIR="$SB/log" \
        NFTBAN_DATA_DIR="$SB/data" NFTBAN_FEEDS_DIR="$SB/feeds" NFTBAN_CORE_BIN="$SB/bin/nftban-core" \
        NFTBAN_NO_BANNER=1 NFTBAN_BOTGUARD_EXPLAIN_TIMEOUT=2 \
        NFT_STATE="$SB/nft.state" NFT_MODE=ok CORE_MODE=fail BG_MODE=down \
        "${envs[@]}" \
        timeout 60 "$REAL_BASH" "$SB/driver.sh" "$@" \
        > "$outdir/$name.stdout.raw" 2> "$outdir/$name.stderr.raw" || rc=$?
    # (.stdout/.stderr, not .out/.err: the repository .gitignore drops *.out.)
    sed "s|$SB|@SB@|g" "$outdir/$name.stdout.raw" > "$outdir/$name.stdout"
    sed "s|$SB|@SB@|g" "$outdir/$name.stderr.raw" > "$outdir/$name.stderr"
    rm -f "$outdir/$name.stdout.raw" "$outdir/$name.stderr.raw"
    echo "$rc" > "$outdir/$name.rc"
}

# run_all <SB> <outdir>: every pinned case (HLD 06 §9.7.3).
run_all() {
    local SB="$1" o="$2"
    build_sandbox "$SB"; mkdir -p "$o"
    run_case "$SB" "$o" SR-01_absent_human -- 192.0.2.30
    run_case "$SB" "$o" SR-02_whitelisted_human -- 192.0.2.20
    run_case "$SB" "$o" SR-03_timed_ban_human -- 203.0.113.30
    run_case "$SB" "$o" SR-04a_permanent_human -- 203.0.113.31
    run_case "$SB" "$o" SR-04b_escalated_permanent_human -- 203.0.113.32
    run_case "$SB" "$o" SR-05_interval_human -- 198.51.100.40
    run_case "$SB" "$o" SR-06a_no_nft_human PATHMODE=none -- 192.0.2.30
    run_case "$SB" "$o" SR-06b_eperm_human NFT_MODE=eperm -- 192.0.2.30
    run_case "$SB" "$o" SR-06c_notable_human NFT_MODE=notable -- 192.0.2.30
    run_case "$SB" "$o" SR-06d_lookuperr_human NFT_MODE=lookuperr -- 192.0.2.30
    run_case "$SB" "$o" SR-07a_absent_json -- 192.0.2.30 --json
    run_case "$SB" "$o" SR-07b_whitelisted_json -- 192.0.2.20 --json
    run_case "$SB" "$o" SR-07c_timed_ban_json -- 203.0.113.30 --json
    run_case "$SB" "$o" SR-07d_permanent_json -- 203.0.113.31 --json
    run_case "$SB" "$o" SR-07e_escalated_json -- 203.0.113.32 --json
    run_case "$SB" "$o" SR-07f_interval_json -- 198.51.100.40 --json
    run_case "$SB" "$o" SR-07g_eperm_json NFT_MODE=eperm -- 192.0.2.30 --json
    run_case "$SB" "$o" SR-07h_lookuperr_json NFT_MODE=lookuperr -- 192.0.2.30 --json
    run_case "$SB" "$o" SR-08a_absent_json_nojq PATHMODE=nojq -- 192.0.2.30 --json
    run_case "$SB" "$o" SR-08b_timed_ban_json_nojq PATHMODE=nojq -- 203.0.113.30 --json
    run_case "$SB" "$o" SR-08c_eperm_json_nojq PATHMODE=nojq NFT_MODE=eperm -- 192.0.2.30 --json
    run_case "$SB" "$o" SR-09_json_output_undefined SR_NO_JSON_OUTPUT=1 -- 192.0.2.30 --json
    run_case "$SB" "$o" SR-10a_absent_nointeractive -- 192.0.2.30 --no-interactive
    run_case "$SB" "$o" SR-10b_timed_ban_nointeractive -- 203.0.113.30 --no-interactive
    run_case "$SB" "$o" SR-11a_invalid_human -- not-an-ip
    run_case "$SB" "$o" SR-11b_invalid_json -- not-an-ip --json
    run_case "$SB" "$o" SR-12a_feeds_cidr_ipv4 CORE_MODE=cidr -- 203.0.113.50
    run_case "$SB" "$o" SR-12b_feeds_cidr_ipv4_json CORE_MODE=cidr -- 203.0.113.50 --json
    run_case "$SB" "$o" SR-12c_feeds_cidr_ipv6 CORE_MODE=cidr -- 2001:db8::50
    run_case "$SB" "$o" SR-13a_cidr_query -- 192.0.2.0/24
    run_case "$SB" "$o" SR-13b_cidr_query_json -- 192.0.2.0/24 --json
    run_case "$SB" "$o" SR-14a_ipv6_human -- 2001:db8::10
    run_case "$SB" "$o" SR-14b_ipv6_json -- 2001:db8::10 --json
    run_case "$SB" "$o" SR-15a_geoban_human CORE_MODE=geo_de -- 192.0.2.30
    run_case "$SB" "$o" SR-15b_geoban_json CORE_MODE=geo_de -- 192.0.2.30 --json
    run_case "$SB" "$o" SR-16a_botguard_reply BG_MODE=reply -- 192.0.2.30
    run_case "$SB" "$o" SR-16b_botguard_down BG_MODE=down -- 192.0.2.30
    run_case "$SB" "$o" SR-17_well_known -- 1.1.1.1
    run_case "$SB" "$o" SR-18a_port_whitelisted -- 22
    run_case "$SB" "$o" SR-18b_port_not_whitelisted -- 8081
    run_case "$SB" "$o" SR-19a_no_query --
    run_case "$SB" "$o" SR-19b_help -- --help
}

if [[ "$MODE" == "capture" ]]; then
    mkdir -p "$CAPTURE_DIR"
    run_all "$tmp/sb1" "$CAPTURE_DIR"
    run_all "$tmp/sb2" "$tmp/second"
    diff -r "$CAPTURE_DIR" "$tmp/second" >/dev/null || fail "SR-00 capture is not deterministic (two runs differ)"
    echo "captured $(find "$CAPTURE_DIR" -name '*.rc' | wc -l) cases into $CAPTURE_DIR"
    exit 0
fi

[[ -f "$GOLDEN_DIR/BASE" ]] || fail "goldens missing: $GOLDEN_DIR/BASE"
run_all "$tmp/sb1" "$tmp/run1"
run_all "$tmp/sb2" "$tmp/run2"
diff -r "$tmp/run1" "$tmp/run2" >/dev/null || { diff -r "$tmp/run1" "$tmp/run2" | head -20 >&2; fail "SR-00 harness not deterministic: two runs differ"; }
pass "SR-00 harness deterministic (two runs identical)"

n=0; bad=0
for g in "$GOLDEN_DIR"/*.rc; do
    name="$(basename "$g" .rc)"; n=$((n + 1))
    for ext in stdout stderr rc; do
        if ! cmp -s "$GOLDEN_DIR/$name.$ext" "$tmp/run1/$name.$ext"; then
            echo "DIFF $name.$ext:" >&2
            diff "$GOLDEN_DIR/$name.$ext" "$tmp/run1/$name.$ext" | head -20 >&2 || true
            bad=$((bad + 1))
        fi
    done
done
# Every case the harness ran has a golden (no silent new case).
for r in "$tmp/run1"/*.rc; do
    [[ -f "$GOLDEN_DIR/$(basename "$r")" ]] || { echo "NO GOLDEN for $(basename "$r" .rc)" >&2; bad=$((bad + 1)); }
done
(( n >= 40 )) || fail "only $n golden cases found (want >= 40)"
(( bad == 0 )) || fail "$bad stdout/stderr/rc differences from the pre-extraction goldens ($(head -1 "$GOLDEN_DIR/BASE"))"
pass "SR-01..SR-19: $n cases byte-identical to the goldens of $(head -1 "$GOLDEN_DIR/BASE") (stdout, stderr, rc)"
echo "ALL PASS"
