#!/usr/bin/env bash
# =============================================================================
# NFTBan - Tests for v1.149.0 whitelist --static (permanent tier, WL-STATIC)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="cmd_whitelist_static_v149_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-06-04"
# meta:description="Tests for v1.149.0 nftban whitelist --static permanent tier. Asserts add --static writes whitelist.d/99-manual.conf with NO EXPIRES_AT (durable — the loader keeps no-EXPIRES_AT entries across rebuild), re-adding refreshes (no dup), remove --static drops the durable line, invalid IP rejected, ensure-header never clobbers an existing file, and the dispatcher routes --static/--ttl/default + the runtime-only warning correctly. Live-apply + survives-rebuild are lab integration tests."
# meta:input="None (self-contained sandbox)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,grep,awk,sed,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,grep,awk,sed,mktemp"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="cmd_whitelist_static_v149_test"
# meta:ta.owner="whitelist"
# meta:ta.module="whitelist-static"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
# Self-contained sandbox; no host contact; no root required. We extract the
# v1.149 --static functions (+ dispatcher) from cmd_whitelist.sh by name, patch
# out the `[[ $EUID -ne 0 ]]` root guards, redirect $_NFTBAN_MANUAL_WHITELIST_PATH
# to a tempfile, and stub the leaf helpers (validation, runtime remove, nftban CLI).
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../../../.." && pwd)
NFTBAN_LIB_DIR="${REPO_ROOT}/cli/lib/nftban"
export NFTBAN_LIB_DIR
WL_SRC="$NFTBAN_LIB_DIR/cli/cmd_whitelist.sh"

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT
MANUAL_FILE="$SANDBOX/99-manual.conf"

PASS=0
FAIL=0
FAILED_TESTS=()

assert_contains() {
    local haystack="$1" needle="$2" name="$3"
    if printf '%s' "$haystack" | grep -F -q -- "$needle"; then
        printf "  [PASS] %s\n" "$name"; PASS=$((PASS + 1))
    else
        printf "  [FAIL] %s\n         expected to contain: %s\n" "$name" "$needle"
        FAIL=$((FAIL + 1)); FAILED_TESTS+=("$name")
    fi
}
assert_not_contains() {
    local haystack="$1" needle="$2" name="$3"
    if printf '%s' "$haystack" | grep -F -q -- "$needle"; then
        printf "  [FAIL] %s\n         did NOT expect: %s\n" "$name" "$needle"
        FAIL=$((FAIL + 1)); FAILED_TESTS+=("$name")
    else
        printf "  [PASS] %s\n" "$name"; PASS=$((PASS + 1))
    fi
}
assert_eq() {
    local actual="$1" expected="$2" name="$3"
    if [[ "$actual" == "$expected" ]]; then
        printf "  [PASS] %s\n" "$name"; PASS=$((PASS + 1))
    else
        printf "  [FAIL] %s (expected '%s', got '%s')\n" "$name" "$expected" "$actual"
        FAIL=$((FAIL + 1)); FAILED_TESTS+=("$name")
    fi
}

# ---------------------------------------------------------------------------
# Harness: load the --static functions in a subshell with stubs.
# ---------------------------------------------------------------------------
static_env() {
    # Stubs (defined BEFORE eval so the real funcs call them):
    #  - validation: accept obvious IPv4/IPv6/CIDR, reject garbage.
    #  - runtime remove: no-op success (no nft/daemon in sandbox).
    #  - nftban CLI: absent (command -v nftban → false → reload skipped).
    cat <<'STUBS'
nftban_validate_ip()   { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { [[ "$1" == *:* && "$1" =~ ^[0-9a-fA-F:]+$ ]]; }; }
nftban_validate_cidr() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || { [[ "$1" == *:* && "$1" =~ ^[0-9a-fA-F:]+/[0-9]{1,3}$ ]]; }; }
nftban_whitelist_remove_ip() { return 0; }
STUBS
    # Extract the v1.149 --static block (path var + 3 functions), patch the EUID guard.
    awk '/^_NFTBAN_MANUAL_WHITELIST_PATH=/{c=1} /^# List whitelisted IPs/{c=0} c{print}' "$WL_SRC" \
        | sed -E 's@\[\[ \$EUID -ne 0 \]\]@[[ 1 -eq 0 ]]@g'
    printf '_NFTBAN_MANUAL_WHITELIST_PATH=%q\n' "$MANUAL_FILE"
}

