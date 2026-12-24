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
# meta:description="'whitelist add --static ::/0' and 'whitelist add --ttl' with a /0 were accepted (measured on a VM). The REAL add functions (runtime, static, management, session) are cut from cmd_whitelist.sh and cmd_firewall.sh and called with 0.0.0.0/0, ::/0 and the zero-padded forms: each returns 1, names the reason and writes nothing. Control: a normal network passes the same check. A /0 line that is already in a file is not expected in the kernel by the rebuild check and by 'whitelist verify', which names the line and its file; a really missing entry is still reported. Reserved documentation addresses; no traffic, no firewall change."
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
# meta:inventory.files="cli/lib/nftban/cli/cmd_whitelist.sh,cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/lib/validation.sh,cli/lib/nftban/lib/whitelist_members.sh"
# meta:inventory.binaries="bash,awk,mktemp,jq"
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

# A /0 line that is already in a file: not expected in the kernel, the other entries still are.
mkdir -p "$T/whitelist.d" "$T/bin" "$T/lib/bin"
printf '0.0.0.0/0 # old\n203.0.113.9 # x\n0.0.0.0/00\n::/0\n2001:db8::/32\n' > "$T/whitelist.d/99-manual.conf"
printf '0.0.0.0/0  # EXPIRES_AT=2999-01-01T00:00:00Z\n::/0  # EXPIRES_AT=2999-01-01T00:00:00Z\n192.0.2.7  # EXPIRES_AT=2999-01-01T00:00:00Z\n' > "$T/whitelist.d/00-session.conf"
# nft shows the entries in $V4 and $V6. The core stand-in: sync succeeds, coverage = expected minus kernel.
cat > "$T/bin/nft" <<'EOF'
#!/bin/bash
case "$*" in *whitelist_ipv4*) e="$V4" ;; *) e="$V6" ;; esac
echo "table x { set y { elements = { $e } } }"
EOF
cat > "$T/lib/bin/nftban-core" <<'EOF'
#!/bin/bash
[[ "$1" == whitelist-coverage ]] || exit 0
jq -c '{missing_from_kernel: ((.baseline + .sessions) - .kernel), extra_in_kernel: (.kernel - .baseline - .sessions)}'
EOF
chmod 755 "$T/bin/nft" "$T/lib/bin/nftban-core"
{ cut_fn _nftban_whitelist_reconcile_and_verify "$SUBJ/cli/cmd_firewall.sh"
  for f in _nftban_wl_verify_family nftban_whitelist_verify; do cut_fn "$f" "$SUBJ/cli/cmd_whitelist.sh"; done; } > "$T/check.sh"
check() { # V4 V6 function args...
    V4="$1" V6="$2" PATH="$T/bin:$PATH" NFTBAN_CORE_BIN="$T/lib/bin/nftban-core" bash -c '
        lib="$1"; source "$2/lib/nft_ipc.sh" >/dev/null 2>&1 || true
        source "$2/lib/whitelist_members.sh"; source "$lib/check.sh"; shift 2
        _NFTBAN_WHITELIST_CONF_DIR="$lib/whitelist.d"; NFTBAN_LIB_DIR="$lib/lib"
        "$@"' _ "$T" "$SUBJ" "${@:3}" 2>&1
}
all4="203.0.113.9, 192.0.2.7"
rc=0; o=$(check "$all4" 2001:db8::/32 _nftban_whitelist_reconcile_and_verify runtime-required 0 false) || rc=$?
if [[ $rc -eq 0 && "$o" == *"configured members present"* ]]; then ok "rebuild check: an old /0 line does not count as missing"; else no "rebuild check rc=$rc $o"; fi
rc=0; o=$(check 192.0.2.7 2001:db8::/32 _nftban_whitelist_reconcile_and_verify runtime-required 0 false) || rc=$?
if [[ $rc -eq 1 && "$o" == *"whitelist_ipv4: 203.0.113.9"* && "$o" != */0* ]]; then ok "rebuild check: a missing entry is still reported, the /0 line is not"; else no "rebuild check missing rc=$rc $o"; fi

rc=0; o=$(check "$all4" 2001:db8::/32 nftban_whitelist_verify) || rc=$?
if [[ $rc -eq 0 && "$o" != *ANOMALY* ]]; then ok "verify: no anomaly for a /0 line"; else no "verify rc=$rc $o"; fi
for e in "0.0.0.0/0 in $T/whitelist.d/99-manual.conf" "0.0.0.0/00 in $T/whitelist.d/99-manual.conf" "::/0 in $T/whitelist.d/99-manual.conf" \
         "0.0.0.0/0 in $T/whitelist.d/00-session.conf" "::/0 in $T/whitelist.d/00-session.conf"; do
    if [[ "$o" == *"[WARN] $e is ignored"* ]]; then ok "verify names $e"; else no "verify does not name $e: $o"; fi
done
if [[ "$o" == *"remove this line from the file"* ]]; then ok "verify names the fix"; else no "verify fix text: $o"; fi
rc=0; o=$(check "$all4" "" nftban_whitelist_verify) || rc=$?
if [[ $rc -eq 1 && "$o" == *"[ANOMALY] 2001:db8::/32"*"IN-BASELINE-NOT-IN-KERNEL"* ]]; then ok "verify: a missing entry is still an anomaly"; else no "verify missing rc=$rc $o"; fi
printf '203.0.113.9\n10.0.0.0/8 # 198.51.100.0/0 is only a comment\n' > "$T/whitelist.d/99-manual.conf"; rm "$T/whitelist.d/00-session.conf"
rc=0; o=$(check "203.0.113.9, 10.0.0.0/8" "" nftban_whitelist_verify) || rc=$?
if [[ $rc -eq 0 && "$o" != *WARN* ]]; then ok "control: files without a /0 line give no warning"; else no "control rc=$rc $o"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
