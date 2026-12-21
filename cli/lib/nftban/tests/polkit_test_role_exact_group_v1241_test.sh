#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 row 1319 - `nftban polkit test` role uses an exact group match
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="polkit_test_role_exact_group_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-20"
# meta:description="v1.241 HANDLES row 1319. nftban_polkit_test decided the role with `grep -qw nftban`, which also matches 'nftban-auditor' ('-' is a word boundary): an auditor-only user was reported as [OPERATOR]. Sources the REAL cli/cmd_polkit.sh with a stub `id` (group lists only; no account is created) and a stub nft that fails. P1 auditor only -> [AUDITOR]; P2 nftban only -> [OPERATOR]; P3 both -> [OPERATOR]; P4 neither (a look-alike group 'nftban-old') -> [NONE]. Set PRP_SUBJECT_ROOT to an older tree: P1 and P4 FAIL there."
# meta:inventory.files="cli/lib/nftban/cli/cmd_polkit.sh"
# meta:inventory.binaries="bash,mktemp"
# meta:inventory.env_vars="PRP_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="polkit_test_role_exact_group_v1241_test"
# meta:ta.owner="security"
# meta:ta.module="polkit"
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
MOD="$ROOT/cli/lib/nftban/cli/cmd_polkit.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

echo "=== v1.241 row 1319: polkit test role ==="
[[ -f "$MOD" ]] || { echo "  NOT_EXECUTED: $MOD missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }

SB="$(mktemp -d)"
trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin" "$SB/lib"
printf '#!/usr/bin/env bash\n[[ "$1" == -nG ]] && { echo "$FAKE_GROUPS"; exit 0; }\nexit 1\n' > "$SB/bin/id"
printf '#!/usr/bin/env bash\nexit 1\n' > "$SB/bin/nft"
chmod 0755 "$SB/bin/id" "$SB/bin/nft"

role(){ # <groups> -> the first role tag printed
    local out
    out="$(env -i PATH="$SB/bin:/usr/bin:/bin" MOD="$MOD" NFTBAN_LIB_DIR="$SB/lib" FAKE_GROUPS="$1" bash -c '
        # shellcheck source=/dev/null
        source "$MOD"
        nftban_polkit_test f2testuser
    ' 2>&1 || true)"
    [[ "$out" =~ \[(OPERATOR|AUDITOR|NONE)\] ]] && printf '%s' "${BASH_REMATCH[0]}"
    return 0
}
r="$(role "f2testuser nftban-auditor")"; [[ "$r" == "[AUDITOR]" ]] && ok "P1 auditor only -> [AUDITOR]" || no "P1" "$r"
r="$(role "f2testuser nftban")";         [[ "$r" == "[OPERATOR]" ]] && ok "P2 nftban only -> [OPERATOR]" || no "P2" "$r"
r="$(role "f2testuser nftban-auditor nftban")"; [[ "$r" == "[OPERATOR]" ]] && ok "P3 both -> [OPERATOR]" || no "P3" "$r"
r="$(role "f2testuser nftban-old wheel")";      [[ "$r" == "[NONE]" ]] && ok "P4 look-alike group only -> [NONE]" || no "P4" "$r"

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
