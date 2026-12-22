#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: geoban/country enable|disable refuse any unexpected argument
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="geoban_unexpected_args_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="A targeted request must not become a global one: 'country disable RU' used to drop the argument and switch the whole GeoBan module off. Runs the REAL cmd_geoban.sh and cmd_country.sh handlers in a sandbox config directory, with the module initially on and initially off: every unexpected argument exits 1, says so, names geoban ban/unban and leaves every file unchanged; plain enable/disable and the output flags still work; ban/unban reach the country handler with their arguments. Drives the real bash completion function, and checks that the registry and nftban-core advise no unsupported country syntax. The country handler is a recorder and the nftban-core prerequisite is given; no traffic, no firewall change."
# meta:input="cmd_geoban.sh, cmd_country.sh, nftban_file_ops.sh, bash completion, registry, nftban-core sources (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,grep,sha256sum,find,mktemp"
# meta:inventory.files="cli/lib/nftban/cli/cmd_geoban.sh,cli/lib/nftban/cli/cmd_country.sh,install/bash-completion/nftban,commands.registry.yml,cmd/nftban-core/cmd_country.go,cmd/nftban-core/usage.go"
# meta:inventory.binaries="bash,grep,sha256sum,find,mktemp"
# meta:inventory.env_vars="NFTBAN_TEST_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="geoban_unexpected_args_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="geoban"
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
LIB="$ROOT/cli/lib/nftban"
for f in "$LIB/cli/cmd_geoban.sh" "$LIB/cli/cmd_country.sh" "$LIB/core/nftban_file_ops.sh" \
    "$ROOT/install/bash-completion/nftban" "$ROOT/commands.registry.yml" \
    "$ROOT/cmd/nftban-core/cmd_country.go" "$ROOT/cmd/nftban-core/usage.go"; do
    [[ -r "$f" ]] || { echo "NOT_EXECUTED: subject missing: $f" >&2; exit 2; }
done
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1"; }
T="$(mktemp -d)" || exit 2
trap 'rm -rf "$T"' EXIT
CONF="$T/etc"; LOCAL="$CONF/conf.d/geoban/main.conf.local"; REC="$T/handler"

# run <geoban|country> args... : the real handler in a clean shell, called as the router calls it.
run() {
    : > "$REC"
    OUT="$(NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$CONF" NFTBAN_NO_BANNER=1 NFTBAN_BANNER_MODE=none REC="$REC" \
        bash -c '
            nftban_cmd_geoip() { printf "%s\n" "$*" >> "$REC"; }
            entry="$1"; shift
            source "$NFTBAN_LIB_DIR/cli/cmd_${entry}.sh" || exit 99
            # The host prerequisite (installed nftban-core) is not the subject here.
            nftban_prereq_check_geoban() { :; }
            nftban_prereq_satisfied() { return 0; }
            # The daemon: records the sync request and answers as the case asks (SYNC=ok|fail|partial).
            nft_ipc_sync_or_apply() {
                printf "SYNC %s %s\n" "$1" "$(grep -h "^GEOBAN_ENABLED=" "$NFTBAN_CONFIG_DIR/conf.d/geoban/main.conf.local" "$NFTBAN_CONFIG_DIR/nftban.conf.local" 2>/dev/null | tail -n1)" >> "$REC"
                NFTBAN_IPC_SYNC_LAST_EFFECT=applied
                [[ "${SYNC:-ok}" == partial ]] && NFTBAN_IPC_SYNC_LAST_EFFECT=partial
                [[ "${SYNC:-ok}" != fail ]]
            }
            "nftban_cmd_${entry}" "$@" || exit $?
        ' _ "$@" 2>&1)"
    RC=$?
}
snap() { find "$CONF" -printf '%P %m %T@\n' | sort; find "$CONF" -type f -exec sha256sum {} + | sort; }
seed() {   # seed on|off
    rm -rf "$CONF"; mkdir -p "$CONF/conf.d/geoban" "$CONF/geoban.d"
    local v=true; [[ "$1" == off ]] && v=false
    printf '# operator file\nGEOBAN_ENABLED="%s"\nGEOBAN_OTHER="keep"\n' "$v" > "$LOCAL"
    printf '192.0.2.0/24\n' > "$CONF/geoban.d/50-ban-RU.conf"
}

