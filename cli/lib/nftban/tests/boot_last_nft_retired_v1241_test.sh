#!/usr/bin/env bash
# =============================================================================
# NFTBan - last.nft is never loaded at boot (v1.241 boot stage e)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="boot_last_nft_retired_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-16"
# meta:description="v1.241 boot stage e (doc 21 §7): /var/lib/nftban/snapshots/last.nft had no producer since v0.10.0 and was loaded by install/helpers/firewall-init-with-delay.sh unvalidated with every error ignored (a second boot authority next to the boot projection and E1). S1 the helper (comments stripped) contains no load of it: no 'nft -f', no nft_ipc_apply_ruleset, no flock around nft; S2 a planted file is reported (NOTICE … not loaded); S3 the authority check still precedes 'nftban init'; S4 no shipped code outside tests loads a last.nft (cli/, cmd/, internal/, install/, packaging/); S5 the nft-writes gate no longer allowlists the helper. Hermetic: static reads only."
# meta:inventory.files="install/helpers/firewall-init-with-delay.sh,scripts/ci/check-nft-writes.sh"
# meta:inventory.binaries="bash,grep,sed"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units="nftban-firewall-init.service"
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="boot_last_nft_retired_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="boot"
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
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
H="$ROOT/install/helpers/firewall-init-with-delay.sh"
G="$ROOT/scripts/ci/check-nft-writes.sh"
FAILS=0
ok()  { printf '  [PASS] %s\n' "$1"; }
bad() { printf '  [FAIL] %s\n' "$1"; FAILS=$((FAILS+1)); }
echo "=== boot stage e: last.nft retired ==="
[[ -f "$H" ]] || { bad "subject missing: $H"; echo "=== FAILS=$FAILS ==="; exit 1; }
code="$(sed 's/^[[:space:]]*#.*//' "$H")"

if grep -qE 'nft +-f|nft_ipc_apply_ruleset|flock .* nft( |$)' <<<"$code"; then
    bad "S1 the helper still loads a ruleset: $(grep -m2 -nE 'nft +-f|nft_ipc_apply_ruleset|flock .* nft( |$)' <<<"$code")"
else ok "S1 the helper loads no ruleset (no nft -f, no IPC apply)"; fi

grep -qE 'NOTICE: .*last\.nft present .*not loaded' <<<"$code" \
    && ok "S2 a planted last.nft is reported as not loaded" || bad "S2 no report for a planted last.nft"

auth_line=$(grep -m1 -nE '_nft_ipc_authority\)' <<<"$code"); auth_line=${auth_line%%:*}
init_line=$(grep -m1 -nE '"\$NFTBAN_BIN" init' <<<"$code"); init_line=${init_line%%:*}
[[ -n "$auth_line" && -n "$init_line" && "$auth_line" -lt "$init_line" ]] \
    && ok "S3 the authority decision precedes 'nftban init' (lines $auth_line < $init_line)" || bad "S3 auth=$auth_line init=$init_line"

hits=""
while IFS= read -r -d '' f; do
    case "$f" in */tests/*|*/testdata/*|*_test.go) continue ;; esac
    body="$(sed 's/^[[:space:]]*#.*//; s#^[[:space:]]*//.*##' "$f")"
    if grep -qE '(nft +-f|nft_ipc_apply_ruleset|ReadFile\(|cat ).*last\.nft' <<<"$body"; then hits+=" ${f#"$ROOT"/}"; fi
done < <(find "$ROOT/cli" "$ROOT/cmd" "$ROOT/internal" "$ROOT/install" "$ROOT/packaging" -type f \( -name '*.sh' -o -name '*.go' -o -name '*.service' -o -perm -u+x \) -print0 2>/dev/null)
[[ -z "$hits" ]] && ok "S4 no shipped code loads a last.nft" || bad "S4 loaders:$hits"

if [[ -f "$G" ]]; then
    allow="$(grep -E '^ALLOWED_REGEX=' "$G")"
    [[ "$allow" != *'firewall-init-with-delay'* ]] && ok "S5 the nft-writes gate no longer allowlists the helper" || bad "S5 helper still allowlisted"
else bad "S5 gate missing: $G"; fi

echo "=== boot_last_nft_retired: FAILS=$FAILS ==="
[[ $FAILS -eq 0 ]]
