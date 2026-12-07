#!/usr/bin/env bash
# =============================================================================
# NFTBan - shell `feeds update` (all feeds) exit status tells the truth (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="feeds_update_all_rc_truth_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="OPEN_FEEDS_UPDATE_RC0_FALSE_SUCCESS (shell half; the Go half is cmd_feeds.go updateOutcome). Runs the REAL nftban_feeds_update_all (extracted from core/nftban_feeds.sh) with the download, lock and enablement helpers stubbed and a stub nftban-core for 'feeds load'. All downloads OK + load OK -> rc 0; one failed download -> rc 1; load rc != 0 -> rc 1; load printed nothing -> rc 1; no loader binary -> rc 1 (downloaded, not loaded). FAILS before the fix (every case returned 0), PASSES after. No network, no nftables."
# meta:input="cli/lib/nftban/core/nftban_feeds.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,mktemp,grep,chmod"
# meta:inventory.files="cli/lib/nftban/core/nftban_feeds.sh"
# meta:inventory.binaries="bash,awk,mktemp,grep,chmod"
# meta:inventory.env_vars="NFTBAN_FEEDS_BINARY"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="feeds_update_all_rc_truth_v1240_test"
# meta:ta.owner="feeds"
# meta:ta.module="feeds"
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

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$SCRIPT_DIR/../../../.." && pwd)
SRC="$REPO/cli/lib/nftban/core/nftban_feeds.sh"
[[ -f "$SRC" ]] || { echo "NOT_EXECUTED: missing $SRC" >&2; exit 1; }

PASS=0; FAIL=0; FAILED=()
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s (%s)\n' "$1" "$2"; FAIL=$((FAIL+1)); FAILED+=("$1"); }

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
FN=$(awk '/^nftban_feeds_update_all\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$SRC")
[[ -n "$FN" ]] || { echo "NOT_EXECUTED: nftban_feeds_update_all not found" >&2; exit 1; }

# Stub loader: LOAD_RC / LOAD_OUT decide what `feeds load` does.
cat > "$W/nftban-core" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == "feeds load" ]] || exit 2
[[ -n "${LOAD_OUT:-}" ]] && printf '%s\n' "$LOAD_OUT"
exit "${LOAD_RC:-0}"
EOF
chmod 755 "$W/nftban-core"

# run <failing feed or ''> <binary path> ; LOAD_RC / LOAD_OUT from the environment
run(){
    BADFEED="$1" BIN="$2" bash -c '
        set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
        NFTBAN_FEEDS_BINARY="$BIN"
        nftban_feeds_log(){ :; }
        nftban_module_effective_enabled(){ return 0; }
        _feeds_is_locked(){ return 1; }
        _feeds_lock(){ return 0; }
        _feeds_unlock(){ :; }
        nftban_feeds_discover_all(){ printf "SPAMHAUS_DROP\nDSHIELD\n"; }
        nftban_feeds_get_property(){ echo true; }
        nftban_feeds_update_single(){ [[ "$1" != "$BADFEED" ]]; }
        eval "$1"
        nftban_feeds_update_all' _ "$FN" 2>&1
}

echo "=== all downloads OK, load OK -> rc 0 ==="
rc=0; out=$(LOAD_RC=0 LOAD_OUT="✅ Feeds loaded" run "" "$W/nftban-core") || rc=$?
[[ $rc -eq 0 ]] && ok "clean run rc 0" || no "clean run rc" "rc=$rc $out"

echo "=== one download failed -> rc 1 ==="
rc=0; out=$(LOAD_RC=0 LOAD_OUT="✅ Feeds loaded" run DSHIELD "$W/nftban-core") || rc=$?
[[ $rc -ne 0 ]] && ok "failed download is non-zero (rc $rc)" || no "failed download reported success" "$out"
[[ "$out" == *"Downloaded 1 feed(s), 1 failed"* ]] && ok "count line still printed" || no "count line" "$out"

echo "=== load returned non-zero -> rc 1 ==="
rc=0; out=$(LOAD_RC=1 LOAD_OUT="⚠️ load error" run "" "$W/nftban-core") || rc=$?
[[ $rc -ne 0 ]] && ok "load rc 1 is non-zero (rc $rc)" || no "failed load reported success" "$out"

echo "=== load printed nothing -> rc 1 ==="
rc=0; out=$(LOAD_RC=0 LOAD_OUT="" run "" "$W/nftban-core") || rc=$?
[[ $rc -ne 0 && "$out" == *"Failed to load feeds"* ]] && ok "empty load output is non-zero" || no "empty load" "rc=$rc $out"

echo "=== loader binary absent -> rc 1 (downloaded, not loaded) ==="
rc=0; out=$(run "" "$W/absent-core") || rc=$?
[[ $rc -ne 0 && "$out" == *"downloaded but Go binary not found"* ]] && ok "no loader: non-zero" || no "no loader" "rc=$rc $out"

echo
echo "Results: PASS=$PASS  FAIL=$FAIL"
if [[ $FAIL -gt 0 ]]; then printf '  - %s\n' "${FAILED[@]}"; exit 1; fi
echo "All tests passed."
exit 0
