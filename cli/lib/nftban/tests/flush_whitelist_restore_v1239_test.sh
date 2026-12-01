#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239: `nftban flush whitelist` restores what it promises
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="flush_whitelist_restore_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="BUG-FLUSH-RESTORE-SYSTEM-WHITELIST-APPENDS-COMMENT-AND-COLON-MEANS-IPV6 (MEASURED v1.238.4 RC: EL10 via sudo rc 1 'SSH_CLIENT: unbound variable' after both sets were flushed; EL9 kept only the SSH address, localhost missing). Drives the REAL _restore_system_whitelist (+ helpers) from cli/cmd_flush.sh under set -u with nft_ipc_add_element stubbed to record calls. Owner spec 2026-11-29: SSH address optional; restore the system whitelist (00-system.conf minus host-owned lines) and unexpired session entries (remaining timeout); each address in its own family; bare address only; non-zero rc when an entry cannot be restored. Non-vacuity: v1.238.4 fails the no-SSH and family cases. Sandbox only; reserved documentation IPs; no traffic, no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_flush.sh, cli/lib/nftban/lib/nft_ipc.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,mktemp,date,grep"
# meta:inventory.files="cli/lib/nftban/cli/cmd_flush.sh,cli/lib/nftban/lib/nft_ipc.sh"
# meta:inventory.binaries="bash,awk,mktemp,date,grep"
# meta:inventory.env_vars="SSH_CLIENT,SSH_CONNECTION"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="flush_whitelist_restore_v1239_test"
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
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
D="$W/whitelist.d"; mkdir -p "$D"
FUT=$(date -u -d '+2 hours' +%Y-%m-%dT%H:%M:%SZ); PAST=$(date -u -d '-2 hours' +%Y-%m-%dT%H:%M:%SZ)
cat > "$D/00-system.conf" <<EOF
# NFTBan System Whitelist - Auto-Generated
127.0.0.1  # Localhost (critical) (added: 2026-11-30 10:00:00 UTC)
::1  # Localhost (critical) (added: 2026-11-30 10:00:00 UTC)
192.0.2.10  # Server interface (auto-detected) (added: 2026-11-30 10:00:00 UTC)
2001:db8::10  # Server interface (auto-detected) (added: 2026-11-30 10:00:00 UTC)
198.51.100.20  # Admin session (--protect-session) (added: 2026-11-30 10:00:00 UTC)
2001:db8:1::20  # Current user (whitelistme on 2026-11-30) (added: 2026-11-30 10:00:00 UTC)
192.0.2.11  # Server interface (auto-detected) (added: 2026-11-30 10:00:00 UTC)
192.0.2.11  # Current user (whitelistme on 2026-11-30) (added: 2026-11-30 10:00:00 UTC)
# Auto-added by maintenance: Mon Nov 30 10:00:00 UTC 2026
192.0.2.13
EOF
cat > "$D/00-session.conf" <<EOF
#   198.51.100.99  # EXPIRES_AT=$FUT  REASON=commented-out
198.51.100.30  # EXPIRES_AT=$FUT  REASON=v120-update-session  ADDED_BY=nftban-installer
198.51.100.31  # EXPIRES_AT=$PAST  REASON=v120-update-session  ADDED_BY=nftban-installer
127.0.0.1  # EXPIRES_AT=$FUT  REASON=operator-explicit  ADDED_BY=nftban-firewall-whitelist
EOF

# Extract the real functions (no sourcing of the whole command file: it needs root-only libraries).
FUNCS="$W/funcs.sh"
awk '/^_flush_wl_ip\(\)|^_flush_wl_remaining\(\)|^_restore_system_whitelist\(\)/{f=1} f{print} f&&/^}/{f=0}' \
    "$LIB/cli/cmd_flush.sh" > "$FUNCS"
grep -q '^_restore_system_whitelist()' "$FUNCS" || { echo "FATAL: _restore_system_whitelist not found"; exit 1; }