refused() {   # refused <label> entry action args...
    local label="$1" before; shift
    before="$(snap)"
    run "$@"
    if [[ $RC -eq 1 && "$OUT" == *"ERROR: Unexpected argument"* && "$OUT" == *"No changes were made."* \
        && "$OUT" == *"nftban geoban ban "* && "$OUT" == *"nftban geoban unban "* \
        && "$OUT" == *"entire GeoBan module"* && "$OUT" != *"module ENABLED"* && "$OUT" != *"module DISABLED"* \
        && ! -s "$REC" && "$(snap)" == "$before" ]]; then ok "$label"
    else no "$label (rc=$RC, changed=$([[ "$(snap)" == "$before" ]] && echo no || echo yes))"; fi
}

for state in on off; do
    for entry in geoban country; do
        for action in enable disable; do
            seed "$state"
            p="$entry $action, module $state:"
            refused "$p country code" "$entry" "$action" RU
            refused "$p several arguments" "$entry" "$action" CN RU
            refused "$p invalid code" "$entry" "$action" INVALID
            refused "$p unsupported option" "$entry" "$action" --dry-run
            refused "$p argument after an output flag" "$entry" "$action" --json RU
            refused "$p empty argument" "$entry" "$action" ""
        done
    done
done

seed on; rm -f "$LOCAL"
refused "no local file: the refusal creates none" country disable RU
if [[ ! -e "$LOCAL" ]]; then ok "no local file afterwards"; else no "a local file was created"; fi

seed on; run geoban disable RU
if [[ "$OUT" == *"argument 'RU'"* && "$OUT" == *"nftban geoban unban RU"* && "$OUT" == *"nftban geoban disable"* ]]; then
    ok "the message names the argument and the right commands"
else no "message content"; fi

valid() {   # valid <label> <want true|false> entry args...
    local label="$1" want="$2"; shift 2
    run "$@"
    if [[ $RC -eq 0 ]] && grep -qx "GEOBAN_ENABLED=\"$want\"" "$LOCAL" && grep -qx 'GEOBAN_OTHER="keep"' "$LOCAL" \
        && [[ -s "$CONF/geoban.d/50-ban-RU.conf" ]]; then ok "$label"; else no "$label (rc=$RC)"; fi
}
for entry in geoban country; do
    seed on;  valid "$entry disable switches the module off" false "$entry" disable
    seed off; valid "$entry enable switches the module on" true "$entry" enable
    seed on;  valid "$entry disable --json still works" false "$entry" disable --json
    seed off; valid "$entry enable --quiet still works" true "$entry" enable --quiet
    for action in ban unban; do
        seed on; before="$(snap)"; run "$entry" "$action" CN RU
        # The country handler gets the action and both codes; the module file is not touched.
        got="$(tr '\n\t' '  ' < "$REC")"
        if [[ $RC -eq 0 && "$got" == "$action CN RU "* && "$(snap)" == "$before" ]]; then ok "$entry $action reaches the country handler"
        else no "$entry $action (rc=$RC, got '$got')"; fi
    done
done

echo "Help, completion, registry, nftban-core"
run geoban help
if [[ $RC -eq 0 && "$OUT" == *"change nothing and exit 1"* ]]; then ok "help documents the refusal and its exit code"; else no "geoban help"; fi
run country help
if [[ $RC -eq 0 && "$OUT" == *"nftban geoban ban <CC>"* ]]; then ok "country help names geoban ban"; else no "country help"; fi