call_add_static()    { ( set +e; eval "$(static_env)"; nftban_whitelist_add_static_ip "$@" ); }
call_remove_static() { ( set +e; eval "$(static_env)"; nftban_whitelist_remove_static_ip "$@" ); }

echo "================================================="
echo "v1.149.0 whitelist --static (WL-STATIC) test suite"
echo "================================================="

# ---------------------------------------------------------------------------
# T1: add --static creates 99-manual.conf with header + entry, NO EXPIRES_AT
# ---------------------------------------------------------------------------
echo; echo "[T1] add --static creates durable file with NO EXPIRES_AT"
rm -f "$MANUAL_FILE"
T1_OUT=$(call_add_static 192.0.2.122 2>&1)
assert_contains "$T1_OUT" "PERMANENT whitelist"                       "T1.1 stdout confirms permanent"
assert_contains "$T1_OUT" "LIVE application could NOT be verified"                          "T1.2 live-apply stated"
assert_contains "$T1_OUT" "Durable entry written"                 "T1.2b durability stated (BUG-2: survives reload)"
[[ -f "$MANUAL_FILE" ]] && { printf "  [PASS] %s\n" "T1.3 file created"; PASS=$((PASS+1)); } \
                        || { printf "  [FAIL] %s\n" "T1.3 file created"; FAIL=$((FAIL+1)); FAILED_TESTS+=("T1.3"); }
T1C=$(cat "$MANUAL_FILE" 2>/dev/null || true)
assert_contains "$T1C" "Permanent Whitelist (99-manual.conf)"         "T1.4 header present"
assert_contains "$T1C" "192.0.2.122"                               "T1.5 IP present"
assert_contains "$T1C" "ADDED_BY=nftban-whitelist-static"            "T1.6 traceability tag"
assert_not_contains "$T1C" "EXPIRES_AT"                              "T1.7 NO EXPIRES_AT (durable — loader keeps it across rebuild)"

# ---------------------------------------------------------------------------
# T2: re-add same IP → refresh (exactly one entry, no duplicate)
# ---------------------------------------------------------------------------
echo; echo "[T2] re-add same IP → refresh (no duplicate)"
call_add_static 192.0.2.122 >/dev/null 2>&1 || true
T2C=$(cat "$MANUAL_FILE" 2>/dev/null || true)
T2N=$(printf '%s\n' "$T2C" | grep -c "^192\.0\.2\.122" || true)
assert_eq "$T2N" "1"                                                 "T2.1 exactly one entry for IP"

# ---------------------------------------------------------------------------
# T3: IPv6 + CIDR accepted as durable entries
# ---------------------------------------------------------------------------
echo; echo "[T3] IPv6 + CIDR durable entries"
call_add_static 2001:db8::1 >/dev/null 2>&1 || true
call_add_static 10.0.0.0/24 >/dev/null 2>&1 || true
T3C=$(cat "$MANUAL_FILE" 2>/dev/null || true)
assert_contains "$T3C" "2001:db8::1"                                 "T3.1 IPv6 entry present"
assert_contains "$T3C" "10.0.0.0/24"                                 "T3.2 CIDR entry present"
assert_not_contains "$T3C" "EXPIRES_AT"                              "T3.3 still no EXPIRES_AT anywhere"

# ---------------------------------------------------------------------------
# T4: invalid IP rejected (no write)
# ---------------------------------------------------------------------------
echo; echo "[T4] invalid IP rejected"
T4_OUT=$(call_add_static not-an-ip 2>&1 || true)
assert_contains "$T4_OUT" "Invalid IP/CIDR"                          "T4.1 invalid IP rejected"
T4C=$(cat "$MANUAL_FILE" 2>/dev/null || true)
assert_not_contains "$T4C" "not-an-ip"                               "T4.2 garbage not written"

