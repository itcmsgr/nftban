#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: plain nftban health runs the forward checks
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_forward_checks_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="health_forward_checks_v1242_test"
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
# meta:description="HEALTH-FORWARD-CHECKS. The four forward checks of nftban health diagnostics are findings of plain nftban health, in text and JSON; a check without a result is UNKNOWN; the verdict word and the exit code stay those of the validator. F runs the real route check: a stored route row that names a missing interface is a finding. Sandbox with a stub validator; no firewall change."
# meta:inventory.files="cli/lib/nftban/cli/cmd_health.sh,cli/lib/nftban/core/nftban_health_checks_security.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
is()  { [[ "$2" == "$3" ]] && ok "$1: $2" || bad "$1: want '$3', got '$2'"; }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
mkdir -p "$W/etc/forward.d" "$W/data/state" "$W/data/botguard" "$W/state" "$W/log" "$W/cache" "$W/stubs"
printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=UPDATE\n' > "$W/state/install_state"   # a host where NFTBan may write rules
mkdir -p "$W/lib/bin"; cp -r "$LIB/core" "$LIB/cli" "$LIB/lib" "$LIB/helpers" "$W/lib/"
printf '#!/bin/sh\nexit 1\n' > "$W/stubs/nft"; printf '#!/bin/sh\nexit 0\n' > "$W/stubs/systemctl"
printf '#!/bin/sh\ncase "$*" in "-o link show") printf "1: lo: <UP>\\n2: eth0: <UP>\\n" ;; *) exit 0 ;; esac\n' > "$W/stubs/ip"
printf '#!/bin/sh\necho %s\n' "'"'{"schema_version":"1.84.0","status":"protected","findings":[]}'"'" > "$W/lib/bin/nftban-validate"
chmod 755 "$W/stubs/"* "$W/lib/bin/nftban-validate"
LIB="$W/lib"
box() {
    env -i HOME="$W" PATH="$W/stubs:$PATH" LC_ALL="${LC_ALL:-C}" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/state" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1.242.0 PRE="$PRE" timeout 90 bash -c "$1" 2>/dev/null </dev/null || true
}
# Args: shell text that replaces checks. Sets T (text), J (json findings), R (exit code of the json run), L (recorded level).
health() {
    PRE="$1"
    T="$(box 'source "$NFTBAN_LIB_DIR/core/nftban_health.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/core/nftban_output.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/cmd_health.sh" >/dev/null 2>&1; set +e +u; trap - ERR; eval "$PRE"; rc=0; nftban_health_cmd_truth false false || rc=$?')"
    J="$(box 'source "$NFTBAN_LIB_DIR/core/nftban_health.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/core/nftban_output.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/cmd_health.sh" >/dev/null 2>&1; set +e +u; trap - ERR; eval "$PRE"; rc=0; nftban_health_cmd_truth true false || rc=$?; echo "{\"rc\":$rc,\"level\":\"$_NFTBAN_HEALTH_FINDING_LEVEL\"}"' | jq -cs '[.[0].status, [.[0].findings[] | [.code, .severity]], .[1].rc, .[1].level]' 2>&1)"
}
ALLOK='for f in egress route_subnet wan_internal hostzone_whitelist; do eval "nftban_health_check_forward_$f() { NFTBAN_HEALTH_RESULTS[forward_$f]=0; }"; done'
health "$ALLOK"
is "A all four are fine" "$J" '["protected",[],0,"none"]'
health "$ALLOK"'; nftban_health_check_forward_egress() { NFTBAN_HEALTH_RESULTS[forward_egress]=1; NFTBAN_HEALTH_WARNINGS+=("FWD-EGRESS-BRIDGE-MISSING: br-x is missing"); return 1; }'
is "B one warns" "$J" '["protected",[["FWD-EGRESS-BRIDGE-MISSING","warn"]],0,"warn"]'
[[ "$T" == *"FWD-EGRESS-BRIDGE-MISSING: br-x is missing"* ]] && ok "C text names it" || bad "C $(grep -A4 Findings <<<"$T")"
health "$ALLOK"'; nftban_health_check_forward_egress() { return 1; }'
is "D a check without a result" "$J" '["protected",[["FWD-CHECK-UNKNOWN","warn"]],0,"unknown"]'
cp "$W/lib/bin/nftban-validate" "$W/validate.plain"
printf '#!/bin/sh\necho %s\n' "'"'{"schema_version":"1.84.0","status":"protected","findings":[{"code":"VAL-PORTSCAN-003","severity":"warn","component":"module","message":"PortScan detection runs UNKNOWN"}]}'"'" > "$W/lib/bin/nftban-validate"
health "$ALLOK"
is "E PortScan runs that nobody can tell are unknown, not fine" "$J" '["protected",[["VAL-PORTSCAN-003","warn"]],0,"unknown"]'
cp "$W/validate.plain" "$W/lib/bin/nftban-validate"
echo "route|4|br-gone|192.0.2.64/26|eth0|any|tcp|443|accept" > "$W/etc/forward.d/forward.conf"
health "${ALLOK/route_subnet /}"
[[ "$T" == *"FWD-ROUTE-SUBNET-MISMATCH: "*"no interface named br-gone"* ]] && ok "F a route row with a missing interface, real check" || bad "F $(grep -A4 Findings <<<"$T")"

echo "=== health_forward_checks_v1242_test: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
