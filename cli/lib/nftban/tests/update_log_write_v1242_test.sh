#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 The update log is written through the log function and the text of the update cache is checked before it is printed
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_log_write_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="v1.242. The update log is written through the log function and the text of the update cache is checked before it is printed. The REAL _update_log and the REAL cache part of the automatic update run on a temp tree. A link in place of update.log or its folder: the target is unchanged and the update goes on. Text in the cache that update check never writes is not printed. Hermetic: temp tree and stubs; no service, no firewall change."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,sed"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_log_write_v1242_test"
# meta:ta.owner="security"
# meta:ta.module="update"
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
R="${NFTBAN_TEST_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
L="$R/cli/lib/nftban"
W="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$W"' EXIT
P=0; F=0
ok(){ P=$((P+1)); echo "  [PASS] $1"; }
no(){ F=$((F+1)); echo "  [FAIL] $1"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (got '$2', want '$3')"; fi; }
has(){ if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (no '$3' in: ${2:0:300})"; fi; }
# fn FILE NAME: the text of one top-level function
fn(){ sed -n "/^$2() *[{(]/,/^[})]/p" "$1"; }
mkdir -p "$W/bin"
printf '#!/bin/sh\necho "$*" >> "%s/journal"\n' "$W" > "$W/bin/logger"; chmod 755 "$W/bin/logger"
export PATH="$W/bin:$PATH"

N="$W/t/nftban"; mkdir -p "$N/log" "$W/out"; echo marker > "$W/out/marker"
[[ ! -r "$L/lib/log_append.sh" ]] || source "$L/lib/log_append.sh"
eval "$(fn "$L/cli/cmd_update_helpers.sh" _update_log)"; _update_mark_output(){ :; }; _NFTBAN_RUN_ERROR_LINES=()
echo "== 1. update.log"
export UPDATE_LOG_FILE="$N/log/update.log"
o="$(_update_log INFO "first line")"; has "a line is on the screen" "$o" "first line"
has "and in the log" "$(cat "$N/log/update.log")" "[INFO] first line"
rm "$N/log/update.log"; ln -s "$W/out/marker" "$N/log/update.log"; _update_log INFO bad >/dev/null; is "link in place of the log: goes on" "$?" 0
is "link in place of the log: the target is unchanged" "$(cat "$W/out/marker")" marker
rm -rf "$N/log"; ln -s "$W/out" "$N/log"; _update_log WARN bad >/dev/null; is "link in place of the folder: goes on" "$?" 0
[[ -e "$W/out/update.log" ]] && no "link in place of the folder: written outside" || ok "link in place of the folder: nothing is written outside"
rm "$N/log"; mkdir "$N/log"; mkfifo "$N/log/update.log"
timeout 10 bash -c "$(declare -f _update_log); _update_mark_output(){ :; }; UPDATE_LOG_FILE='$N/log/update.log'; _update_log INFO x" >/dev/null; is "FIFO in place of the log: no waiting" "$?" 0
echo "== 2. text of the update cache"
U="$L/cli/cmd_update.sh"
P1="$(sed -n '/# 3. Parse cache/,/# 5. Current version/p' "$U")"
cache(){ # JSON TEXT, PATH prefix: runs the part, prints its output
    printf '%s\n' "$1" > "$W/cache.json"
    bash -c "command(){ if [[ \"\$2\" == jq && -n '${2:-}' ]]; then return 1; fi; builtin command \"\$@\"; }; _update_log(){ echo \"\$1 \${*:2}\"; }; f(){ local cache_file='$W/cache.json'; $P1
echo \"TARGET=\$_target\"; }; f" 2>&1; }
for nojq in "" 1; do w="${nojq:+, without jq}"
    o="$(cache '{"eligible":false,"latest":"1.2.3","current":"1.2.2","reason":"blocked_same_version"}' "$nojq")"; has "a normal reason is shown$w" "$o" "(reason: blocked_same_version)"
    o="$(cache '{"eligible":false,"latest":"1.2.3","reason":"Visit EVILTEXT now"}' "$nojq")"; [[ "$o" == *EVILTEXT* ]] && no "a foreign reason is printed$w" || has "a foreign reason is not printed$w" "$o" "(reason: unknown)"
    o="$(cache '{"eligible":true,"latest":"EVILTEXT","reason":"eligible_patch"}' "$nojq")"; [[ "$o" == *EVILTEXT* ]] && no "a foreign version is printed$w" || has "a foreign version is not printed$w" "$o" "No valid target version"
    o="$(cache '{"eligible":true,"latest":"1.2.3","reason":"eligible_patch"}' "$nojq")"; is "a valid cache goes on$w" "$o" "TARGET=1.2.3"
done

echo
echo "RESULT: $P passed, $F failed"
[[ "$F" -eq 0 ]]
