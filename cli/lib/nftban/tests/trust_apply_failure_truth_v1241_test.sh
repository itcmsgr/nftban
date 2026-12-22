#!/usr/bin/env bash
# =============================================================================
# NFTBan - trust enable/update report a firewall-apply failure truthfully (v1.241 row 514)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="trust_apply_failure_truth_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-21"
# meta:description="Row 514 (BUG-TRUST-ENABLE-REPORTS-OK-WHEN-APPLY-FAILS): when _trust_apply_to_nft failed, `nftban trust enable` printed '[!] IPC unavailable' whatever the cause, then the '[OK] <name> ENABLED' box, and returned 0; `trust update` did the same without the box. Runs the REAL nftban_trust.sh (real _trust_apply_to_nft, real admission filter, real validation.sh) under set -Eeuo pipefail with the CLI IFS; only download/write and the IPC transport are stubbed. Pins, for enable and update: an apply failure returns non-zero, prints no '[OK] ... ENABLED' box and no 'IPC unavailable' unless the IPC library really is missing, names the real reason (the IPC helper's own stderr is no longer discarded), says the configuration is saved but NOT applied and gives `nftban sync`; the TRUST_<P>_ENABLED=true write is KEPT (same model as geoban: durable source kept, failure returned). The IPC-library-missing case names IPC once. Success still returns 0 with the box. Documentation addresses only; in-memory sandbox, no network, no nft, no daemon."
# meta:input="cli/lib/nftban/core/nftban_trust.sh, cli/lib/nftban/lib/validation.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,cp,mkdir,grep,rm"
# meta:inventory.files="cli/lib/nftban/core/nftban_trust.sh,cli/lib/nftban/lib/validation.sh"
# meta:inventory.binaries="bash,mktemp,cp,mkdir,grep,rm"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_RUN_DIR,NFTBAN_WRITERS_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="trust_apply_failure_truth_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="trust"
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
LIB="$(cd "$HERE/.." && pwd)"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/tree/core" "$SB/noipc/core"
cp -r "$LIB/lib" "$SB/tree/lib"; cp "$LIB/core/nftban_trust.sh" "$SB/tree/core/"
cp -r "$LIB/lib" "$SB/noipc/lib"; cp "$LIB/core/nftban_trust.sh" "$SB/noipc/core/"
rm -f "$SB/noipc/lib/nft_ipc.sh"

# Stubs shared by every case: the download writes documentation ranges into the cache,
# the whitelist write succeeds. _trust_apply_to_nft itself is NOT stubbed.
STUBS='
    _trust_download_provider() {
        mkdir -p "$TRUST_CACHE_DIR"
        printf "192.0.2.0/24\n198.51.100.0/24\n" > "$TRUST_CACHE_DIR/${1,,}-ipv4.txt"
        printf "2001:db8::/32\n" > "$TRUST_CACHE_DIR/${1,,}-ipv6.txt"
    }
    _trust_write_whitelist() { return 0; }
'
IPC_FAIL='
    nft_ipc_apply_ruleset() { return 1; }
    nft_ipc_sync_or_apply() {
        echo "[ERROR] $1: NOT applied now (stub: sync failed, legacy apply failed rc=1)" >&2
        return 1
    }
'
IPC_OK='
    nft_ipc_apply_ruleset() { return 0; }
    nft_ipc_sync_or_apply() { return 0; }
'

run() { # run <tree> <bash snippet> ; module sourced first; fresh config per call
    local tree="$1" snip="$2"
    rm -rf "${SB:?}/etc" "${SB:?}/cache" "${SB:?}/data" "${SB:?}/run"; mkdir -p "$SB/etc" "$SB/run"
    NFTBAN_LIB_DIR="$SB/$tree" TRUST_CACHE_DIR="$SB/cache" TRUST_DATA_DIR="$SB/data" TRUST_LOG_FILE="$SB/trust.log" \
    NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LOG_DIR="$SB/log" NFTBAN_RUN_DIR="$SB/run" NFTBAN_WRITERS_DIR="$SB/run" SNIP="$STUBS$snip" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/core/nftban_trust.sh"
        eval "$SNIP"
    ' 2>&1
}
cfg() { grep -h '^TRUST_CLOUDFLARE_ENABLED=' "$SB/etc/nftban.conf.local" 2>/dev/null || echo "(none)"; }

echo "=== trust_apply_failure_truth_v1241 ==="

