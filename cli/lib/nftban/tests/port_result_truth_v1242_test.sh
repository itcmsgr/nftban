#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: the last line of the port commands is true for the firewall
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="port_result_truth_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="port_result_truth_v1242_test"
# meta:ta.owner="firewall"
# meta:ta.module="ports"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="180"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="M133, B1-061, QA3-082 and two sentences of B1-107. port add, remove and block, port allow remove and port allow flush with answers of nftband from a stub: 'now active', 'now blocked' and 'BLOCKED by' stand only where every asked set was changed. A failed write names set and family and ends with 1; a kept port, a stopped nftband, an unreadable template and a table that is not loaded say what is open; port block that did not block ends with 1; a port of an enabled panel profile names the profile; the per-IP commands with a stopped nftband say that the access is still open and end with 1. The real cmd_port.sh and nft_ipc.sh; no firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_port.sh,cli/lib/nftban/lib/nft_ipc.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
R="${NFTBAN_TEST_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"; L="$R/cli/lib/nftban"
command -v jq >/dev/null || { echo "NOT_EXECUTED: jq missing (precondition, not a verdict)"; exit 2; }
P=0; F=0
ok(){ P=$((P+1)); echo "  [PASS] $1"; }
no(){ F=$((F+1)); echo "  [FAIL] $1"; }
W="$(mktemp -d)" || exit 1; trap 'rm -rf -- "$W"' EXIT
for f in "$L"/*; do mkdir -p "$W/lib"; ln -s "$f" "$W/lib/"; done
mkdir -p "$W/tpl" "$W/log"; cp "$R/install/nftables/nftables.conf.tpl" "$W/tpl/"
rm -f "$W/lib/templates"; ln -s "$W/tpl" "$W/lib/templates"
# The shipped function; only its root check is set to "privileged" (the test runs as any user).
cat > "$W/run.sh" <<'EOF'
source "$NFTBAN_LIB_DIR/lib/nft_ipc.sh"; source "$NFTBAN_LIB_DIR/cli/cmd_port.sh"
eval "$(declare -f nftban_cmd_port | sed -E 's@\[\[ \$EUID -ne 0 \]\]@[[ 1 -eq 0 ]]@')"
nft(){ [[ "$MODE" != notable ]]; }; nftban_cmd_firewall(){ :; }; nftban_detect_ssh_ports(){ echo 22; }
nft_ipc_is_daemon_running(){ [[ "$MODE" != stop ]]; }
nft_ipc_request(){ [[ "$MODE" != fail ]] && { echo '{"success":true}'; return 0; }; echo '{"success":false,"error":"not changed: IPv6 tcp_ports_in: refused"}'; }
nft_ipc_flush_set(){ [[ "$MODE" != fail || "$1 $2" != "ip6 nftban port_allow_udp_ipv6" ]]; }
set -Eeuo pipefail; IFS=$'\n\t'
rc=0; nftban_cmd_port "$@" || rc=$?; exit "$rc"
EOF
run(){ # <mode> <arguments>: MODE ok | fail (IPv6 not written) | stop | notable | notpl
    local mode="$1"; shift
    rm -rf "${W:?}/etc" "${W:?}/data"; mkdir -p "$W/etc/conf.d" "$W/etc/ports.d" "$W/etc/access.d" "$W/etc/conf.d/panels/plesk" "$W/data/panels"
    printf '8080/T/I\n443/T/I\n8443/T/I\n9500/T/IO\n' > "$W/etc/ports.d/90-custom.conf"; echo '9500/T/I' > "$W/etc/ports.d/00-system.conf"
    [[ -z "${LINES_MORE:-}" ]] || printf '%s\n' "$LINES_MORE" >> "$W/etc/ports.d/90-custom.conf"
    [[ -z "${KEEP_MORE:-}" ]] || printf '%s\n' "$KEEP_MORE" >> "$W/etc/ports.d/00-system.conf"
    echo '8080|192.0.2.7|tcp|0' > "$W/etc/access.d/port_allow.conf"
    echo 'NFTBAN_PLESK_TCP_IN="25,8440-8450" # web' > "$W/etc/conf.d/panels/plesk/main.conf"
    printf '# state\nplesk=%s\n' "${PANEL:-enabled}" > "$W/data/panels/enabled.conf"
    [[ -z "${SWITCH:-}" ]] || echo "NFTBAN_ENABLED=\"$SWITCH\"" > "$W/etc/conf.d/services.conf.local"
    if [[ "$mode" == notpl ]]; then rm -f "$W/tpl/nftables.conf.tpl"; else cp "$R/install/nftables/nftables.conf.tpl" "$W/tpl/"; fi
    RC=0; OUT="$(env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin MODE="$mode" NFTBAN_LIB_DIR="$W/lib" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/data" NFTBAN_LOG_DIR="$W/log" bash "$W/run.sh" "$@" 2>&1)" || RC=$?
}
want(){ # <name> <exit> <text that must be there> [texts that must not be there]
    local n="$1" rc="$2" t="$3" x; shift 3
    [[ "$RC" == "$rc" ]] && ok "$n: exit $rc" || no "$n: exit $RC, want $rc"
    [[ "$OUT" == *"$t"* ]] && ok "$n: says '$t'" || no "$n: no '$t' in: $(tail -n 4 <<< "$OUT")"
    for x in "$@"; do [[ "$OUT" != *"$x"* ]] && ok "$n: not '$x'" || no "$n: says '$x'"; done
}
good="now blocked in firewall"; blk="is now BLOCKED"; act="is now active in firewall"

echo "== changed"
run ok add 8090 tcp in;   want "add" 0 "$act"
run ok remove 8080;       want "remove" 0 "$good"
run ok block 8080;        want "block" 0 "$blk"
echo "== a write that failed"
run fail add 8090 tcp in; want "add, failed" 1 "IPv6 tcp_ports_in" "$act" "daemon not running"
run fail unblock 8090;    want "unblock, failed" 1 "NOT open in every firewall set" "$act"
run fail remove 8080;     want "remove, failed" 1 "still open in the firewall" "$good"; want "remove, failed, set" 1 "IPv6 tcp_ports_in"
run fail block 8080;      want "block, failed (D)" 1 "still open in the firewall" "$blk" "$good"
echo "== nftband stopped"
run stop add 8090 tcp in; want "add, stopped" 0 "daemon not running" "$act"
run stop remove 8080;     want "remove, stopped" 0 "still open in the firewall" "$good"
run stop block 8080;      want "block, stopped (C)" 1 "is NOT blocked" "$blk"
echo "== NFTBan is switched off: the way is 'nftban enable', a rebuild would be refused"
SWITCH=false run notable add 8090 tcp in; want "add, off, no table" 0 "when you activate NFTBan: nftban enable" "firewall rebuild"
SWITCH=false run stop add 8090 tcp in;    want "add, off, tables loaded" 0 "when you activate NFTBan: nftban enable" "systemctl start nftband"
SWITCH=true run notable add 8090 tcp in;  want "add, on, no table" 0 "Run: nftban firewall rebuild" "nftban enable"
echo "== kept"
run ok remove 443;        want "remove, baseline (A)" 0 "443 is still open in the firewall: tcp in" "$good"
run ok block 443;         want "block, baseline (A)" 1 "is NOT blocked" "$blk" "$good"
run ok remove 9500;       want "remove, one part kept" 0 "9500 is still open in the firewall: tcp in." "$good"; want "remove, the other part" 0 "removed from firewall: tcp out"
run notpl remove 8080;    want "remove, no template (B)" 0 "still open in the firewall" "$good" "removed from firewall"
run notpl block 8080;     want "block, no template (B)" 1 "is NOT blocked" "$blk"
echo "== other forms of a line that nftband reads"
i=7000; for l in 7001/T 7002/tcp 7003/tcp/in '7004/T/I # web'; do
    i=$((i+1)); LINES_MORE="$l" run ok remove "$i"; want "remove, $l" 0 "can still be open in the firewall" "$good" "removed from firewall:"
    LINES_MORE="$l" run ok block "$i"; want "block, $l" 1 "is NOT blocked" "$blk"
done
LINES_MORE=$'7005/T/I\n7005/tcp' run ok remove 7005; want "remove, both forms" 0 "can still be open in the firewall" "$good"
LINES_MORE=$'7005/T/I\n7005/tcp' run ok block 7005;  want "block, both forms" 1 "is NOT blocked" "$blk"
LINES_MORE=7006/T/I KEEP_MORE=7006/tcp run ok block 7006; want "block, another file has another form" 1 "names it" "$blk" "$good"
echo "== the table is not loaded, or cannot be read (E)"
run notable remove 8080;  want "remove, no table" 0 "it cannot be read" "$good"
run notable block 8080;   want "block, no table" 1 "is NOT blocked" "$blk"
echo "== the profile of a panel (F)"
run ok remove 8443;       want "remove, panel" 0 "profile of the enabled panel (plesk)" "$good"
run ok block 8443;        want "block, panel" 1 "opens it again" "$blk"; want "block, panel, last line" 1 "is NOT blocked for good"
PANEL=disabled run ok remove 8443; want "remove, panel not enabled" 0 "$good" "profile"
echo "== access for one address"
run ok allow remove 8080 from 192.0.2.7;   want "allow remove" 0 "access revoked"
run stop allow remove 8080 from 192.0.2.7; want "allow remove, stopped" 1 "still has access" "takes effect on start" "✅"
[[ ! -s "$W/etc/access.d/port_allow.conf" ]] && ok "the entry is out of the file" || no "the entry is still in the file: $(cat "$W/etc/access.d/port_allow.conf")"
run ok allow flush;       want "allow flush" 0 "rules flushed"
run stop allow flush;     want "allow flush, stopped" 1 "still open in the firewall" "empty on start" "✅"
run fail allow flush;     want "allow flush, one set fails" 1 "ip6 port_allow_udp_ipv6" "until daemon restart" "rules flushed"

echo "RESULT: $P passed, $F failed"
[[ $F -eq 0 ]]
