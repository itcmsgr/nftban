#!/usr/bin/env bash
# =============================================================================
# NFTBan - `nftban sync` has no CLI EUID gate; the daemon authorizes (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="sync_no_euid_gate_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-16"
# meta:description="v1.241 row 1006 stage (d): nftban_sync_full refused every non-root caller with 'PolicyKit/polkit authorization failed or insufficient privileges' before it reached nftban-core, although `nftban-core sync` is one IPC request that the daemon authorizes by peer role (root, NFTBan user and service account may sync; suricata and non-members are refused by the daemon). The REAL library runs as a NON-ROOT identity (the current user, or nobody via runuser/setpriv when the test runs as root) with a stub nftban-core that records its argv: the stub must be reached with the requested arguments and its exit code returned as is (0 and 3). On the pre-fix library the stub is never reached. Sandbox stub only; no daemon or kernel is touched."
# meta:ta.id="sync_no_euid_gate_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-dispatch"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="120"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:inventory.files="cli/lib/nftban/core/nftban_sync.sh"
# meta:inventory.binaries="bash,runuser,setpriv"
# meta:inventory.env_vars="NFTBAN_CORE_BIN,NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (drops to nobody when started as root)"
# =============================================================================

set -Eeuo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_ROOT="$(cd "$TEST_DIR/.." && pwd)"
SYNC_LIB="$LIB_ROOT/core/nftban_sync.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  [PASS] $1"; }
bad() { FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }

echo "=== nftban sync: no CLI EUID gate (v1.241 row 1006 d) ==="
[[ -r "$SYNC_LIB" ]] || { echo "::error::SUBJECT_NOT_FOUND: $SYNC_LIB"; exit 1; }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
chmod 0755 "$W"
cat > "$W/nftban-core" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" > "${STUB_OUT:?}"
exit "${STUB_RC:-0}"
STUB
chmod 0755 "$W/nftban-core"
touch "$W/argv"; chmod 0666 "$W/argv"

# run_as_nonroot <cmd...>: the current user when non-root; nobody when root.
run_as_nonroot() {
    if (( EUID != 0 )); then "$@"; return; fi
    if command -v runuser >/dev/null 2>&1; then runuser -u nobody -- "$@"; return; fi
    if command -v setpriv >/dev/null 2>&1; then setpriv --reuid=65534 --regid=65534 --clear-groups -- "$@"; return; fi
    echo "::error::NOT_EXECUTED: started as root without runuser/setpriv to drop to a non-root identity (precondition, not a verdict)"
    exit 2
}

run_sync() {   # run_sync <stub rc> <args...>
    local rc_stub="$1"; shift
    : > "$W/argv"
    run_as_nonroot env STUB_OUT="$W/argv" STUB_RC="$rc_stub" NFTBAN_CORE_BIN="$W/nftban-core" \
        NFTBAN_LIB_DIR="$LIB_ROOT" bash -c 'source "$1" >/dev/null 2>&1 || exit 90; shift; nftban_sync_full "$@"' _ "$SYNC_LIB" "$@"
}

uid_seen="$(run_as_nonroot id -u)"
[[ "$uid_seen" != "0" ]] && ok "arms run as non-root uid $uid_seen" || { bad "arms would run as root"; exit 1; }

out=""; rc=0; out="$(run_sync 0 --quick 2>&1)" || rc=$?
argv="$(cat "$W/argv")"
if [[ "$argv" == "sync --quick" && "$rc" == "0" ]]; then ok "non-root sync --quick reaches nftban-core (argv '$argv', rc 0)"
else bad "non-root sync --quick: rc=$rc argv='$argv' out=$(tail -2 <<<"$out")"; fi
[[ "$out" != *"insufficient privileges"* ]] && ok "no privilege refusal printed" || bad "privilege refusal still printed"

out=""; rc=0; out="$(run_sync 3 2>&1)" || rc=$?
argv="$(cat "$W/argv")"
if [[ "$argv" == "sync" && "$rc" == "3" ]]; then ok "non-root full sync reaches nftban-core and returns its exit 3 as is"
else bad "non-root full sync: rc=$rc argv='$argv'"; fi

out=""; rc=0; out="$(run_sync 0 --dry-run 2>&1)" || rc=$?
[[ "$rc" == "1" && -z "$(cat "$W/argv")" ]] && ok "--dry-run still refused before nftban-core" || bad "--dry-run reached nftban-core (rc=$rc)"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" -eq 0 ]]
