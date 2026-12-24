#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - update_latest_cache_v1242_test
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_latest_cache_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="update"
# meta:ta.id="update_latest_cache_v1242_test"
# meta:ta.owner="update"
# meta:ta.module="update-check-cache"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_systemd="false"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="FLEET-13: version never presents a cached release older than the installed version as latest and shows age and source; a failed check keeps the last good value and its time, records the attempt and makes nothing eligible; an older release is not an available update."
# meta:inventory.files="cli/lib/nftban/lib/version.sh,cli/lib/nftban/cli/cmd_version.sh,cli/lib/nftban/cli/cmd_update.sh"
# meta:inventory.binaries="bash,date,jq,mktemp,sort,stat"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
set -Eeuo pipefail
LIBROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
P=0; F=0
ok(){ P=$((P+1)); echo "  PASS $1"; }
no(){ F=$((F+1)); echo "  FAIL $1"; [[ -z "${2:-}" ]] || printf '%s\n' "$2" | sed 's/^/      | /'; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT

export NFTBAN_CACHE_DIR="$W/cache"; mkdir -p "$W/cache"; C="$W/cache/update_available.json"
eval "$(sed -n '/^_update_version_newer() {/,/^}/p;/^_cmd_update_check() {/,/^}/p' "$LIBROOT/cli/cmd_update.sh")"
_load_config() { :; }; _detect_install_type() { echo deb; }; _get_current_version() { echo "$CUR"; }
_get_latest_release() { echo "$LAT"; }; _update_log() { echo "$*"; }; _update_banner() { :; }
j() { jq -r "$1" "$C"; }
for loc in C en_US.UTF-8 el_GR.UTF-8 zh_CN.UTF-8; do
    export LC_ALL="$loc" 2>/dev/null; rm -f "$C"
    CUR=1.241.1 LAT=1.241.2; _cmd_update_check --cache >/dev/null 2>&1 || true
    [[ "$(j .latest) $(j .available) $(j .eligible)" == "1.241.2 true true" ]] && ok "$loc newer patch: available, eligible" || no "$loc newer" "$(cat "$C")"
    sed -i 's/"timestamp":"[^"]*"/"timestamp":"2026-12-01T00:00:00Z"/' "$C"
    LAT=unknown; out=$(_cmd_update_check --cache 2>&1) && no "$loc failed check must return an error" || ok "$loc failed check returns an error"
    [[ "$(j .latest) $(j .timestamp) $(j .eligible) $(j .reason)" == "1.241.2 2026-12-01T00:00:00Z false blocked_check_failed" ]] \
        && ok "$loc failed check keeps the good value and its time, nothing eligible" || no "$loc failed check" "$(cat "$C")"
    [[ "$(j .failed_attempt)" == 20*Z && "$out" == *"last good result is kept: v1.241.2"* ]] && ok "$loc the failed attempt is recorded and said" || no "$loc attempt" "$out"
    [[ "$(stat -c %Y "$C")" == "$(date -u -d 2026-12-01T00:00:00Z +%s)" ]] && ok "$loc file time = age of the value" || no "$loc file time"
    CUR=1.241.1 LAT=1.99.0; out=$(_cmd_update_check --cache 2>&1)
    [[ "$(j .available) $(j .eligible) $(j .reason)" == "false false blocked_not_newer" && "$out" == *"newer than the latest release"* ]] \
        && ok "$loc older release: not available" || no "$loc older" "$out $(cat "$C")"
done
export LC_ALL=C
VER="$(tr -d '[:space:]' < "$LIBROOT/../../../VERSION" 2>/dev/null || echo 1.241.1)"
view() { env -u NFTBAN_VERSION_LOADED NFTBAN_LIB_DIR="$LIBROOT" NFTBAN_ROOT="$LIBROOT/../../.." NFTBAN_NO_BANNER=1 NFTBAN_CORE_BIN=/x NFTBAN_DAEMON_BIN=/x \
         bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_version.sh"; nftban_cmd_version '"${1:-}" 2>/dev/null; }
printf '{"timestamp":"%s","current":"1.239.0","latest":"1.240.0","available":true,"channel":"stable","eligible":true,"reason":"eligible_patch"}\n' \
    "$(date -u -d '5 days ago' '+%Y-%m-%dT%H:%M:%SZ')" > "$C"
out=$(view)
latest=$(grep 'Latest:' <<<"$out")
[[ "$latest" != *"Latest:       v1.240.0"* && "$latest" == *"found v1.240.0, older than the installed version"* ]] && ok "V older cached value is not shown as latest (installed $VER)" || no "V latest" "$out"
[[ "$out" == *"5 day(s) ago; source: cache of nftban update check"* ]] && ok "V age and source shown" || no "V age" "$out"
[[ "$(view --json | jq -r '.update | .latest + "|" + .age')" == "unknown|5 day(s) ago" ]] && ok "V JSON agrees" || no "V JSON" "$(view --json)"

# Real writer -> real reader, and a cache that holds no version (from lane/v1241-ux03-version-latest).
rm -f "$C"; CUR="$VER" LAT=99.1.2; _cmd_update_check --cache >/dev/null 2>&1 || true
[[ "$(view)" == *"Latest:       v99.1.2 (update available"* ]] && ok "R the written value is shown" || no "R" "$(view)"
for bad in 'garbage' '{"latest":"1.2.3; rm -rf /"}' '{}'; do
    printf '%s\n' "$bad" > "$C"; out=$(grep 'Latest:' <<<"$(view)")
    [[ "$out" == *"unknown (update cache unreadable"* && "$out" != *"rm -rf"* ]] && ok "R unreadable cache is named: $bad" || no "R $bad" "$out"
done

echo "update_latest_cache_v1242: PASS=$P FAIL=$F"
[[ $F -eq 0 ]]
