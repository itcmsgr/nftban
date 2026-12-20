#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 UX-L1 U6 - `nftban profile show` reports detected host resources
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="profile_show_resources_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-20"
# meta:description="v1.241 UX-L1 U6 (UX-RESOURCE-PROFILE-ADAPTIVE-THRESHOLDS-NOT-EXPOSED). Sources the REAL cli/cmd_profile.sh with NFTBAN_LIB_DIR pointing at a sandbox whose bin/nftban-core is a stub answering `resources --json` with the shape cmd/nftban-core/cmd_resources.go emits (and exit 2, a verdict about the health-service limits). R1: profile show prints CPU cores, effective RAM and the resource tier with their source. R2: --json adds a 'resources' object with the same facts and its source. R3: with no nftban-core the section says UNKNOWN (nftban-core not found) and JSON resources is null; nothing is guessed. R4: the help notice no longer claims 'In NFTBan v1.0 ... static profiles' and points to nftban health resources. R5: `nftban scale` help names the set-size scale and says it is not a resource profile. Set PRP_SUBJECT_ROOT to an older tree: R1-R5 FAIL there."
# meta:inventory.files="cli/lib/nftban/cli/cmd_profile.sh,cli/lib/nftban/cli/cmd_scale.sh,cli/lib/nftban/lib/strict.sh"
# meta:inventory.binaries="bash,jq,mktemp"
# meta:inventory.env_vars="PRP_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="profile_show_resources_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="profile"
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
IFS=$'\n\t'
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
ROOT="${PRP_SUBJECT_ROOT:-$REPO}"
SUBJ="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

echo "=== v1.241 U6: profile show reports host resources ==="
[[ -f "$SUBJ/cli/cmd_profile.sh" ]] || { echo "  NOT_EXECUTED: subject missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }
command -v jq >/dev/null 2>&1 || { echo "  NOT_EXECUTED: jq missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }

SB="$(mktemp -d)"
trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/lib/lib" "$SB/lib/bin" "$SB/nocore/lib"
cp "$SUBJ/lib/strict.sh" "$SB/lib/lib/strict.sh"
cp "$SUBJ/lib/strict.sh" "$SB/nocore/lib/strict.sh"
CONF="$SB/nftban.conf.local"
printf '# Configured by: NFTBan Wizard\n# Timestamp: 2026-01-01\nLOGIN_MONITOR_ENABLED="yes"\n' > "$CONF"
cat > "$SB/lib/bin/nftban-core" <<'EOF'
#!/usr/bin/env bash
[[ "$1 $2" == "resources --json" ]] || exit 64
cat <<'J'
{"schema_version":1,"authority":{"facts":"internal/safety","tier":"ClassifyResourceTier","policy":"x"},
 "host":{"resource_tier":"small","tier_reason":"effective RAM below 4 GiB","effective_memory_bytes":2147483648,"available_memory_bytes":1073741824,"cpu_cores":4,"cgroup_limited":false},
 "overall_state":"NOT_PROTECTED"}
J
exit 2
EOF
chmod 0755 "$SB/lib/bin/nftban-core"

run(){ # <lib dir> <args...>
    local lib="$1"; shift
    env -i PATH="/usr/bin:/bin" HOME="$SB" NFTBAN_LIB_DIR="$lib" NFTBAN_CONFIG_LOCAL="$CONF" NFTBAN_CONFIG_MAIN="$SB/nftban.conf" \
        bash -c 'source "$1" && shift && nftban_cmd_profile "$@"' _ "$SUBJ/cli/cmd_profile.sh" "$@" </dev/null 2>&1 || true
}

o="$(run "$SB/lib" show)"
[[ "$o" == *"CPU cores:      4"* && "$o" == *"Effective RAM:  2048 MiB"* && "$o" == *"Resource tier:  small (effective RAM below 4 GiB)"* && "$o" == *"source: nftban-core resources"* ]] \
    && ok "R1 show: CPU cores, effective RAM, tier, with the source" || no "R1" "$o"
o="$(run "$SB/lib" show --json)"
jq -e '.resources.cpu_cores == 4 and .resources.effective_memory_bytes == 2147483648 and .resources.resource_tier == "small" and (.resources.source | startswith("nftban-core resources")) and .settings.login_monitor == "yes"' <<<"$o" >/dev/null 2>&1 \
    && ok "R2 --json: additive resources object; settings unchanged" || no "R2" "$o"
o="$(run "$SB/nocore" show)"; j="$(run "$SB/nocore" show --json)"
[[ "$o" == *"UNKNOWN (nftban-core not found)"* && "$o" != *"CPU cores:"* ]] && jq -e '.resources == null' <<<"$j" >/dev/null 2>&1 \
    && ok "R3 no nftban-core: UNKNOWN, JSON resources null" || no "R3" "$o / $j"
o="$(run "$SB/lib" help)"
[[ "$o" != *"In NFTBan v1.0"* && "$o" == *"nftban health resources"* ]] && ok "R4 help notice: no v1.0 claim, points to nftban health resources" || no "R4" "$o"
s="$(env -i PATH="/usr/bin:/bin" NFTBAN_LIB_DIR="$SB/lib" bash -c 'source "$1" >/dev/null 2>&1; nftban_cmd_scale_help' _ "$SUBJ/cli/cmd_scale.sh" 2>&1 || true)"
[[ "$s" == *"set-size scale"* && "$s" == *"not a host resource"* ]] && ok "R5 scale help: set-size scale, not a resource profile" || no "R5" "$s"

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
