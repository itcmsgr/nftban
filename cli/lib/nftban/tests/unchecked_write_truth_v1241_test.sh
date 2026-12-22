#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - a command whose write was refused does not report success
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="unchecked_write_truth_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="geoban enable/disable, whitelist-system add and flush feeds/geoban/blacklist/whitelist/ddos/all: when the file or the set was not changed, exit non-zero, no success line. Found in the RC1 acceptance as an operator without root. In-memory stubs, reserved documentation addresses, no traffic, no firewall change."
# meta:input="cmd_geoban.sh, cmd_flush.sh, nftban_system_ip.sh (repo)"
# meta:output="PASS/FAIL lines"
# meta:depends="bash"
# meta:inventory.files="cli/lib/nftban/cli/cmd_geoban.sh,cli/lib/nftban/cli/cmd_flush.sh,cli/lib/nftban/core/nftban_system_ip.sh"
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="unchecked_write_truth_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-dispatch"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="policy-gates"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)" || exit 2
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1"; sed 's/^/      /' "$T/out"; }
has() { grep -qiE -- "$1" "$T/out"; }

# --- geoban: the shared writer refuses, as it does for an operator without root
geo() { # <write rc> <action>
    rm -rf "${T:?}/etc"; mkdir -p "$T/etc/conf.d/geoban"; printf 'GEOBAN_ENABLED="true"\n' > "$T/etc/conf.d/geoban/main.conf.local"
    NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_NO_BANNER=1 WRC="$1" ACT="$2" bash -c '
        source "$NFTBAN_LIB_DIR/cli/cmd_geoban.sh" || exit 99
        nftban_prereq_check_geoban() { :; }; nftban_prereq_satisfied() { return 0; }
        nftban_atomic_write() { [[ "$WRC" == 0 ]] || { cat >/dev/null; echo "REFUSED" >&2; return 1; }; cat > "$1"; }
        "nftban_geoban_$ACT"' > "$T/out" 2>&1; RC=$?
}
for a in enable disable; do
    geo 1 "$a"
    if [[ $RC -eq 1 ]] && has "was not ${a}d" && ! has "module ${a}d" && ! has "saved to"; then ok "geoban $a refused: exit 1, no success line"; else no "geoban $a refused rc=$RC"; fi
    geo 0 "$a"
    if [[ $RC -eq 0 ]] && has "module ${a}d"; then ok "geoban $a written: exit 0"; else no "geoban $a written rc=$RC"; fi
done

# --- whitelist-system: append refused
wls() { # <append rc>
    rm -rf "$T/wl"; mkdir -p "$T/wl"; echo "# list" > "$T/wl/00-system.conf"
    WRC="$1" F="$T/wl/00-system.conf" bash -c '
        eval "$(sed -n "/^nftban_is_ip_in_whitelist_file()/,/^}/p;/^nftban_add_system_ip()/,/^}/p" "$1")"
        NFTBAN_WHITELIST_SYSTEM="$F"
        nftban_atomic_append() { [[ "$WRC" == 0 ]] || { cat >/dev/null; return 1; }; cat >> "$1"; }
        nftban_is_ip_in_whitelist_set() { return 0; }
        nftban_add_system_ip 192.0.2.10 test' _ "$LIB/core/nftban_system_ip.sh" > "$T/out" 2>&1; RC=$?
}
wls 1; if [[ $RC -eq 1 ]] && has "Not whitelisted: 192.0.2.10" && ! has "ADD\] Whitelisted"; then ok "system whitelist refused: exit 1"; else no "system whitelist refused rc=$RC"; fi
wls 0; if [[ $RC -eq 0 ]] && ! has "FAIL"; then ok "system whitelist written: exit 0"; else no "system whitelist written rc=$RC"; fi

