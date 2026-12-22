#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 D23: storing the PRO token never widens /etc/nftban; the token is declared
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="pro_token_dir_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 D23. Before, _pro_write_token_secure ran chmod 755 on the token's directory (cmd_pro.sh:117), opening /etc/nftban (package: root:nftban 0750) to every local account on each enroll, and pro.token had no FHS entry. K1: the REAL _pro_write_token_secure into a sandbox 0750 directory leaves it 0750 and writes the token 0640 (root:nftban, or root:root without the group, when run as root), no temp left. K2: the generated exact-entry policy declares /etc/nftban/pro.token root:nftban 0640, and (root, nftban group present) restores a token left 0644 in place. K3: the policy has no entry for /etc/nftban/pro.consent (restoring its owner would make a record root did not write trusted). Set PTD_SUBJECT_ROOT to an older tree: K1 and K2 must FAIL there. Synthetic token value; sandbox only."
# meta:input="cli/lib/nftban/cli/cmd_pro.sh,cli/lib/nftban/setup/fhs-state-policy.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,stat,grep"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,stat,grep"
# meta:inventory.env_vars="PTD_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (the K2 restore arm runs only as root)"
# meta:ta.id="pro_token_dir_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="pro"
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
LIBDIR="${PTD_SUBJECT_ROOT:-$(cd "$HERE/.." && pwd)}"
PASS=0; FAIL=0; SKIP=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }; sk(){ SKIP=$((SKIP+1)); echo "  [SKIP] $1"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
TOK="F2-SENTINEL-PRO-TOKEN-NOT-A-SECRET-0000"

echo "=== K1. the REAL token writer keeps the directory 0750 ==="
D="$W/etc"; mkdir -p "$D"; chmod 0750 "$D"
bash -c 'source "$1" >/dev/null 2>&1; set +e; _pro_write_token_secure "$2" "$3"' _ "$LIBDIR/cli/cmd_pro.sh" "$TOK" "$D/pro.token" >/dev/null 2>&1
dm=$(stat -c '%a' "$D"); tm=$(stat -c '%a' "$D/pro.token" 2>/dev/null)
[[ "$dm" == 750 ]] && ok "K1 directory stays 0750" || no "K1 directory widened to $dm"
if [[ "$tm" == 640 && "$(cat "$D/pro.token")" == "$TOK" && -z "$(find "$D" -name '*.tmp.*')" ]]; then
    ok "K1 token written 0640, no temp left"
else
    no "K1 token mode=$tm"
fi
if [[ $EUID -eq 0 ]]; then
    og=$(stat -c '%U:%G' "$D/pro.token")
    [[ "$og" == root:nftban || ( "$og" == root:root && ! $(getent group nftban) ) ]] && ok "K1 token owner $og" || no "K1 token owner $og"
fi

echo "=== K2/K3. the generated exact-entry policy ==="
POL="$LIBDIR/setup/fhs-state-policy.sh"
L=$(grep -E '^    _nftban_fhs_exact file [^ ]+ [0-7]+ "/etc/nftban/pro\.token"$' "$POL")
[[ "$L" == '    _nftban_fhs_exact file root:nftban 0640 "/etc/nftban/pro.token"' ]] \
    && ok "K2 policy declares /etc/nftban/pro.token root:nftban 0640" || no "K2 policy line: ${L:-none}"
if [[ $EUID -eq 0 ]] && getent group nftban >/dev/null && [[ -n "$L" ]]; then
    E="$W/r/etc/nftban"; mkdir -p "$E"; chown root:root "$W/r" "$W/r/etc" "$E"; chmod 0750 "$E"
    printf '%s' "$TOK" > "$E/pro.token"; chmod 0644 "$E/pro.token"
    bash -c 'source "$1"; eval "$2"' _ "$POL" "${L//\/etc\/nftban/$E}" >/dev/null 2>&1
    st=$(stat -c '%U:%G %a' "$E/pro.token")
    [[ "$st" == "root:nftban 640" ]] && ok "K2 a token left 0644 is restored to root:nftban 0640" || no "K2 after policy: $st"
else
    sk "K2 restore needs root and the nftban group"
fi
grep -qF '"/etc/nftban/pro.consent"' "$POL" && no "K3 the policy restores pro.consent (would launder an untrusted record)" \
    || ok "K3 no restoring entry for pro.consent"

echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[[ $FAIL -eq 0 ]]
