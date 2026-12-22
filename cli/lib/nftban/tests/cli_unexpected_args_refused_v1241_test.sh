#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: flush, port and whitelist-system refuse arguments they do not support
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="cli_unexpected_args_refused_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="An argument that a command does not support must stop it, not widen it. Runs the REAL handlers of cmd_flush.sh, cmd_port.sh and nftban_system_ip.sh: flush feeds, geoban, whitelist, ddos and all with a scope word; port add with a source address; port remove, block and unblock with a protocol and direction; port allow add with an unknown flag or a timeout without a value; port allow flush with a port; whitelist-system sync with a dry-run flag. Each must exit non-zero, say that nothing changed, reach no worker and leave every file unchanged; the supported form of each must still reach its worker. The root gate of cmd_port.sh is opened in a private copy; flush workers, nft and the daemon client are recorders or absent, the address lookup tools are absent. Sandbox files and reserved documentation addresses only; no traffic, no firewall change."
# meta:input="cmd_flush.sh, cmd_port.sh, nftban_system_ip.sh, bash completion (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,grep,sed,sha256sum,find,mktemp"
# meta:inventory.files="cli/lib/nftban/cli/cmd_flush.sh,cli/lib/nftban/cli/cmd_port.sh,cli/lib/nftban/core/nftban_system_ip.sh,install/bash-completion/nftban"
# meta:inventory.binaries="bash,grep,sed,sha256sum,find,mktemp"
# meta:inventory.env_vars="NFTBAN_TEST_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="cli_unexpected_args_refused_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="argument-validation"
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
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${NFTBAN_TEST_SUBJECT_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
SRC="$ROOT/cli/lib/nftban"
for f in "$SRC/cli/cmd_flush.sh" "$SRC/cli/cmd_port.sh" "$SRC/core/nftban_system_ip.sh" "$ROOT/install/bash-completion/nftban"; do
    [[ -r "$f" ]] || { echo "NOT_EXECUTED: subject missing: $f" >&2; exit 2; }
done
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1"; }
T="$(mktemp -d)" || exit 2
trap 'rm -rf "$T"' EXIT

# Private copy of the library: only the root gate of cmd_port.sh is opened.
cp -r "$SRC" "$T/lib"
sed -i 's/if \[\[ \$EUID -ne 0 \]\]; then/if false; then/' "$T/lib/cli/cmd_port.sh"
if grep -q 'EUID -ne 0' "$T/lib/cli/cmd_port.sh"; then echo "NOT_EXECUTED: root gate not opened" >&2; exit 2; fi
# Tools that would reach the kernel, the daemon or the network fail at once.
mkdir -p "$T/bin"
for b in nft systemctl curl wget dig host socat nftban nftban-core sudo; do
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/$b"; chmod 755 "$T/bin/$b"
done
CONF="$T/etc"; REC="$T/worker"
seed() {
    rm -rf "$CONF"; mkdir -p "$CONF/ports.d" "$CONF/access.d" "$CONF/whitelist.d" "$T/state" "$T/log"
    printf '8080/B # test\n8080/T # test\n' > "$CONF/ports.d/90-custom.conf"
    printf '443|192.0.2.7|tcp|0||2026-01-01T00:00:00Z\n' > "$CONF/access.d/port_allow.conf"
}
snap() { find "$CONF" -printf '%P %m\n' | sort; find "$CONF" -type f -exec sha256sum {} + | sort; }

run() {   # run <flush|port|sync> args...
    : > "$REC"
    OUT="$(cd "$T" && PATH="$T/bin:$PATH" NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$CONF" NFTBAN_ETC_DIR="$CONF" \
        NFTBAN_DATA_DIR="$T/data" NFTBAN_STATE_DIR="$T/state" NFTBAN_LOG_DIR="$T/log" NFTBAN_NO_BANNER=1 REC="$REC" NFTBAN_WHITELIST_SYSTEM="$CONF/00-system.conf" timeout 60 \
        bash -c '
            what="$1"; shift
            case "$what" in
                flush)
                    source "$NFTBAN_LIB_DIR/cli/cmd_flush.sh" || exit 99
                    for w in blacklist whitelist feeds geoban ddos all; do
                        eval "_flush_$w() { printf \"$w %s\\n\" \"\$*\" >> \"\$REC\"; }"
                    done
                    nftban_cmd_flush "$@" || exit $? ;;
                port)
                    source "$NFTBAN_LIB_DIR/cli/cmd_port.sh" || exit 99
                    _nftban_port_live_ssh_reason() { return 1; }
                    nftban_cmd_port "$@" || exit $? ;;
                sync)
                    source "$NFTBAN_LIB_DIR/core/nftban_system_ip.sh" || exit 99
                    nftban_whitelist_system_sync "$@" || exit $? ;;
            esac
        ' _ "$@" 2>&1 < /dev/null)"
    RC=$?
}
refused() {   # refused <want rc> <text the advice must contain> args...
    local want="$1" advice="$2" before after; shift 2
    seed; before="$(snap)"; run "$@"; after="$(snap)"
    if [[ $RC -eq $want && "$OUT" == *"No changes were made."* && "$OUT" == *"$advice"* && ! -s "$REC" && "$after" == "$before" ]]; then ok "refused: $*"
    else no "refused: $* (rc=$RC, worker='$(tr '\n' ' ' < "$REC")', changed=$([[ "$after" == "$before" ]] && echo no || echo yes))"; fi
}

