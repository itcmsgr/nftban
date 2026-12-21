#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 UX-L1 U17 - permissions check expects what enforce sets
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="permissions_check_dormant_owner_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-20"
# meta:description="v1.241 UX-L1 U17 (BUG-PERMISSIONS-SURICATA-DIR-OWNER-EXPECTED-WHEN-NOT-INSTALLED). Sources the REAL core/nftban_permissions.sh and runs nftban_permissions_check over a one-entry FHS table in a sandbox dir; a stub stat reports the owner (no chown, no root). A1: spec owner account absent, dir root:<group> -> no ownership warning, INFO 'module dormant' (enforce falls back to root:<group>). A2: spec owner absent, dir owned by someone else -> warns 'expected: root:<group>'. A3: spec owner exists, dir root -> still warns (the fallback does not hide a real mismatch). Set PRP_SUBJECT_ROOT to an older tree: A1 FAILS there."
# meta:inventory.files="cli/lib/nftban/core/nftban_permissions.sh,cli/lib/nftban/core/nftban_fhs_spec.sh"
# meta:inventory.binaries="bash,id,mktemp"
# meta:inventory.env_vars="PRP_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="permissions_check_dormant_owner_v1241_test"
# meta:ta.owner="packaging"
# meta:ta.module="permissions"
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
LIB="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

echo "=== v1.241 U17: permissions check and an absent optional-module owner ==="
[[ -f "$LIB/core/nftban_permissions.sh" ]] || { echo "  NOT_EXECUTED: subject missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }

SB="$(mktemp -d)"
trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin" "$SB/log/suricata"
# Stub stat: "%U" -> $ST_OWNER, "%G" -> $ST_GROUP, "%a" -> 2770 (the path is the last argument).
cat > "$SB/bin/stat" <<'EOF'
#!/usr/bin/env bash
case "$2" in %U) echo "$ST_OWNER" ;; %G) echo "$ST_GROUP" ;; %a) echo 2770 ;; *) exit 1 ;; esac
EOF
chmod 0755 "$SB/bin/stat"
ABSENT="f2nosuchacct$$"          # an account that does not exist
PRESENT="$(id -un)"              # an account that does exist (the test runner)

# check <spec owner> <actual owner>: nftban_permissions_check output (stdout+stderr) for one dir.
check(){
    env -i PATH="$SB/bin:/usr/bin:/bin" LIB="$LIB" D="$SB/log/suricata" SPEC_OWNER="$1" ST_OWNER="$2" ST_GROUP=nftban \
        NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$SB/log" bash -c '
        # shellcheck source=/dev/null
        source "$LIB/core/nftban_permissions.sh"
        NFTBAN_FHS_DIRECTORIES=()
        NFTBAN_FHS_DIRECTORIES["$D"]="2770|$SPEC_OWNER|nftban|test"
        nftban_permissions_check
    ' 2>&1 || true
}

o="$(check "$ABSENT" root)"
[[ "$o" != *"wrong ownership"* && "$o" == *"does not exist (module dormant); expecting root:nftban"* ]] \
    && ok "A1 owner account absent + dir root:nftban -> no warning, INFO module dormant" || no "A1" "$o"
o="$(check "$ABSENT" daemon)"
[[ "$o" == *"wrong ownership: daemon:nftban (expected: root:nftban)"* ]] \
    && ok "A2 owner account absent + dir daemon:nftban -> warns, expected root:nftban" || no "A2" "$o"
o="$(check "$PRESENT" root)"
[[ "$o" == *"wrong ownership: root:nftban (expected: $PRESENT:nftban)"* && "$o" != *"module dormant"* ]] \
    && ok "A3 owner account exists + dir root -> still warns (fallback hides nothing)" || no "A3" "$o"

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