comp() {   # comp words... : what Tab offers for the last word
    bash -c '
        complete() { :; }
        _init_completion() { cur="${COMP_WORDS[COMP_CWORD]}"; prev="${COMP_WORDS[COMP_CWORD-1]}"; words=("${COMP_WORDS[@]}"); cword=$COMP_CWORD; }
        source "$1"; shift
        COMP_WORDS=("$@"); COMP_CWORD=$(( $# - 1 )); COMPREPLY=()
        _nftban; echo " ${COMPREPLY[*]} "
    ' _ "$ROOT/install/bash-completion/nftban" "$@" 2>/dev/null
}
for entry in geoban country; do
    for action in enable disable; do
        o="$(comp nftban "$entry" "$action" "")"
        if [[ -z "${o// /}" ]]; then ok "Tab offers nothing after $entry $action"; else no "Tab after $entry $action: $o"; fi
    done
    o="$(comp nftban "$entry" ban "")"
    if [[ "$o" == *" RU "* ]]; then ok "Tab offers country codes after $entry ban"; else no "Tab after $entry ban: $o"; fi
    o="$(comp nftban "$entry" "")"
    if [[ "$o" == *" unban "* && "$o" != *" mode "* && "$o" != *" apply "* ]]; then ok "Tab offers real $entry subcommands"; else no "Tab after $entry: $o"; fi
done

n=$(grep -cE 'nftban (country|geoban) (enable|disable) [A-Z]|nftban country (mode|apply)' "$ROOT/commands.registry.yml") || true
if [[ "$n" == 0 ]]; then ok "registry examples are supported commands"; else no "registry: $n unsupported examples"; fi
n=$(cat "$ROOT/cmd/nftban-core/cmd_country.go" "$ROOT/cmd/nftban-core/usage.go" | grep -cE 'nftban country (enable|disable|mode|apply|status)|Countries (un)?blocked: ') || true
if [[ "$n" == 0 ]]; then ok "nftban-core advises geoban ban/unban and claims no block it did not apply"; else no "nftban-core: $n wrong lines"; fi

# The switch is applied: the sync runs after the new value is saved, and success needs its answer.
seed on; run geoban disable
if [[ $RC -eq 0 && "$(cat "$REC")" == 'SYNC geoban GEOBAN_ENABLED="false"' && "$OUT" == *"module DISABLED"* ]]; then ok "disable: saved, then applied by a full sync"; else no "disable apply rc=$RC $(cat "$REC")"; fi
seed off; run geoban enable
if [[ $RC -eq 0 && "$(cat "$REC")" == 'SYNC geoban GEOBAN_ENABLED="true"' && "$OUT" == *"module ENABLED"* ]]; then ok "enable: saved, then applied by a full sync"; else no "enable apply rc=$RC $(cat "$REC")"; fi
for how in fail partial; do
    seed on; SYNC=$how run geoban disable
    if [[ $RC -eq 1 && "$OUT" == *"may still be blocked"* && "$OUT" != *"module DISABLED"* ]]; then ok "disable, sync $how: exit 1, no success line"; else no "disable $how rc=$RC"; fi
    seed off; SYNC=$how run geoban enable
    if [[ $RC -eq 1 && "$OUT" == *"may still have access"* && "$OUT" != *"module ENABLED"* ]]; then ok "enable, sync $how: exit 1, no success line"; else no "enable $how rc=$RC"; fi
done
seed on; rm -f "$CONF/geoban.d/50-ban-RU.conf"; run geoban disable
if [[ $RC -eq 0 && ! -s "$REC" ]]; then ok "no country listed: nothing to apply"; else no "no country rc=$RC"; fi
seed on; printf 'OTHER="keep"\nGEOBAN_ENABLED="true"\n' > "$CONF/nftban.conf.local"; run geoban disable
if [[ $RC -eq 0 ]] && grep -qx 'GEOBAN_ENABLED="false"' "$CONF/nftban.conf.local" && grep -qx 'OTHER="keep"' "$CONF/nftban.conf.local"; then ok "nftban.conf.local sets the key: it is changed there, where it wins"; else no "central rc=$RC"; fi

# status shows the switch, not only the lookup database.
seed on;  run geoban status; if [[ $RC -eq 0 && "$OUT" == *"GeoBan: ON, 1 countries listed"* && "$(cat "$REC")" == status ]]; then ok "status: switch on"; else no "status on rc=$RC $OUT"; fi
seed off; run geoban status; if [[ $RC -eq 0 && "$OUT" == *"GeoBan: OFF, no country is blocked; 1 countries listed"* ]]; then ok "status: switch off"; else no "status off rc=$RC $OUT"; fi

# update = refresh: it used to go to 'geoip update', which does not touch the blocked countries.
seed on; run geoban update
if [[ $RC -eq 0 && "$(cat "$REC")" == refresh ]]; then ok "geoban update downloads the country lists (refresh)"; else no "geoban update rc=$RC handler=$(cat "$REC")"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
