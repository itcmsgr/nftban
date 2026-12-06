#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.240 — documented/read keys are in the config schema (doctor OK)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="config_schema_read_keys_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-05"
# meta:description="BUG-CONFIG-SCHEMA-MISSING-NFTBAN-EXTERNAL-ADMIN-SSH-PORTS-DOCTOR-FALSE-UNKNOWN: keys that NFTBan reads and documents (NFTBAN_EXTERNAL_ADMIN_SSH_PORTS, NFTBAN_NO_PREREBUILD_LOCKOUT, NFTBAN_PREREBUILD_LOCKOUT_TTL in nftban.conf.local; PIPELINE_ENABLED in conf.d/login/main.conf.local) were UNKNOWN_KEY in `nftban config local doctor`, which drives the installer's 'need attention' upgrade warning. Drives the REAL doctor against a sandbox config with the repo schema: every such key is OK, a typo is still UNKNOWN_KEY. Class guard: every key in the LoginMon config switch (internal/loginmon/module.go) and every NFTBAN_* key read by lib/ssh_admin_port_guard.sh is a schema property. Sandbox only."
# meta:input="nftban_config_local.sh, nftban_config_schema.sh, config-schema.json, internal/loginmon/module.go, lib/ssh_admin_port_guard.sh"
# meta:output="PASS/FAIL per assertion; nonzero on any FAIL"
# meta:depends="bash,jq,grep,sort"
# meta:inventory.files=""
# meta:inventory.binaries="jq,grep,sort,bash"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="config_schema_read_keys_v1240_test"
# meta:ta.owner="core"
# meta:ta.module="config-local"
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
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
export NFTBAN_LIB_DIR="$REPO_ROOT/cli/lib/nftban"
_tmp="$(mktemp -d)"; export NFTBAN_CONFIG_DIR="$_tmp/etc/nftban"
mkdir -p "$NFTBAN_CONFIG_DIR/conf.d/login"
trap 'rm -rf "$_tmp"' EXIT
P=0; F=0; ok(){ P=$((P+1)); echo "  PASS: $1"; }; no(){ F=$((F+1)); echo "  FAIL: $1"; }
SCHEMA="$NFTBAN_LIB_DIR/data/config-schema.json"

# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/lib/env.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/core/nftban_config_schema.sh"
# shellcheck source=/dev/null
source "$NFTBAN_LIB_DIR/core/nftban_config_local.sh"
# doctor exits nonzero by design when issues are found; keep -u + pipefail only.
set +e

# Fixtures: the srv1/srv2/srv3 settings (values from the docs, no host data) + one typo.
cat > "$NFTBAN_CONFIG_DIR/nftban.conf.local" <<'EOF'
NFTBAN_EXTERNAL_ADMIN_SSH_PORTS="2222"
NFTBAN_NO_PREREBUILD_LOCKOUT="1"
NFTBAN_PREREBUILD_LOCKOUT_TTL="2h"
NFTBAN_EXTERNAL_ADMIN_SSH_PORT_TYPO="2222"
EOF
printf 'PIPELINE_ENABLED="true"\n' > "$NFTBAN_CONFIG_DIR/conf.d/login/main.conf.local"

echo "== doctor classification =="
dj=$(nftban_cmd_config_local_doctor --json 2>/dev/null)
cls() { jq -r --arg k "$1" '[.[].keys[]? | select(.key==$k) | .class] | first // "ABSENT"' <<<"$dj"; }
for k in NFTBAN_EXTERNAL_ADMIN_SSH_PORTS NFTBAN_NO_PREREBUILD_LOCKOUT NFTBAN_PREREBUILD_LOCKOUT_TTL PIPELINE_ENABLED; do
    c=$(cls "$k")
    [[ "$c" == "OK" ]] && ok "doctor: $k → OK" || no "doctor: $k → $c (want OK)"
done
c=$(cls NFTBAN_EXTERNAL_ADMIN_SSH_PORT_TYPO)
[[ "$c" == "UNKNOWN_KEY" ]] && ok "doctor: typo still UNKNOWN_KEY" || no "doctor: typo → $c (want UNKNOWN_KEY)"
n_bad=$(jq '[.[].keys[]? | select(.class!="OK")] | length' <<<"$dj")
[[ "$n_bad" == "1" ]] && ok "exactly one key needs attention (the typo)" || no "keys needing attention = $n_bad (want 1)"

echo "== class guard: read keys are schema properties =="
missing=""
mapfile -t login_keys < <(grep -oE 'case "[A-Z0-9_]+"' "$REPO_ROOT/internal/loginmon/module.go" | grep -oE '[A-Z0-9_]+' | sort -u)
[[ ${#login_keys[@]} -gt 10 ]] && ok "LoginMon config switch parsed (${#login_keys[@]} keys)" || no "LoginMon config switch not parsed (${#login_keys[@]})"
mapfile -t guard_keys < <(grep -oE '\$\{NFTBAN_[A-Z0-9_]+:-' "$NFTBAN_LIB_DIR/lib/ssh_admin_port_guard.sh" | grep -oE 'NFTBAN_[A-Z0-9_]+' | grep -v '^NFTBAN_LIB_DIR$\|^NFTBAN_TABLE_IPV4$' | sort -u)
[[ ${#guard_keys[@]} -ge 3 ]] && ok "ssh guard keys parsed (${#guard_keys[@]})" || no "ssh guard keys not parsed (${#guard_keys[@]})"
for k in "${login_keys[@]}" "${guard_keys[@]}"; do
    jq -e --arg k "$k" '.properties | has($k)' "$SCHEMA" >/dev/null 2>&1 || missing+=" $k"
done
[[ -z "$missing" ]] && ok "every read key is in the schema" || no "read keys missing from the schema:$missing"

echo
echo "Results: $P passed, $F failed"
[[ $F -eq 0 ]]
