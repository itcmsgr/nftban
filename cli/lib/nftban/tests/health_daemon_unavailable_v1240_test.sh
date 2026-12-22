#!/usr/bin/env bash
# =============================================================================
# NFTBan - nftban health: an unmeasured daemon state says so (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="health_daemon_unavailable_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="CLI audit 2026-12-06: with no nft the validator returns before its daemon check (internal/validator/validator.go Validate early return), service_state.nftband is empty and `nftban health` printed an empty 'Daemon:' line. Drives the real nftban_health_cmd_truth with a stub nftban-validate that returns that document (status down, nftband '', one critical kernel finding) and asserts the Daemon line reads 'unavailable — not checked: <the critical finding>'; with a measured state (RUNNING) the line is unchanged. Temp lib copy; no service, nft or firewall touched."
#
# meta:inventory.files="health_daemon_unavailable_v1240_test.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_LOG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="health_daemon_unavailable_v1240_test"
# meta:ta.owner="cli"
# meta:ta.module="health"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cp -a "$SRC_LIB" "$tmp/lib"
mkdir -p "$tmp/lib/bin" "$tmp/etc" "$tmp/data" "$tmp/log" "$tmp/stubs"
for t in nft systemctl; do printf '#!/bin/sh\nexit 1\n' > "$tmp/stubs/$t"; chmod 0755 "$tmp/stubs/$t"; done
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

# mkvalidator <nftband state> <exit code>
mkvalidator() {
    cat > "$tmp/lib/bin/nftban-validate" <<EOF
#!/bin/bash
cat <<'JSON'
{"schema_version":"1.84.0","status":"down","service_state":{"nftband":"$1","timer_count":0},"modules":{},"consistency":{"kernel_vs_validator":"unknown"},"counters_phase":"contract","findings":[{"code":"VAL-NFT-001","severity":"critical","component":"kernel","message":"Failed to load nftables ruleset: nft: executable file not found in \$PATH"}]}
JSON
exit $2
EOF
    chmod 0755 "$tmp/lib/bin/nftban-validate"
}

render() {
    NFTBAN_LIB_DIR="$tmp/lib" NFTBAN_CONFIG_DIR="$tmp/etc" NFTBAN_DATA_DIR="$tmp/data" NFTBAN_LOG_DIR="$tmp/log" \
    NFTBAN_NO_BANNER=1 PATH="$tmp/stubs:$PATH" timeout 60 bash -c '
        # cli/sbin/nftban sources env.sh before any cmd_*.sh (nftban_mktemp, v1.241)
        source "$NFTBAN_LIB_DIR/lib/env.sh" >/dev/null 2>&1
        source "$NFTBAN_LIB_DIR/cli/cmd_health.sh" >/dev/null 2>&1; set +e +u; trap - ERR
        nftban_health_cmd_truth false false' 2>/dev/null </dev/null || true
}

mkvalidator "" 2
out=$(render)
line=$(grep -E '^  Daemon: ' <<< "$out") || fail "no Daemon line: $out"
[[ "$line" =~ Daemon:[[:space:]]+unavailable\ —\ not\ checked:\ Failed\ to\ load\ nftables\ ruleset ]] \
    || fail "unmeasured daemon state not explained: '$line'"
pass "no daemon measurement: '${line#  }'"

mkvalidator "RUNNING" 2
out=$(render)
line=$(grep -E '^  Daemon: ' <<< "$out") || fail "no Daemon line (RUNNING): $out"
[[ "$line" =~ Daemon:[[:space:]]+RUNNING$ ]] || fail "measured daemon state changed: '$line'"
pass "measured daemon state unchanged: '${line#  }'"
echo "ALL PASS"
