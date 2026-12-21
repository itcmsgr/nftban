#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 HD-07: registry and completion list the firewall recovery verbs
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="registry-firewall-recovery-verbs-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="registry_firewall_recovery_verbs_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-help"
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
# meta:description="External Validation review v0.2 HD-07. Up to v1.240 cmd_firewall.sh dispatched `firewall confirm`, `rollback`, `render-boot` and `forward`, and `rebuild` took --confirm[=SECONDS], but commands.registry.yml (which drives help --all, per-verb help and completion) listed none of them. For each verb: the dispatcher arm exists (authority), the registry lists it with its mutates value, bash completion offers it; rebuild has the --confirm option; forward status/list are read-only. NFTBAN_TEST_REGISTRY / NFTBAN_TEST_COMPLETION can point at other copies (BEFORE run). Static, hermetic; reads the registry with yq or python3+PyYAML."
# meta:inventory.files="commands.registry.yml,install/bash-completion/nftban,cli/lib/nftban/cli/cmd_firewall.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
REGISTRY="${NFTBAN_TEST_REGISTRY:-$ROOT/commands.registry.yml}"
COMPLETION="${NFTBAN_TEST_COMPLETION:-$ROOT/install/bash-completion/nftban}"
FW="$LIB_DIR/cli/cmd_firewall.sh"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

if command -v yq >/dev/null 2>&1 && [[ "$(yq --version 2>/dev/null || true)" == *mikefarah* ]]; then
    yq -o=json '.' "$REGISTRY" > "$W/reg.json"
elif command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' 2>/dev/null; then
    python3 -c 'import json,sys,yaml; json.dump(yaml.safe_load(open(sys.argv[1])), sys.stdout)' "$REGISTRY" > "$W/reg.json"
else
    echo "NOT_EXECUTED: neither yq (mikefarah) nor python3+PyYAML can read the registry"; exit 1
fi
fw_cmds=$(sed -n 's/^ *local firewall_cmds="\(.*\)"$/\1/p' "$COMPLETION")

echo "=== firewall recovery verbs: dispatcher, registry, completion ==="
for v in confirm rollback render-boot forward; do
    grep -qE "^        ${v}\)" "$FW" || { bad "D-$v dispatcher arm missing in cmd_firewall.sh (authority changed)"; continue; }
    m=$(jq -r --arg v "$v" '.firewall.subcommands[$v] | if type == "object" and has("mutates") then (.mutates | tostring) else "absent" end' "$W/reg.json")
    [[ "$m" == true || "$m" == conditional ]] && ok "R-$v registered (mutates: $m)" || bad "R-$v not in the registry (mutates: $m)"
    [[ " $fw_cmds " == *" $v "* ]] && ok "C-$v offered by completion" || bad "C-$v missing from completion"
done
jq -e '.firewall.subcommands.rebuild.options["--confirm"] != null' "$W/reg.json" >/dev/null \
    && ok "R-rebuild --confirm option registered" || bad "R-rebuild --confirm missing"
jq -e '[.firewall.subcommands.forward.subcommands.status.mutates, .firewall.subcommands.forward.subcommands.list.mutates] == [false, false]' "$W/reg.json" >/dev/null \
    && ok "R-forward status and list are read-only" || bad "R-forward status/list mutates wrong"

echo "=== registry_firewall_recovery_verbs: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
