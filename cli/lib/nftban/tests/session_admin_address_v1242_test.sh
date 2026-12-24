#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - The administrator address is kept for 30 minutes, also through sudo
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="session_admin_address_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BUG-NFTBAN-ENABLE-WRITES-SSH-ADMIN-IP-PERMANENTLY-TO-SYSTEM-WHITELIST and OPEN_OPERATOR_SESSION_SEED_MISSING_ON_SUDO_INSTALL_PATH. enable, maintenance and whitelist-system sync --protect-session write a 30 minute session line, never a permanent one; the address comes from the SSH variables or, through sudo, from the sshd process of the login; no certain answer = nothing is written. Prepared process tree and a stand-in for ss; reserved documentation addresses; no firewall change."
#
# meta:inventory.files="cli/lib/nftban/lib/ssh_admin_port_guard.sh,cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/lib/service_control.sh,cli/lib/nftban/core/nftban_system_ip.sh,cli/lib/nftban/cron/maintenance.sh"
# meta:inventory.binaries="bash,awk"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="session_admin_address_v1242_test"
# meta:ta.owner="whitelist"
# meta:ta.module="whitelist"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HBS_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
echo "subject: $REPO"
PASS=0; FAIL=0
eq(){ if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- want '$2', got '$1'"; fi; }
has(){ if [[ "$1" == *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is not in: ${1:0:400}"; fi; }
hasnt(){ if [[ "$1" != *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is in: ${1:0:400}"; fi; }
SB=$(mktemp -d); trap 'rm -rf "${SB:?}"' EXIT

export SB; mkdir -p "$SB/bin" "$SB/etc/whitelist.d"; WD="$SB/etc/whitelist.d"; S="$WD/00-session.conf"
printf '#!/bin/sh\ncat "%s/ss.out"\n' "$SB" > "$SB/bin/ss"
printf '#!/bin/sh\necho "root pts/0 2026-12-24 10:00 . 1 (192.0.2.99)"\n' > "$SB/bin/who"
printf '#!/bin/sh\necho "root pts/0 192.0.2.98 Thu Dec 24 10:00 still logged in"\n' > "$SB/bin/last"
printf '#!/bin/sh\necho "nftban $*" >> "%s/reloads"\n' "$SB" > "$SB/bin/nftban"
chmod 755 "$SB/bin/"*
# find <exe of the parent> <uids>: the address found by a shell below: shell <- sudo <- <exe> <- 1
find_ip(){ env -u SSH_CLIENT -u SSH_CONNECTION PATH="$SB/bin:$PATH" LIBX="$LIB" PR="$SB/proc" EXE="$1" UIDS="$2" _NFTBAN_PROC_ROOT="$SB/proc" NFTBAN_LIB_DIR="$LIB" bash -c '
    rm -rf "$PR"; mkdir -p "$PR/$$" "$PR/900002" "$PR/900001"
    printf "Name:\tbash\nPPid:\t900002\nUid:\t0\t0\t0\t0\n" > "$PR/$$/status"; ln -s /usr/bin/bash "$PR/$$/exe"
    printf "Name:\tsudo\nPPid:\t900001\nUid:\t0\t0\t0\t0\n" > "$PR/900002/status"; ln -s /usr/bin/sudo "$PR/900002/exe"
    printf "Name:\tx\nPPid:\t1\nUid:\t%s\n" "$UIDS" > "$PR/900001/status"; ln -s "$EXE" "$PR/900001/exe"
    source "$LIBX/lib/ssh_admin_port_guard.sh"; IFS=$(printf "\n\t"); nftban_ssh_active_admin_ip' 2>/dev/null; }
R=$'0\t0\t0\t0'
line(){ printf '0 0 198.51.100.1:22 %s users:(("sshd-session",pid=%s,fd=4))\n' "$1" "$2"; }
echo "the address through sudo"
line 192.0.2.10:50000 900001 > "$SB/ss.out"; line 192.0.2.66:50000 9000011 >> "$SB/ss.out"
eq "$(find_ip /usr/libexec/openssh/sshd-session "$R")" 192.0.2.10 "IPv4, sshd-session, and not the peer of another process"
eq "$(find_ip '/usr/sbin/sshd (deleted)' "$R")" 192.0.2.10 "sshd that an update replaced"
line '[2001:db8::10]:50000' 900001 > "$SB/ss.out"; eq "$(find_ip /usr/sbin/sshd "$R")" 2001:db8::10 "IPv6"
line '[::ffff:192.0.2.11]:50000' 900001 > "$SB/ss.out"; eq "$(find_ip /usr/sbin/sshd "$R")" 192.0.2.11 "IPv4 on an IPv6 socket"
{ line 192.0.2.10:1 900001; line 192.0.2.12:2 900001; } > "$SB/ss.out"; eq "$(find_ip /usr/sbin/sshd "$R")" "" "two different peers: no address"
line '[fe80::1%eth0]:50000' 900001 > "$SB/ss.out"; eq "$(find_ip /usr/sbin/sshd "$R")" "" "link-local peer: no address"
line 192.0.2.10:50000 900001 > "$SB/ss.out"
eq "$(find_ip /usr/sbin/sshd $'1000\t1000\t1000\t1000')" "" "an sshd that root does not run is not trusted"
eq "$(find_ip /usr/sbin/crond "$R")" "" "no sshd above the command: no address"

echo "what is written"
cp -r "$LIB" "$SB/lib"; sed -i -E 's/\$EUID -ne 0/1 -eq 0/' "$SB/lib/cli/cmd_firewall.sh"   # opens only the root gate
fw(){ PATH="$SB/bin:$PATH" NFTBAN_LIB_DIR="$SB/lib" NFTBAN_CONFIG_DIR="$SB/etc" bash -c 'source "$NFTBAN_LIB_DIR/lib/env.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/cmd_firewall.sh" >/dev/null 2>&1; set +e
    _NFTBAN_SESSION_WHITELIST_PATH="$SB/etc/whitelist.d/00-session.conf"; _NFTBAN_SESSION_WL_LOCK="$SB/wl.lock"; [[ -f "$_NFTBAN_SESSION_WHITELIST_PATH" ]] || : > "$_NFTBAN_SESSION_WHITELIST_PATH"
    _whitelist_session_protect_admin test-reason --no-reload' 2>&1; }
minutes(){ local u; u="$(sed -nE "s/^$1 .*EXPIRES_AT=([^ ]+).*/\\1/p" "$S")"; [[ -n "$u" ]] || { echo none; return; }; echo $(( ($(date -u -d "$u" +%s) - $(date -u +%s) + 30) / 60 )); }
export SSH_CLIENT="192.0.2.20 50000 22"
o=$(fw); eq "$(minutes 192.0.2.20)" 30 "a session line with 30 minutes"; has "$o" "until " "the end time is printed"; has "$o" "nftban whitelist add --static 192.0.2.20" "the command for a permanent entry is printed"
eq "$(cat "$SB/reloads" 2>/dev/null)" "" "no reload: the caller loads the firewall"
printf '192.0.2.20 # EXPIRES_AT=2020-01-01T00:00:00Z reason=old\n' > "$S"
fw >/dev/null; eq "$(minutes 192.0.2.20)" 30 "an ended line is renewed"; eq "$(grep -c '^192.0.2.20 ' "$S")" 1 "one line for the address"
printf '192.0.2.20 # EXPIRES_AT=%s reason=mine\n' "$(date -u -d '+4 hours' +%Y-%m-%dT%H:%M:%SZ)" > "$S"
fw >/dev/null; eq "$(minutes 192.0.2.20)" 240 "a line that ends later is not shortened"
: > "$S"; printf '192.0.2.20  # mine\n' > "$WD/99-manual.conf"
o=$(fw); eq "$(minutes 192.0.2.20)" none "a permanent entry: no session line"; has "$o" "99-manual.conf" "the file is named"
rm -f "$WD/99-manual.conf"; SSH_CLIENT="2001:db8::20 50000 22"; fw >/dev/null; eq "$(minutes 2001:db8::20)" 30 "IPv6"
: > "$S"; unset SSH_CLIENT SSH_CONNECTION
o=$(env -u SSH_CONNECTION bash -c "$(declare -f fw); SB='$SB' LIB='$LIB' fw"); eq "$(grep -c . "$S")" 0 "no SSH connection: nothing is written"
has "$o" "no address was kept" "and it is said"; has "$o" "nftban whitelist add --static <IP>" "with the command"

echo "callers"
o=$(PATH="$SB/bin:$PATH" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" bash -c 'source "$NFTBAN_LIB_DIR/core/nftban_system_ip.sh" >/dev/null 2>&1; set +e; unset SSH_CLIENT SSH_CONNECTION; nftban_get_current_user_ip' 2>/dev/null)
eq "$o" "" "the address is not guessed from who or last"
eq "$(grep -nE 'Admin session \((enable|--protect)|SSH client IP \(auto|SSH installer client IP' "$LIB/lib/service_control.sh" "$LIB/core/nftban_system_ip.sh" "$LIB/cron/maintenance.sh" "$REPO/internal/installer/safety/whitelist.go" | wc -l)" 0 "no place writes the address as a permanent line"
for f in lib/service_control.sh core/nftban_system_ip.sh cron/maintenance.sh; do has "$(cat "$LIB/$f")" "_whitelist_session_protect_admin " "$f uses the session line"; done

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
