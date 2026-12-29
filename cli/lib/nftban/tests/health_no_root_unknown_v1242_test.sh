#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: health without the right to read says UNKNOWN
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_no_root_unknown_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="health_no_root_unknown_v1242_test"
# meta:ta.owner="health"
# meta:ta.module="health"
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
# meta:description="HEALTH-NO-ROOT-READINESS. For an account that may not read the kernel ruleset nftban health says UNKNOWN for Operational and Upgrade readiness, shows the refused read as UNKNOWN and names the operator group or root, never sudo. An operator whose routed validator answers gets that result. The kernel checks of the diagnostics are UNKNOWN on a refused read and stay a fault when the table is really missing. Under root the subject runs as an account without rights."
# meta:inventory.files="cli/lib/nftban/cli/cmd_health.sh,cli/lib/nftban/core/nftban_output.sh,cli/lib/nftban/core/nftban_health_checks_security.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
is()  { [[ "$2" == "$3" ]] && ok "$1: $2" || bad "$1: want '$3', got '$2'"; }
umask 022
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
mkdir -p "$W/etc/forward.d" "$W/data/state" "$W/data/botguard" "$W/state" "$W/log" "$W/cache" "$W/stubs"
printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=UPDATE\n' > "$W/state/install_state"   # a host where NFTBan may write rules
mkdir -p "$W/lib/bin"
cp -r --no-preserve=mode "$LIB/core" "$LIB/cli" "$LIB/lib" "$LIB/helpers" "$W/lib/"
# EUID decides in this code: under root the subject runs as an account without rights.
AS=(); if [[ $EUID -eq 0 ]]; then command -v setpriv >/dev/null || { echo "SKIP: setpriv missing"; exit 0; }; AS=(setpriv --reuid=65534 --regid=65534 --clear-groups); fi
cat > "$W/lib/bin/nftban-validate" <<'EOF'
#!/bin/sh
echo '{"schema_version":"1.84.0","status":"unknown","findings":[{"code":"VAL-SYSTEM-001","severity":"critical","component":"system","message":"Failed to load nftables ruleset: Operation not permitted"}]}'
exit 2
EOF
cat > "$W/stubs/nft" <<'EOF'
#!/bin/sh
[ -e "$HOME/missing" ] && { echo "Error: No such file or directory" >&2; exit 1; }
echo "Operation not permitted (you must be root)" >&2; exit 1
EOF
printf '#!/bin/sh\nexit 0\n' > "$W/stubs/systemctl"
chmod 755 "$W" "$W/stubs/"* "$W/lib/bin/nftban-validate"; chmod 777 "$W/cache" "$W/log" "$W/state"
box() {
    env -i HOME="$W" PATH="$W/stubs:$PATH" LC_ALL="${LC_ALL:-C}" NFTBAN_LIB_DIR="$W/lib" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/state" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" TMPDIR="$W/cache" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1.242.0 ROUTED="$ROUTED" timeout 90 ${AS[@]+"${AS[@]}"} bash -c 'cd /
        source "$NFTBAN_LIB_DIR/core/nftban_health.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/core/nftban_output.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/cmd_health.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/lib/nftban_service_control.sh" >/dev/null 2>&1; set +e +u; trap - ERR
        nftban_validator_json_routed() { if [ -n "$ROUTED" ]; then echo "$ROUTED"; return 0; fi; "$NFTBAN_LIB_DIR/bin/nftban-validate" --json; }
        '"$1" 2>/dev/null </dev/null || true
}
echo "=== plain health ==="
ROUTED=""; T="$(box 'rc=0; nftban_health_cmd_truth false false || rc=$?')"
line() { sed -n "s/^ *$1: *//p" <<<"$T"; }
is "A1 Overall" "$(line Overall)" UNKNOWN
is "A2 Operational" "$(line Operational)" UNKNOWN
is "A3 Upgrade readiness" "$(line 'Upgrade readiness')" UNKNOWN
is "A4 Action needed" "$(line 'Action needed')" VERIFY
[[ "$T" == *"needs the operator group (nftban) or root"* ]] && ok "A5 says who can run the full check" || bad "A5 no hint"
[[ "$T" == *"[UNKNOWN] VAL-SYSTEM-001"* && "$T" != *"[CRITICAL]"* ]] && ok "A6 the refused read is UNKNOWN" || bad "A6 $(grep VAL- <<<"$T")"
[[ "$T" == *sudo* ]] && bad "A7 advises sudo" || ok "A7 no sudo"
ROUTED='{"schema_version":"1.84.0","status":"protected","findings":[]}'; T="$(box 'rc=0; nftban_health_cmd_truth false false || rc=$?')"
is "B1 operator with the routed result: Overall" "$(line Overall)" PROTECTED
[[ "$T" != *VAL-SYSTEM-001* ]] && ok "B2 no refused read shown" || bad "B2 $T"

echo "=== diagnostics checks ==="
chk() { box "nftban_health_check_$1 >/dev/null 2>&1; echo \"\${NFTBAN_HEALTH_RESULTS[$1]:-none} \${#NFTBAN_HEALTH_ERRORS[@]} \$HEALTH_UNKNOWN\""; }
for c in nftables_security nft_schema; do
    o="$(chk "$c")"; [[ "$o" == "${o##* } 0 ${o##* }" && -n "$o" ]] && ok "C $c: a refused read is UNKNOWN and no error" || bad "C $c: result, errors, UNKNOWN code = $o"
done
touch "$W/missing"; o="$(chk nftables_security)"
[[ -n "$o" && "${o%% *}" != "${o##* }" && "${o%% *}" != 0 ]] && ok "D a table that is really missing stays a fault" || bad "D $o"

echo "=== health_no_root_unknown_v1242_test: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