# run <label> <env assignments…>: runs the restore under set -u in a clean env; writes calls to $W/<label>.calls
run(){ local label="$1"; shift
    env -i PATH="/usr/bin:/bin" HOME="$W" W="$W" LIB="$LIB" FUNCS="$FUNCS" LABEL="$label" "$@" bash -c '
        set -Eeuo pipefail
        source "$LIB/lib/nft_ipc.sh" >/dev/null 2>&1 || true
        NFTBAN_TABLE_IPV4="ip nftban"; NFTBAN_TABLE_IPV6="ip6 nftban"
        NFTBAN_SYSTEM_WHITELIST="$W/whitelist.d/00-system.conf"; NFTBAN_SESSION_WHITELIST="$W/whitelist.d/00-session.conf"
        nft_ipc_add_element(){ printf "%s|%s|%s\n" "$2" "$3" "${4:-0}" >> "$W/$LABEL.calls"; [[ "$3" != "${FAIL_IP:-none}" ]]; }
        source "$FUNCS"
        _restore_system_whitelist false
    ' > "$W/$label.out" 2>&1; echo $? > "$W/$label.rc"; }
has(){ grep -qxF "$2" "$W/$1.calls" 2>/dev/null; }
hasip(){ grep -q "^[a-z0-9_]*|$2|" "$W/$1.calls" 2>/dev/null; }

echo "=== A. no SSH variable (sudo / console / automation): no crash, rc 0 ==="
run A
[[ "$(cat "$W/A.rc")" == 0 ]] && ok "rc 0" || no "rc $(cat "$W/A.rc")" "$(tail -3 "$W/A.out" | tr '\n' ' ')"
grep -q 'unbound variable' "$W/A.out" && no "unbound variable" || ok "no 'unbound variable'"
has A "whitelist_ipv4|127.0.0.1|0" && ok "localhost 127.0.0.1 -> whitelist_ipv4" || no "127.0.0.1 not restored"
has A "whitelist_ipv6|::1|0" && ok "::1 -> whitelist_ipv6" || no "::1 not restored to IPv6"
has A "whitelist_ipv4|198.51.100.20|0" && ok "admin session line restored" || no "admin session line missing"
has A "whitelist_ipv6|2001:db8:1::20|0" && ok "whitelistme IPv6 line -> whitelist_ipv6" || no "whitelistme IPv6 line missing"
for h in 192.0.2.10 2001:db8::10 192.0.2.13; do hasip A "$h" && no "host-owned $h restored" || ok "host-owned $h not restored"; done
grep -q '^whitelist_ipv4|198.51.100.30|[1-9][0-9]*$' "$W/A.calls" && ok "unexpired session entry restored with a remaining timeout" || no "unexpired session entry missing or no timeout" "$(grep 198.51.100.30 "$W/A.calls")"
hasip A 198.51.100.31 && no "expired session entry restored" || ok "expired session entry not restored"
hasip A 198.51.100.99 && no "commented-out line restored" || ok "commented-out line not restored"
grep -q '#' "$W/A.calls" && no "a comment reached the kernel write" || ok "only bare addresses are written"
grep -q 'Restored 4 IPv4 and 2 IPv6 entries' "$W/A.out" && ok "report counts match the writes" || no "report" "$(grep Restored "$W/A.out")"

echo "=== A2. same address host-owned AND independently trusted: the trusted entry keeps its lifetime ==="
has A "whitelist_ipv4|192.0.2.11|0" && ok "192.0.2.11 (host-owned line + whitelistme line) restored, permanent" || no "trusted 192.0.2.11 lost" "$(grep 192.0.2.11 "$W/A.calls")"
[[ $(grep -c '|127.0.0.1|' "$W/A.calls") == 1 ]] && has A "whitelist_ipv4|127.0.0.1|0" && ok "127.0.0.1 written once, permanent (a later session copy does not shorten it)" || no "127.0.0.1 duplicated or shortened" "$(grep 127.0.0.1 "$W/A.calls" | tr '\n' ' ')"

echo "=== B. IPv4 SSH session ==="
run B SSH_CLIENT="198.51.100.50 50000 22"
[[ "$(cat "$W/B.rc")" == 0 ]] && ok "rc 0" || no "rc $(cat "$W/B.rc")"
has B "whitelist_ipv4|198.51.100.50|0" && ok "SSH address -> whitelist_ipv4" || no "IPv4 SSH address missing"

echo "=== C. IPv6 SSH session ==="
run C SSH_CONNECTION="2001:db8::50 50000 2001:db8::1 22" SSH_CLIENT="2001:db8::50 50000 22"
has C "whitelist_ipv6|2001:db8::50|0" && ok "IPv6 SSH address -> whitelist_ipv6" || no "IPv6 SSH address not in whitelist_ipv6" "$(grep 2001:db8::50 "$W/C.calls")"
grep -q '^whitelist_ipv4|2001:db8::50|' "$W/C.calls" && no "IPv6 SSH address sent to whitelist_ipv4" || ok "IPv6 SSH address not sent to whitelist_ipv4"

echo "=== D. a write that fails is reported, rc != 0 ==="
run D FAIL_IP="127.0.0.1"
[[ "$(cat "$W/D.rc")" != 0 ]] && ok "rc $(cat "$W/D.rc") when an entry fails" || no "rc 0 although an entry failed"
grep -q 'could not be restored: 127.0.0.1' "$W/D.out" && ok "the failed address is named" || no "failure not named" "$(cat "$W/D.out" | tr '\n' ' ')"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
