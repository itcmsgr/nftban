#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: registry marks commands whose default writes as state-changing
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="registry-mutating-defaults-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="registry_mutating_defaults_v1241_test"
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
# meta:description="BUG-HELP-REGISTRY-MUTATES-FALSE-FOR-MUTATING-DEFAULTS (CI-A021). Up to v1.240 commands.registry.yml marked snapshot and support mutates: false, so `nftban help --all` showed them unmarked (= read-only), although `nftban snapshot` defaults to create (writes a snapshot) and `nftban support` writes a .tar.gz archive by default; `nftban module --help` said 'All validation commands are READ-ONLY / No files are modified' although --save writes a file and --email sends mail. Reads the authority (cmd_snapshot.sh default verb, cmd_support.sh archive writer and --quick, cmd_module.sh --save/--email) and the registry (yq or python3+PyYAML) and the module help text. A negative arm replays the v1.240 registry values and must FAIL. NFTBAN_TEST_REGISTRY can point at another registry copy (BEFORE run). Static, hermetic."
# meta:inventory.files="commands.registry.yml,cli/lib/nftban/cli/cmd_snapshot.sh,cli/lib/nftban/cli/cmd_support.sh,cli/lib/nftban/cli/cmd_module.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
REGISTRY="${NFTBAN_TEST_REGISTRY:-$ROOT/commands.registry.yml}"
MODULE_SH="${NFTBAN_TEST_MODULE_SH:-$LIB_DIR/cli/cmd_module.sh}"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

reg_json() {  # $1 = registry file
    if command -v yq >/dev/null 2>&1 && [[ "$(yq --version 2>/dev/null || true)" == *mikefarah* ]]; then
        yq -o=json '.' "$1"
    elif command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' 2>/dev/null; then
        python3 -c 'import json,sys,yaml; json.dump(yaml.safe_load(open(sys.argv[1])), sys.stdout)' "$1"
    else
        return 1
    fi
}
# rc 0 when the registry JSON marks the mutating defaults truthfully
registry_ok() {
    # m: the mutates value as a string, "absent" when the key is missing (jq `//` would
    # also replace an explicit false, so has() is used).
    jq -e '
        def m: if type == "object" and has("mutates") then (.mutates | tostring) else "absent" end;
        (.snapshot | m) as $s
        | ($s == "true" or $s == "conditional")
          and (.snapshot.subcommands.create | m) == "true"
          and (.snapshot.subcommands.list | m) == "false"
          and ((.support | m) == "true" or (.support | m) == "conditional")
          and (.support.subcommands["--quick"] | m) == "false"
    ' "$1" >/dev/null 2>&1
}

echo "=== registry: mutating defaults are marked ==="
# authority
grep -q 'local subcmd="${1:-create}"' "$LIB_DIR/cli/cmd_snapshot.sh" \
    && ok "A1 authority: nftban snapshot defaults to create" || bad "A1 snapshot default verb changed: re-read cmd_snapshot.sh"
grep -q 'tar -czf' "$LIB_DIR/cli/cmd_support.sh" && grep -q -- '--quick        Quick diagnostics to terminal (no file)' "$LIB_DIR/cli/cmd_support.sh" \
    && ok "A2 authority: support writes an archive; --quick writes no file" || bad "A2 support authority changed"
grep -q -- '--save FILE' "$MODULE_SH" && grep -q -- '--email ADDR' "$MODULE_SH" \
    && ok "A3 authority: module reports take --save FILE and --email ADDR" || bad "A3 module options changed"

if ! reg_json "$REGISTRY" > "$W/reg.json"; then
    echo "NOT_EXECUTED: neither yq (mikefarah) nor python3+PyYAML can read the registry"; exit 1
fi
registry_ok "$W/reg.json" && ok "R1 snapshot (create) and support (archive) are state-changing; list and --quick are read-only" \
    || bad "R1 registry: snapshot=$(jq -c '.snapshot.mutates' "$W/reg.json") support=$(jq -c '.support.mutates' "$W/reg.json")"
if grep -q 'All validation commands are READ-ONLY' "$MODULE_SH" || grep -q '✔ No files are modified' "$MODULE_SH"; then
    bad "M1 module help still says read-only / no files modified"
else
    grep -q 'Read-only unless --save or --email' "$MODULE_SH" && ok "M1 module help: read-only unless --save or --email" \
        || bad "M1 module help has no scoped read-only line"
fi

# Negative arm: the v1.240 values must fail the same check
jq '.snapshot.mutates = false | .snapshot.subcommands.create = {description: "Create a new snapshot"}
    | .support.mutates = false' "$W/reg.json" > "$W/old.json"
registry_ok "$W/old.json" && bad "N1 the v1.240 registry values passed (check is blind)" \
    || ok "N1 the v1.240 registry values fail the check"

echo "=== registry_mutating_defaults: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