# --- whitelist-system sync: the addresses are already in the file. Root changes nothing: no "[ADD]".
# An operator cannot write: an error, exit 1, no "Protected: N".
wsync() { # <EUID> <file> <set: 0 readable and holds it, 1 not>
    E="$1" F="$2" INSET="$3" bash -c '
        eval "$(sed -n "/^nftban_is_ip_in_whitelist_file()/,/^}/p;/^nftban_add_system_ip()/,/^}/p;/^nftban_whitelist_system_sync()/,/^}/p" "$1" | sed "s/\$EUID/\$E/g")"
        NFTBAN_WHITELIST_SYSTEM="$F"
        nftban_atomic_append() { cat >> "$1"; }
        nftban_is_ip_in_whitelist_set() { return "$INSET"; }
        nftban_whitelist_line_is_ownership_only() { [[ "$2" == *"Server interface"* ]]; }
        nftban_get_interface_ips() { echo 192.0.2.10; }
        nftban_remove_from_blacklists() { return 1; }
        nft() { return 1; }; systemctl() { return 1; }
        nftban_whitelist_system_sync --quick' _ "$LIB/core/nftban_system_ip.sh" > "$T/out" 2>&1; RC=$?
}
rm -rf "$T/wl"; mkdir -p "$T/wl"; printf '127.0.0.1\n::1\n192.0.2.10\n' > "$T/wl/00-system.conf"
wsync 0 "$T/wl/00-system.conf" 0
if [[ $RC -eq 0 ]] && ! has "\[ADD\]" && has "Already recorded: 192.0.2.10" && has "Already whitelisted: 127.0.0.1"; then ok "whitelist sync, all stored: no [ADD], exit 0"; else no "whitelist sync, all stored rc=$RC"; fi
wsync 0 "$T/wl/00-system.conf" 1
if [[ $RC -eq 0 ]] && ! has "\[ADD\]" && has "Already stored: 127.0.0.1"; then ok "whitelist sync, stored but not live: no [ADD]"; else no "whitelist sync, stored but not live rc=$RC"; fi
printf '127.0.0.1\n' > "$T/wl/00-system.conf"; wsync 0 "$T/wl/00-system.conf" 0
if [[ $RC -eq 0 ]] && has "\[ADD\] Whitelisted: ::1" && has "\[ADD\] Recorded: 192.0.2.10" && ! has "\[ADD\].*127.0.0.1"; then ok "whitelist sync: [ADD] only for the new addresses"; else no "whitelist sync, new addresses rc=$RC"; fi
wsync 1000 "$T/none/00-system.conf" 1
if [[ $RC -eq 1 ]] && has "nothing was changed" && ! has "\[ADD\]|Protected:"; then ok "whitelist sync as an operator: exit 1, nothing claimed"; else no "whitelist sync as an operator rc=$RC"; fi

# --- flush: the daemon or the kernel refuses, or the temporary file cannot be made
flush() { # <ipc rc> <writers dir> <function> args...
    local irc="$1" wd="$2"; shift 2
    IRC="$irc" NFTBAN_WRITERS_DIR="$wd" bash -c '
        f="$1"; shift
        eval "$(sed -n "/^_flush_[a-z_]*() {/,/^}/p;/^_confirm_flush() {/,/^}/p" "$f")"
        NFTBAN_TABLE_IPV4="ip nftban"; NFTBAN_TABLE_IPV6="ip6 nftban"; NFTBAN_CONFIG_DIR="$NFTBAN_WRITERS_DIR/none"
        _flush_check_daemon() { return 0; }
        _flush_set_via_ipc() { return "$IRC"; }
        _flush_setcount() { echo 3; }
        nftban_count_sum() { echo 6; }
        _restore_system_whitelist() { echo restored; return 0; }
        timeout() { return 0; }
        "$@"' _ "$LIB/cli/cmd_flush.sh" "$@" > "$T/out" 2>&1; RC=$?
}
for c in "_flush_blacklist true false all" "_flush_whitelist true false" "_flush_ddos true false" "_flush_all true false"; do
    IFS=' ' read -r -a w <<< "$c"
    flush 1 "$T" "${w[@]}"
    if [[ $RC -eq 1 ]] && has "INCOMPLETE" && ! has "flush complete"; then ok "${w[0]} refused: exit 1, incomplete"; else no "${w[0]} refused rc=$RC"; fi
    flush 0 "$T" "${w[@]}"
    if [[ $RC -eq 0 ]] && has "flush complete" && ! has "INCOMPLETE"; then ok "${w[0]} done: exit 0"; else no "${w[0]} done rc=$RC"; fi
done
flush 1 "$T" _flush_all true false
if has "restored"; then ok "a refused flush all still restores the system whitelist"; else no "flush all: whitelist not restored"; fi

# feeds and geoban: a refused delete and a missing temporary file both end in _flush_incomplete
for k in feeds geoban; do
    body="$(sed -n "/^_flush_$k() {/,/^}/p" "$LIB/cli/cmd_flush.sh")"
    n1=$(grep -c "_flush_incomplete $k" <<< "$body"); n2=$(grep -c 'may not exist in set' <<< "$body") || true
    : > "$T/out"
    if [[ "$n1" == 3 && "$n2" == 0 ]]; then ok "flush $k: temporary file v4, v6 and delete are checked"; else no "flush $k: $n1 checks, $n2 old texts"; fi
done

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
