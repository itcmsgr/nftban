#!/usr/bin/env bash
# =============================================================================
# NFTBan - autoheal reports a failing `permissions enforce` (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="autoheal_enforce_verdict_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="BUG-AUTOHEAL-PERMISSIONS-ENFORCE-SILENT-FAIL-REPORTS-OK (EL9 Enforcing, measured): from the maintenance unit the CLI runs in nftband_t, `nftban permissions enforce` exits 1 with EPERM, and autoheal.sh ran it as `>/dev/null 2>&1 || true`, so the pass ended 'Auto-heal: OK'. S1 the silenced form is gone; S2 a failed enforce sets HEALTH_STATUS=ERROR (the path that makes autoheal exit 1); S3 the summary does not claim 'Permissions enforced' after a failure. B1 runs the real enforce block with a failing fake CLI: FAILED line, the EPERM line, the fix command, failure latched. B2 with a succeeding fake: silent, nothing latched. What enforce repairs is not changed here (D27)."
#
# meta:inventory.files="autoheal_enforce_verdict_v1241_test.sh,cli/lib/nftban/helpers/autoheal.sh"
# meta:inventory.binaries="bash,awk,grep"
# meta:inventory.env_vars="NFTBAN_CMD"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="autoheal_enforce_verdict_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="autoheal"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HEAL="$LIBDIR/helpers/autoheal.sh"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
code=$(grep -v '^[[:space:]]*#' "$HEAL")

echo "=== S1. enforce is not silenced ==="
if grep -qE 'permissions enforce[^|]*>/dev/null 2>&1 \|\| true' <<<"$code"; then
    no "autoheal still runs enforce as >/dev/null 2>&1 || true"
else
    ok "no silenced enforce call"
fi

echo "=== S2/S3. a failed enforce reaches the verdict and the summary ==="
v=$(awk '/_ah_perm_failed:-0}" = "1" \]; then/{f=1; n=0} f{print; if (++n == 3) f=0}' <<<"$code")
grep -q 'HEALTH_STATUS="ERROR"' <<<"$v" && ok "a failed enforce sets HEALTH_STATUS=ERROR" || no "verdict not wired" "[$v]"
grep -q 'Permissions NOT enforced' <<<"$v" && ok "the summary names the failure" || no "summary still claims success" "[$v]"

# The real block, from its first statement to its unset, run with stub loggers.
blk=$(awk '/^_ah_perm_rc=0$/{f=1} f{print} /^unset _ah_perm_out/{f=0}' "$HEAL")
[[ -n "$blk" ]] || no "enforce block not found in autoheal.sh"
run_block() { # run_block <fake-rc>
    printf '#!/usr/bin/env bash\necho "[PERMS] Enforcing file permissions in: /var/lib/nftban"\n[ "%s" = 0 ] || { echo "chown: changing ownership of '"'"'/var/lib/nftban/x'"'"': Operation not permitted"; echo "Permission enforcement failed with errors"; }\nexit %s\n' "$1" "$1" > "$W/nftban"
    chmod 755 "$W/nftban"
    NFTBAN_CMD="$W/nftban" bash -c '
        set -Eeuo pipefail
        log_error() { echo "ERR $*"; }; log_warn() { echo "WRN $*"; }; log_info() { echo "INF $*"; }
        eval "$1"
        echo "LATCH=${_ah_perm_failed:-0}"' _ "$blk" 2>&1
}

echo "=== B1. failing enforce (rc=1) ==="
out=$(run_block 1)
[[ "$out" == *"ERR Permission enforcement FAILED (nftban permissions enforce: exit 1)"* ]] && ok "FAILED line with the exit code" || no "no FAILED line" "[$out]"
[[ "$out" == *"ERR   enforce: chown: changing ownership"*"Operation not permitted"* ]] && ok "the EPERM line is carried" || no "EPERM line missing" "[$out]"
[[ "$out" == *"ERR   Fix: nftban permissions enforce"* ]] && ok "fix command named" || no "fix command missing" "[$out]"
[[ "$out" == *"LATCH=1"* ]] && ok "failure latched" || no "failure not latched" "[$out]"

echo "=== B2. succeeding enforce (rc=0) ==="
out=$(run_block 0)
[[ "$out" == "LATCH=0" ]] && ok "silent, nothing latched" || no "success path" "[$out]"

echo "=== B3/B4. rows a unit may not change: a warning with the command, never OK; mixed with a real error: FAILED ==="
run_out() { # run_out <enforce output>
    printf '%s\n' "$1" > "$W/enforce.txt"
    printf '#!/usr/bin/env bash\ncat "%s"\nexit 1\n' "$W/enforce.txt" > "$W/nftban"; chmod 755 "$W/nftban"
    NFTBAN_CMD="$W/nftban" bash -c '
        set -Eeuo pipefail
        log_error() { echo "ERR $*"; }; log_warn() { echo "WRN $*"; }; log_info() { echo "INF $*"; }
        eval "$1"
        echo "LATCH=${_ah_perm_failed:-0} REFUSED=${_ah_perm_refused:-0}"' _ "$blk" 2>&1
}
na='[PERMS ERROR] not applied: 2 entry(ies) need 0640, first: /var/lib/nftban/x (this process may not change owner or switch account). Run: nftban permissions enforce   (as root, from a shell)'
out=$(run_out "$na"$'\n''[PERMS ERROR] perms_enforce_var_files: 1 command(s) failed'$'\n''[PERMS ERROR] Permission enforcement completed with 1 error(s)')
[[ "$out" == *"LATCH=0 REFUSED=1"* && "$out" != *"ERR "* && "$out" == *"WRN "*"not applied: 2 entry(ies) need 0640, first: /var/lib/nftban/x"*"nftban permissions enforce"* ]] && ok "B3 refused rows: warned with row and command" || no "B3 refused rows" "[$out]"
out=$(run_out "$na"$'\n''[PERMS ERROR] Command failed: chmod'$'\n''[PERMS ERROR] Permission enforcement completed with 2 error(s)')
[[ "$out" == *"LATCH=1 REFUSED=0"* && "$out" == *"ERR Permission enforcement FAILED"* ]] && ok "B4 a real failure beside a refused row: FAILED" || no "B4 mixed" "[$out]"
f=$(awk '/^if \[ "\$\{HEALTH_STATUS:-OK\}" = "ERROR" \]; then$/{f=1} f{print} f&&/^exit 0$/{exit}' <<<"$code")
rc=0; out=$(HEALTH_STATUS=NOT_APPLIED AH_HEALTH_RC=0 bash -c 'log_warn() { echo "WRN $*"; }; log_info() { echo "INF $*"; }; eval "$1"' _ "$f" 2>&1) || rc=$?
[[ $rc -ne 0 && "$out" != *"OK"* && "$out" == *"nftban permissions enforce"* ]] && ok "B5 the pass does not end with OK" || no "B5 final line" "rc=$rc [$out]"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