echo "flush"
refused 2 "nftban geoban unban <CC>"        flush geoban RU --yes
refused 2 "nftban feeds disable <feed>"     flush feeds spamhaus --yes
refused 2 "nftban whitelist remove <IP>"    flush whitelist 192.0.2.10 --yes
refused 2 "Usage: nftban flush ddos"        flush ddos 192.0.2.10 --yes
refused 2 "Usage: nftban flush all"         flush all feeds --yes
refused 2 "nftban feeds disable <feed>"     flush feeds --json --yes
for t in feeds geoban whitelist ddos all; do
    seed; run flush "$t" --yes; got="$(tr '\n\t' '  ' < "$REC")"
    if [[ $RC -eq 0 && "$got" == "$t true false "* ]]; then ok "flush $t --yes reaches its worker"; else no "flush $t --yes (rc=$RC, '$got')"; fi
done
seed; run flush blacklist manual --yes --quiet; got="$(tr '\n\t' '  ' < "$REC")"
if [[ $RC -eq 0 && "$got" == "blacklist true false manual "* ]]; then ok "flush blacklist keeps its scope"; else no "flush blacklist manual (rc=$RC, '$got')"; fi

echo "port"
refused 1 "nftban port allow add 3306 from <ip>" port add 3306 tcp in from 192.0.2.10
refused 1 "nftban port add 8080 tcp in"     port remove 8080 udp in
refused 1 "nftban port add 8080 tcp in"     port block 8080 tcp
refused 1 "nftban port add 9090 tcp in"     port unblock 9090 tcp in
refused 1 "--timeout 1h"                    port allow add 22 from 192.0.2.10 --ttl 1h
refused 1 "--timeout 1h"                    port allow add 22 from 192.0.2.10 1h
refused 1 "30s, 5m, 1h, 1d"                 port allow add 22 from 192.0.2.10 --timeout
refused 1 "nftban port allow remove <port> from <ip>" port allow flush 443
has() { [[ -r "$2" ]] && grep -qE "$1" "$2"; }
seed; run port remove 8080
if ! has '^8080/' "$CONF/ports.d/90-custom.conf"; then ok "port remove 8080 still removes it"; else no "port remove 8080 (rc=$RC)"; fi
seed; run port unblock 9090
if has '^9090/' "$CONF/ports.d/90-custom.conf"; then ok "port unblock 9090 still opens it"; else no "port unblock 9090 (rc=$RC)"; fi
seed; run port add 9091 tcp in
if has '^9091/' "$CONF/ports.d/90-custom.conf"; then ok "port add 9091 tcp in still adds it"; else no "port add 9091 (rc=$RC)"; fi
seed; run port allow add 22 from 192.0.2.10 --timeout 1h --comment "admin host"
if has '^22\|192\.0\.2\.10\|tcp\|3600\|admin host\|' "$CONF/access.d/port_allow.conf"; then ok "port allow add --timeout 1h stores 3600 seconds"; else no "port allow add --timeout (rc=$RC)"; fi
seed; run port allow flush --yes
if ! has '^443' "$CONF/access.d/port_allow.conf"; then ok "port allow flush --yes still flushes"; else no "port allow flush (rc=$RC)"; fi

echo "whitelist-system sync"
refused 1 "There is no dry run" sync --dry-run
refused 1 "Supported: --quick" sync --quick 192.0.2.10
seed; run sync --quick
if [[ "$OUT" == *"System IP Auto-Detection"* && "$OUT" != *"Unexpected argument"* ]]; then ok "sync --quick still runs"; else no "sync --quick (rc=$RC)"; fi

echo "Tab completion"
comp() {
    bash -c '
        complete() { :; }
        _init_completion() { cur="${COMP_WORDS[COMP_CWORD]}"; prev="${COMP_WORDS[COMP_CWORD-1]}"; words=("${COMP_WORDS[@]}"); cword=$COMP_CWORD; }
        source "$1"; shift
        COMP_WORDS=("$@"); COMP_CWORD=$(( $# - 1 )); COMPREPLY=()
        _nftban; echo " ${COMPREPLY[*]} "
    ' _ "$ROOT/install/bash-completion/nftban" "$@" 2>/dev/null
}
for a in remove block unblock; do
    o="$(comp nftban port "$a" 8080 "")$(comp nftban port "$a" 8080 tcp "")"
    if [[ -z "${o// /}" ]]; then ok "nothing after port $a <port>"; else no "Tab after port $a: $o"; fi
done
o="$(comp nftban port add 8080 "")"
if [[ "$o" == *" tcp "* ]]; then ok "protocol after port add <port>"; else no "Tab after port add: $o"; fi
o="$(comp nftban whitelist-system "")"
if [[ "$o" == *" sync "* && "$o" != *"--dry-run"* ]]; then ok "whitelist-system offers sync, no dry run"; else no "Tab after whitelist-system: $o"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
