#!/usr/bin/env bash
# =============================================================================
# NFTBan - no whitelist add command accepts the whole internet (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="whitelist_whole_internet_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="'whitelist add --static ::/0' and 'whitelist add --ttl' with a /0 were accepted (measured on a VM). The REAL add functions (runtime, static, management, session) are cut from cmd_whitelist.sh and cmd_firewall.sh and called with 0.0.0.0/0, ::/0 and the zero-padded forms: each returns 1, names the reason and writes nothing. Control: a normal network passes the same check. Reserved documentation addresses; no traffic, no firewall change."
# meta:ta.id="whitelist_whole_internet_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-dispatch"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="policy-gates"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:inventory.files="cli/lib/nftban/cli/cmd_whitelist.sh,cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/lib/validation.sh"
# meta:inventory.binaries="bash,awk,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
set -Eeuo pipefail
SUBJ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }
cut_fn() { awk -v n="$1" '$0 ~ "^"n"\\(\\) \\{" {f=1} f{print} f&&/^\}/{exit}' "$2"; }

{ for f in _nftban_wl_reject_overbroad nftban_whitelist_add_ip nftban_whitelist_add_static_ip nftban_whitelist_mgmt_add_ip; do cut_fn "$f" "$SUBJ/cli/cmd_whitelist.sh"; done
  for f in _whitelist_session_add _whitelist_session_validate_ip _whitelist_session_ttl_seconds; do cut_fn "$f" "$SUBJ/cli/cmd_firewall.sh"; done
} > "$T/fns.sh"

# Every step after the checks leaves a mark: reaching one means the entry was accepted.
run() { # function args...
    : > "$T/reached"
    REACHED="$T/reached" bash -c '
        source "$1"; source "$2"; shift 2
        reached() { echo x >> "$REACHED"; exit 0; }
        nftban_ipc_check_or_emergency() { reached; }
        _nftban_whitelist_manual_ensure_header() { reached; }
        _nftban_whitelist_mgmt_ensure_header() { reached; }
        _whitelist_session_ensure_lock() { reached; }
        "$@"' _ "$SUBJ/lib/validation.sh" "$T/fns.sh" "$@" 2>&1
}

for e in 0.0.0.0/0 ::/0 0.0.0.0/00 ::/00; do
    for c in "nftban_whitelist_add_ip" "nftban_whitelist_add_static_ip" "nftban_whitelist_mgmt_add_ip" "_whitelist_session_add"; do
        args=("$c" "$e"); [[ "$c" != _whitelist_session_add ]] || args+=(--ttl 2m)
        rc=0; o=$(run "${args[@]}") || rc=$?
        if [[ $rc -eq 1 && ! -s "$T/reached" && "$o" == *"over-broad"*"Nothing was changed"* ]]; then ok "$c $e refused, nothing written"
        else no "$c $e rc=$rc reached=$(wc -l < "$T/reached") $o"; fi
    done
done

# Control: a normal network passes the check (static and session stop later for a non-root user).
for e in 198.51.100.0/24 2001:db8::/32 192.0.2.0/30; do
    rc=0; o=$(run nftban_whitelist_add_ip "$e") || rc=$?
    if [[ -s "$T/reached" && "$o" != *over-broad* ]]; then ok "control $e is accepted by the check"; else no "control $e rc=$rc $o"; fi
done

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