# ---------------------------------------------------------------------------
# T5: remove --static drops the durable line (not resurrected on reload)
# ---------------------------------------------------------------------------
echo; echo "[T5] remove --static drops the durable entry"
T5_OUT=$(call_remove_static 192.0.2.122 2>&1)
assert_contains "$T5_OUT" "Removed 192.0.2.122 from the PERMANENT" "T5.1 stdout confirms removal"
T5C=$(cat "$MANUAL_FILE" 2>/dev/null || true)
assert_not_contains "$T5C" "192.0.2.122"                          "T5.2 durable line gone (won't resurrect on rebuild)"
assert_contains "$T5C" "2001:db8::1"                                "T5.3 other entries untouched"

# ---------------------------------------------------------------------------
# T6: remove --static on absent IP → INFO not-found (idempotent)
# ---------------------------------------------------------------------------
echo; echo "[T6] remove --static on absent IP → INFO"
T6_OUT=$(call_remove_static 203.0.113.9 2>&1)
assert_contains "$T6_OUT" "not found"                               "T6.1 absent IP reported, no error"

# ---------------------------------------------------------------------------
# T7: ensure-header NEVER clobbers an existing (operator/shipped) file
# ---------------------------------------------------------------------------
echo; echo "[T7] ensure-header preserves an existing file"
rm -f "$MANUAL_FILE"
printf '# operator hand-written\n198.51.100.7  # ADDED_BY=operator\n' > "$MANUAL_FILE"
call_add_static 192.0.2.50 >/dev/null 2>&1 || true
T7C=$(cat "$MANUAL_FILE" 2>/dev/null || true)
assert_contains "$T7C" "198.51.100.7"                              "T7.1 pre-existing operator entry preserved"
assert_contains "$T7C" "192.0.2.50"                               "T7.2 new entry appended"
assert_not_contains "$T7C" "Permanent Whitelist (99-manual.conf)"  "T7.3 canonical header NOT injected over existing file"

# ---------------------------------------------------------------------------
# T8: dispatcher routing — --static / --ttl / default / remove --static
# ---------------------------------------------------------------------------
echo; echo "[T8] dispatcher routes flags correctly"
dispatch_env() {
    cat <<'DSTUBS'
nftban_whitelist_add_ip()         { echo "ROUTE_ADD_RUNTIME $1"; return 0; }
nftban_whitelist_add_static_ip()  { echo "ROUTE_ADD_STATIC $1"; return 0; }
nftban_whitelist_remove_ip()      { echo "ROUTE_REMOVE_RUNTIME $1"; return 0; }
nftban_whitelist_remove_static_ip(){ echo "ROUTE_REMOVE_STATIC $1"; return 0; }
nftban_whitelist_usage()          { echo "ROUTE_USAGE"; return 0; }
nftban_whitelist_list()           { echo "ROUTE_LIST"; return 0; }
_nftban_wl_warn_still_stored()    { echo "STORED_CHECK $1"; }
DSTUBS
    awk '/^nftban_cmd_whitelist\(\)/{c=1} c{print} /^}/{if(c){c=0}}' "$WL_SRC"
}
call_dispatch() { ( set +e; eval "$(dispatch_env)"; nftban_cmd_whitelist "$@" ); }

T8A=$(call_dispatch add --static 1.2.3.4 2>&1)
assert_contains "$T8A" "ROUTE_ADD_STATIC 1.2.3.4"                  "T8.1 add --static → static writer"
T8B=$(call_dispatch add 1.2.3.4 2>&1)
assert_contains "$T8B" "ROUTE_ADD_RUNTIME 1.2.3.4"                "T8.2 default add → runtime writer"
assert_contains "$T8B" "RUNTIME whitelist only"                   "T8.3 default add prints honest runtime-only warning"
T8C=$(call_dispatch remove --static 1.2.3.4 2>&1)
assert_contains "$T8C" "ROUTE_REMOVE_STATIC 1.2.3.4"             "T8.4 remove --static → static remover"
T8D=$(call_dispatch remove 1.2.3.4 2>&1)
assert_contains "$T8D" "ROUTE_REMOVE_RUNTIME 1.2.3.4"            "T8.5 default remove → runtime remover"
T8E=$(call_dispatch add --static --ttl 30m 1.2.3.4 2>&1 || true)
assert_contains "$T8E" "mutually exclusive"                       "T8.6 --static + --ttl rejected"
T8F=$(call_dispatch add 2>&1 || true)
assert_contains "$T8F" "Usage: nftban whitelist add"             "T8.7 add with no IP shows usage"