# E1: enable, IPC transport fails (daemon sync + legacy apply both fail)
out="$(run tree "$IPC_FAIL"'
    rc=0; nftban_trust_enable cloudflare || rc=$?; echo "rc=$rc"')"
c="$(cfg)"
grep -qx "rc=0" <<<"$out" && no "E1 enable apply failure returned 0" || ok "E1 enable apply failure returns non-zero"
grep -q "\[OK\] Cloudflare ENABLED" <<<"$out" && no "E1 prints the [OK] ENABLED box after the failure" || ok "E1 no [OK] ENABLED box"
grep -q "IPC unavailable" <<<"$out" && no "E1 says 'IPC unavailable' although the IPC library is loaded" || ok "E1 does not blame a missing IPC library"
grep -q "stub: sync failed" <<<"$out" && ok "E1 shows the IPC helper's own failure reason" || no "E1 helper reason hidden: ${out//$'\n'/|}"
grep -q "NOT applied to the firewall" <<<"$out" && grep -q "nftban sync" <<<"$out" \
    && ok "E1 says configured-not-applied and gives nftban sync" || no "E1 no not-applied line: ${out//$'\n'/|}"
[[ "$c" == 'TRUST_CLOUDFLARE_ENABLED="true"' ]] && ok "E1 configuration write kept (configured, not applied)" || no "E1 config: $c"

# E2: enable, IPC library missing -> the reason is the IPC library, stated once
out="$(run noipc '
    rc=0; nftban_trust_enable cloudflare || rc=$?; echo "rc=$rc"')"
grep -qx "rc=0" <<<"$out" && no "E2 enable without IPC library returned 0" || ok "E2 enable without IPC library returns non-zero"
grep -q "\[OK\] Cloudflare ENABLED" <<<"$out" && no "E2 prints the [OK] ENABLED box" || ok "E2 no [OK] ENABLED box"
n="$(grep -c "IPC" <<<"$out" || true)"
[[ "$n" == "1" ]] && ok "E2 names the IPC library once" || no "E2 IPC lines=$n: ${out//$'\n'/|}"

# E3: enable succeeds -> rc 0 and the box
out="$(run tree "$IPC_OK"'
    rc=0; nftban_trust_enable cloudflare || rc=$?; echo "rc=$rc"')"
grep -qx "rc=0" <<<"$out" && grep -q "\[OK\] Cloudflare ENABLED" <<<"$out" \
    && ok "E3 enable success returns 0 with the [OK] box" || no "E3 success: ${out//$'\n'/|}"

# U1: update, IPC transport fails
out="$(run tree "$IPC_FAIL"'
    TRUST_CLOUDFLARE_ENABLED=true
    rc=0; nftban_trust_update cloudflare || rc=$?; echo "rc=$rc"')"
grep -qx "rc=0" <<<"$out" && no "U1 update apply failure returned 0" || ok "U1 update apply failure returns non-zero"
grep -q "IPC unavailable" <<<"$out" && no "U1 says 'IPC unavailable' although the IPC library is loaded" || ok "U1 does not blame a missing IPC library"
grep -q "NOT applied to the firewall" <<<"$out" && grep -q "nftban sync" <<<"$out" \
    && ok "U1 says not applied and gives nftban sync" || no "U1 no not-applied line: ${out//$'\n'/|}"

# U2: update succeeds -> rc 0
out="$(run tree "$IPC_OK"'
    TRUST_CLOUDFLARE_ENABLED=true
    rc=0; nftban_trust_update cloudflare || rc=$?; echo "rc=$rc"')"
grep -qx "rc=0" <<<"$out" && grep -q "\[OK\] Firewall updated" <<<"$out" \
    && ok "U2 update success returns 0" || no "U2 success: ${out//$'\n'/|}"

# U3: update of all providers, downloads succeed, apply fails -> non-zero with the reason
out="$(run tree "$IPC_FAIL"'
    TRUST_CLOUDFLARE_ENABLED=true
    rc=0; nftban_trust_update_all || rc=$?; echo "rc=$rc"')"
grep -qx "rc=0" <<<"$out" && no "U3 update-all apply failure returned 0" || ok "U3 update-all apply failure returns non-zero"
grep -q "CLOUDFLARE not applied: the daemon sync" <<<"$out" && ok "U3 names the provider and the reason" || no "U3: ${out//$'\n'/|}"

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