assert_contains "$T8C" "STORED_CHECK 1.2.3.4"                     "T8.8 remove --static checks the other files"
assert_contains "$T8D" "STORED_CHECK 1.2.3.4"                     "T8.9 default remove checks the stored files"

# ---------------------------------------------------------------------------
# T9 (v1.241): after a removal, an entry still stored in whitelist.d is named with the command that
# removes it; "Removed" alone was false assurance, because the next sync restored the address.
# ---------------------------------------------------------------------------
echo; echo "[T9] an entry still stored in a file is named"
stored() { ( set +e -o pipefail; eval "$(static_env)"; eval "$(awk '/^_nftban_wl_warn_still_stored\(\)/{c=1} c{print} c&&/^}/{exit}' "$WL_SRC")"; _nftban_wl_warn_still_stored "$1"; echo "RC=$?" ) 2>&1; }
in_file() { rm -f "$SANDBOX"/*.conf; printf '%b' "$2" > "$SANDBOX/$1"; }
in_file 99-manual.conf '192.0.2.21  # ADDED_BY=x\n'
T9A=$(stored 192.0.2.21)
assert_contains "$T9A" "192.0.2.21 is still stored in $SANDBOX/99-manual.conf" "T9.1 static entry named"
assert_contains "$T9A" "nftban whitelist remove --static 192.0.2.21"           "T9.2 its command"
assert_contains "$T9A" "RC=0"                                                  "T9.3 exit code unchanged"
in_file 99-management.conf '2001:DB8::21\n'
assert_contains "$(stored 2001:db8::21)" "nftban whitelist management remove 2001:db8::21" "T9.4 management entry, IPv6, other letter case"
in_file 00-session.conf '192.0.2.0/28  # EXPIRES_AT=2999-01-01T00:00:00Z  REASON=x\n'
assert_contains "$(stored 192.0.2.0/28)" "nftban firewall whitelist-session remove 192.0.2.0/28" "T9.5 live session entry, CIDR"
in_file 00-session.conf '192.0.2.21  # EXPIRES_AT=2001-01-01T00:00:00Z  REASON=x\n'
assert_eq "$(stored 192.0.2.21)" "RC=0"                                        "T9.6 expired session entry is not reported"
in_file 50-site.conf '192.0.2.21\n'
assert_contains "$(stored 192.0.2.21)" "delete the line in that file"          "T9.7 another file"
in_file 99-manual.conf '# 192.0.2.21\n192.0.2.210\n198.51.100.1 # was 192.0.2.21\n'
assert_eq "$(stored 192.0.2.21)" "RC=0"                                        "T9.8 comments and longer addresses do not match"
# A stand-in for the range check of nftban-core: 192.0.2.16/28 and 2001:db8:21::/64 contain the two addresses.
cat > "$SANDBOX/cov" <<'COV'
#!/bin/bash
r=$(cat); m='["x"]'
case "$r" in *'"192.0.2.21"'*'"192.0.2.16/28"'*|*'"2001:db8:21::9"'*'"2001:db8:21::/64"'*) m='[]' ;; esac
printf '{"missing_from_kernel":%s,"extra_in_kernel":["x"],"bad_baseline":[]}\n' "$m"
exit 1   # as nftban-core does when the network is wider than the address
COV
chmod 755 "$SANDBOX/cov"; export NFTBAN_CORE_BIN="$SANDBOX/cov"
in_file 99-manual.conf '198.51.100.0/24\n192.0.2.16/28  # ADDED_BY=x\n'
T9N=$(stored 192.0.2.21)
assert_contains "$T9N" "192.0.2.21 is inside the network 192.0.2.16/28, which is still stored in $SANDBOX/99-manual.conf" "T9.9 a stored network that contains the address is named"
assert_contains "$T9N" "remove the whole network there: nftban whitelist remove --static 192.0.2.16/28" "T9.10 its command names the network"
assert_not_contains "$T9N" "198.51.100.0/24"                                   "T9.11 another network is not named"
in_file 99-management.conf '2001:db8:21::/64\n'
assert_contains "$(stored 2001:db8:21::9)" "nftban whitelist management remove 2001:db8:21::/64" "T9.12 IPv6 network, management entry"
in_file 00-session.conf '192.0.2.16/28  # EXPIRES_AT=2001-01-01T00:00:00Z  REASON=x\n'
assert_eq "$(stored 192.0.2.21)" "RC=0"                                        "T9.13 expired network is not reported"
in_file 99-manual.conf '0.0.0.0/0\n198.51.100.0/24\n'
assert_eq "$(stored 192.0.2.21)" "RC=0"                                        "T9.14 no network contains it: no warning"
unset NFTBAN_CORE_BIN
rm -f "$SANDBOX"/*.conf

echo; echo "[T11] the live lists: every element, and UNKNOWN instead of empty"
mkdir -p "$SANDBOX/bin"
cat > "$SANDBOX/bin/nft" <<'NFT'
#!/bin/sh
[ "$NFT_MODE" = fail ] && exit 1
case "$*" in
    *whitelist_ipv4*) printf 'table ip nftban {\n\tset whitelist_ipv4 {\n\t\telements = { 192.0.2.1, 192.0.2.2 timeout 30m expires 29m,\n\t\t\t     192.0.2.3 }\n\t}\n}\n' ;;
    *) printf 'table ip6 nftban {\n\tset x {\n\t\ttype ipv6_addr\n\t}\n}\n' ;;
esac
NFT
printf '#!/bin/sh\nexit 0\n' > "$SANDBOX/bin/ip"; chmod 755 "$SANDBOX/bin/nft" "$SANDBOX/bin/ip"
wl_list() { NFT_MODE="$1" PATH="$SANDBOX/bin:$PATH" bash -c 'set -Eeuo pipefail; trap "echo ERR_TRAP" ERR
    source "$NFTBAN_LIB_DIR/cli/cmd_whitelist.sh" >/dev/null 2>&1; nftban_whitelist_list "${@:2}"' _ "$@" 2>&1; }
T11=$(wl_list ok || true)
for a in 192.0.2.1 192.0.2.2 192.0.2.3; do assert_contains "$T11" "$a" "T11.1 $a listed (nft wraps the list)"; done
assert_contains "$T11" "(empty)"                       "T11.2 a set that was read and has no entry: empty"
assert_not_contains "$T11" "ERR_TRAP"                  "T11.3 no script error on a host without a global address"
assert_not_contains "$T11" "Script failed"             "T11.3b no error banner"
T11F=$(wl_list fail || true)
assert_contains "$T11F" "UNKNOWN"                      "T11.4 unreadable set: UNKNOWN"
assert_not_contains "$T11F" "(empty"                   "T11.5 unreadable set is never called empty"
assert_contains "$(wl_list ok --json || true)" '"192.0.2.3"' "T11.6 --json has every element"
nft_list() { NFT_MODE="$1" PATH="$SANDBOX/bin:$PATH" bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_list.sh" >/dev/null 2>&1; nftban_cmd_list "$2"' _ "$@" 2>&1; }
for k in whitelist banned; do
    o=$(nft_list fail "$k" || true)
    assert_contains "$o" "Entries: UNKNOWN"            "T11.7 list $k, unreadable: UNKNOWN"
    assert_not_contains "$o" "No IPs found"            "T11.8 list $k, unreadable: never 'No IPs found'"
done
assert_contains "$(nft_list ok whitelist || true)" "Entries: 3 (" "T11.9 list whitelist, readable: counted"

echo; echo "[T12] a live set that cannot be read is reported as such, with a non-zero exit"
rc=0; T12=$(wl_list fail --json) || rc=$?
assert_eq "$rc" "2"                                    "T12.1 --json, unreadable: exit 2"
assert_eq "$(jq -c '.whitelist_state' <<< "$T12")" '{"ipv4":"unreadable","ipv6":"unreadable"}' "T12.2 --json says unreadable"
assert_eq "$(jq -c '[has("implicit"), .whitelist]' <<< "$T12")" '[true,{"ipv4":[],"ipv6":[]}]' "T12.3 the existing keys are kept"
rc=0; T12=$(wl_list ok --json) || rc=$?
assert_eq "$rc $(jq -c '.whitelist_state' <<< "$T12")" '0 {"ipv4":"ok","ipv6":"ok"}' "T12.4 --json, readable: exit 0, ok"
# A stand-in for the coverage check: expected minus kernel.
cat > "$SANDBOX/bin/core" <<'CORE'
#!/bin/bash
jq -c '{missing_from_kernel: (.baseline - .kernel)}'
CORE
chmod 755 "$SANDBOX/bin/core"
mg_status() { NFT_MODE="$1" PATH="$SANDBOX/bin:$PATH" NFTBAN_CORE_BIN="$SANDBOX/bin/core" bash -c '
    source "$NFTBAN_LIB_DIR/cli/cmd_whitelist.sh" >/dev/null 2>&1; _NFTBAN_MGMT_WHITELIST_PATH="$1"
    rc=0; nftban_whitelist_mgmt_status || rc=$?; echo "RC=$rc"' _ "$SANDBOX/mgmt.conf" 2>&1; }
printf '192.0.2.1\n2001:db8::31\n' > "$SANDBOX/mgmt.conf"
T12=$(mg_status fail || true)
assert_contains "$T12" "UNKNOWN  192.0.2.1 (could not read the firewall"    "T12.5 management status, IPv4, unreadable: UNKNOWN"
assert_contains "$T12" "UNKNOWN  2001:db8::31 (could not read the firewall" "T12.6 management status, IPv6, unreadable: UNKNOWN"
assert_not_contains "$T12" "MISSING"                   "T12.7 never MISSING"
assert_not_contains "$T12" "lockout risk"              "T12.8 no lockout warning"
assert_contains "$T12" "RC=2"                          "T12.9 exit 2"
[[ $EUID -eq 0 ]] || assert_contains "$T12" "run from a root shell" "T12.10 an operator is told how to read it"
T12=$(mg_status ok || true)
assert_contains "$T12" "PRESENT  192.0.2.1"            "T12.11 readable: a live entry is PRESENT"
assert_contains "$T12" "MISSING  2001:db8::31"         "T12.12 readable: a missing entry is still MISSING"
assert_contains "$T12" "RC=1"                          "T12.13 exit 1 as before"

echo; echo "[T10] advice that promises permanence uses --static"
for f in cli/cmd_search.sh cli/cmd_list.sh core/nftban_system_ip.sh; do
    assert_eq "$(grep -qF "nftban whitelist add --static" "$NFTBAN_LIB_DIR/$f" && echo yes || echo no)" "yes" "T10 $f names the permanent form"
    assert_not_contains "$(grep -A1 -F 'permanent protection' "$NFTBAN_LIB_DIR/$f" || true)" "nftban whitelist add" "T10 $f does not call the runtime form permanent"
done
assert_not_contains "$(grep -A1 -F 'durable protection' "$REPO_ROOT/docs/operator/FALSE_POSITIVE_AND_RECOVERY_DRILL.md" || true)" "protection" "T10 recovery drill"
assert_eq "$(grep -qF "nftban whitelist add --static YOUR.MANAGEMENT.IP" "$REPO_ROOT/README.md" && echo yes || echo no)" "yes" "T10 README first step"
for f in cli/cmd_search.sh cli/cmd_setup.sh; do
    assert_eq "$(grep -cE 'nftban port add [^ ]+ (tcp|udp|both)( *#| *\(|"|$)' "$NFTBAN_LIB_DIR/$f" || true)" "0" "T10 $f: port add advice has a direction"
done

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo; # ---------------------------------------------------------------------------
# K11 (audit, v1.235; owner 2026-10-08): runtime `whitelist add` keeps its meaning (a whitelisted IP
# loses its NFTBan ban), but the whitelist is added and CONFIRMED FIRST; a failed or unconfirmed
# whitelist never leaves the IP without its ban. Drives the REAL nftban_whitelist_add_ip.
# ---------------------------------------------------------------------------
echo ""
echo "--- K11 runtime add: whitelist first, ban removed only after it is confirmed ---"
K11LIB="$SANDBOX/k11lib"; K11LOG="$SANDBOX/k11.log"
mkdir -p "$K11LIB/bin"
printf '#!/bin/sh\necho "UNBAN $2" >> "%s"\nexit 0\n' "$K11LOG" > "$K11LIB/bin/nftban-core"; chmod +x "$K11LIB/bin/nftban-core"
k11(){  # IPC_RC WL_PRESENT -> runs `nftban_whitelist_add_ip 198.51.100.9` on an IP banned in blacklist_manual_ipv4
    : > "$K11LOG"
    ( set +e
      export NFTBAN_LIB_DIR="$K11LIB" K11LOG IPC_RC="$1" WL_PRESENT="$2"
      nftban_validate_ip()   { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
      nftban_validate_cidr() { return 1; }
      nftban_ipc_check_or_emergency() { return 0; }
      nft_ipc_add_element() { echo "IPC_ADD ${2-} ${3-}" >> "$K11LOG"; return "$IPC_RC"; }
      nft() {   # like nft itself: the arguments are JOINED (the product passes "ip nftban" as one word
                # under the dispatcher IFS); only `get element ... <set> {...}` is reached
          local IFS=' '; local a=" $* "
          case "$a" in
              *" blacklist_manual_ipv4 "*) return 0 ;;
              *" whitelist_ipv4 "*) [[ "$WL_PRESENT" == 1 ]] && return 0; return 1 ;;
              *) return 1 ;;
          esac
      }
      # v1.241 row 1006: a non-root caller reads the same two facts from the daemon instead of
      # nft; the stubs answer exactly as the nft stub does, so K11 holds for any EUID.
      nft_ipc_check() { return 0; }   # 198.51.100.9 is banned (blacklist_manual_ipv4)
      nft_ipc_whitelist_state() { [[ "$WL_PRESENT" == 1 ]] && echo present || echo absent; }
      eval "$(awk '/^_nftban_wl_reject_overbroad\(\) \{/{c=1} c{print} c&&/^}/{exit}' "$WL_SRC")"
      eval "$(awk '/^nftban_whitelist_add_ip\(\) \{/{c=1} c{print} c&&/^}/{exit}' "$WL_SRC")"
      nftban_whitelist_add_ip 198.51.100.9
    ) 2>&1
}
rc=0; out=$(k11 1 0) || rc=$?
assert_not_contains "$(cat "$K11LOG")" "UNBAN" "K11a whitelist add FAILED -> the ban is not removed"
assert_contains "$out" "its ban is KEPT" "K11a failure message says the ban is kept"
out=$(k11 0 1) || true
assert_eq "$(grep -n -m1 'IPC_ADD' "$K11LOG" | cut -d: -f1) < $(grep -n -m1 'UNBAN' "$K11LOG" | cut -d: -f1)" "1 < 2" "K11b confirmed whitelist -> ban removed AFTER the whitelist add (order)"
assert_contains "$out" "NOT restored when the whitelist ends" "K11b output says what was removed and that it is not restored"
out=$(k11 0 0) || true
assert_not_contains "$(cat "$K11LOG")" "UNBAN" "K11c whitelist not confirmed in the kernel -> ban KEPT"
: "$rc"

echo "================================================="
echo "Results: PASS=$PASS  FAIL=$FAIL"
if [[ $FAIL -gt 0 ]]; then
    echo "Failed tests:"; for t in "${FAILED_TESTS[@]}"; do echo "  - $t"; done
    exit 1
fi
echo "All tests passed."
exit 0
