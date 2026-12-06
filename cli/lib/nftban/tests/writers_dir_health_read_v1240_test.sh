#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240: nftban-health.service (User=nftban) can read the plan records
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="writers_dir_health_read_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 (owner GO 2026-12-06, BUG-HEALTH-TIMER-DEGRADED-VAL-CONS-002-WHILE-CLI-PROTECTED). nftban-health.service runs as nftban; /run/nftban-writers was 0700 root:root, so it never saw the resolved plan for mode auto and reported VAL-CONS-002 while root saw PROTECTED. Static: the shipped tmpfiles rules make the directory 2710 root:nftban (setgid; d + z) and create the four root locks 0600 root:root (f); the four writers of the generation and the plan records (carry-forward, commit, DDoS and PortScan publishers) write 0640. As root with the real nftban account (lab): the REAL convergence transaction (nftban_plan_txn_begin carry-forward + nftban_plan_txn_commit) run WITHOUT CAP_CHOWN in its bounding set (as nftband, which publishes the plan records at start) in the sandbox the shipped lines create -> generation and carried record 0640 root:nftban, readable by nftban; nftban cannot list, create, unlink or rename there; the shipped f lines (systemd-tmpfiles, sandbox path) create the locks 0600 and re-mode a 0644 copy, so nftban cannot open (and so cannot flock) a lock; the REAL nftban_writers_acquire writes the intent 0600 with the caller's pid and release removes it. Sandbox only; no firewall change."
# meta:input="None (repo source read-only; temp dir)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,stat,runuser,systemd-tmpfiles,flock,setpriv"
# meta:inventory.files="install/systemd/tmpfiles.d/nftban.conf,cli/lib/nftban/lib/module_authority.sh,cli/lib/nftban/lib/nft_writers.sh,cli/lib/nftban/core/nftban_ddos.sh,cli/lib/nftban/core/nftban_portscan.sh"
# meta:inventory.binaries="bash,stat,runuser,systemd-tmpfiles,flock,setpriv"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_PLAN_RECORD_DIR,NFTBAN_PLAN_GENERATION_FILE,NFTBAN_WRITERS_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (static arm); root + nftban account for the role arm (else SKIP)"
# meta:ta.id="writers_dir_health_read_v1240_test"
# meta:ta.owner="firewall"
# meta:ta.module="mode-authority"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="90"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail

ROOT="${NFTBAN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
TMPF="$ROOT/install/systemd/tmpfiles.d/nftban.conf"
AUTH="$ROOT/cli/lib/nftban/lib/module_authority.sh"
NW="$ROOT/cli/lib/nftban/lib/nft_writers.sh"
DD="$ROOT/cli/lib/nftban/core/nftban_ddos.sh"
PS="$ROOT/cli/lib/nftban/core/nftban_portscan.sh"
FAILURES=0; SKIP=0
fail() { FAILURES=$((FAILURES + 1)); echo "  FAIL  $1"; }
ok()   { echo "  ok    $1"; }
eq()   { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1 (expected [$3], got [$2])"; fi; }
for f in "$TMPF" "$AUTH" "$NW" "$DD" "$PS"; do
    [[ -f "$f" ]] || { echo "::error::SUBJECT_NOT_FOUND: $f"; exit 1; }
done

echo "=== /run/nftban-writers: health service read access (v1.240) ==="
echo "--- static: shipped tmpfiles rules ---"
tmpf="$(cat "$TMPF")"
for want in "d /run/nftban-writers 2710 root nftban -" "z /run/nftban-writers 2710 root nftban -" \
            "f /run/nftban-writers/nft_operations.lock 0600 root root -" \
            "f /run/nftban-writers/nft_writers.lock 0600 root root -" \
            "f /run/nftban-writers/session_whitelist.lock 0600 root root -" \
            "f /run/nftban-writers/maintenance.lock 0600 root root -"; do
    if [[ $'\n'"$tmpf"$'\n' == *$'\n'"$want"$'\n'* ]]; then ok "tmpfiles: $want"; else fail "tmpfiles line missing: $want"; fi
done

echo "--- static: every generation / plan-record writer publishes 0640 (group read via setgid) ---"
# A writer = the `chmod <mode> "$tmp|$_tmp"` right before the `mv -f` that publishes a record or
# the generation (carry-forward, commit, DDoS publisher, PortScan publisher).
w640=0; wother=0
for f in "$AUTH" "$DD" "$PS"; do
    prev=""
    while IFS= read -r line; do
        if [[ "$line" =~ ^[[:space:]]*if\ !\ mv\ -f\ \"\$_?tmp\" && "$prev" =~ ^[[:space:]]*chmod\ (0[0-7]+)\  ]]; then
            if [[ "${BASH_REMATCH[1]}" == 0640 ]]; then w640=$((w640 + 1)); else wother=$((wother + 1)); fi
        fi
        prev="$line"
    done < "$f"
done
eq "writers publishing 0640 (carry-forward, commit, ddos, portscan)" "$w640" "4"
eq "writers publishing another mode" "$wother" "0"

echo "--- role split (root + real nftban account) ---"
if [[ "$(id -u)" != 0 ]] || ! id nftban >/dev/null 2>&1 || ! command -v systemd-tmpfiles >/dev/null 2>&1 \
   || ! command -v setpriv >/dev/null 2>&1; then
    echo "  - SKIP: needs root, the nftban account, systemd-tmpfiles and setpriv (run on a lab host as root)"; SKIP=1
else
    TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
    chmod 0755 "$TMP"
    W="$TMP/writers"
    mkdir -p "$TMP/conf.d/ddos" "$TMP/conf.d/portscan"
    printf 'DDOS_ENABLED="true"\nDDOS_MODE="auto"\n' > "$TMP/conf.d/ddos/main.conf"
    printf 'PORTSCAN_ENABLED="true"\nPORTSCAN_MODE="auto"\n' > "$TMP/conf.d/portscan/main.conf"
    as_nftban() { runuser -u nftban -- "$@" 2>/dev/null; }

    # The shipped directory + lock lines, pointed at the sandbox. A 0644 lock left by an older
    # creator (flock(1) / exec {fd}>> with umask 022) must be re-moded.
    mkdir -m 0700 "$W"; : > "$W/nft_writers.lock"; chmod 0644 "$W/nft_writers.lock"
    sed -n 's#^\([dzf]\) /run/nftban-writers#\1 '"$W"'#p' "$TMPF" > "$TMP/t.conf"
    systemd-tmpfiles --create "$TMP/t.conf" >/dev/null 2>&1 || true
    eq "sandbox directory as tmpfiles leaves it" "$(stat -c '%U:%G:%a' "$W")" "root:nftban:2710"
    for l in nft_operations.lock nft_writers.lock session_whitelist.lock maintenance.lock; do
        eq "lock $l" "$(stat -c '%U:%G:%a' "$W/$l" 2>/dev/null || echo absent)" "root:root:600"
        if as_nftban flock -n "$W/$l" true; then fail "nftban opened and locked $l"; else ok "nftban cannot open/lock $l"; fi
    done

    # REAL convergence transaction as root WITHOUT CAP_CHOWN (nftband's bounding set has none, and
    # nftband publishes the plan records at start): rebuild-shaped, then DDoS-enable-shaped
    # (carry-forward), and with no supplementary groups (root may be in group nftban on a lab host,
    # where chgrp would then work without CAP_CHOWN). A chgrp in the writer fails here; setgid does not.
    out="$(NFTBAN_CONFIG_DIR="$TMP" NFTBAN_WRITERS_DIR="$W" NFTBAN_PLAN_RECORD_DIR="$W" \
        NFTBAN_PLAN_GENERATION_FILE="$W/convergence-generation" \
        setpriv --bounding-set=-chown --inh-caps=-chown --clear-groups bash -c '
        source "$1" >/dev/null 2>&1 || exit 9
        stage() { printf "NFTBAN_PLAN_MODULE=%s\nNFTBAN_PLAN_CONFIGURED_MODE=auto\nNFTBAN_PLAN_EFFECTIVE_MODE=classic\nNFTBAN_PLAN_BOUND_GENERATION=%s\n" \
            "$1" "$2" > "$(nftban_plan_record_path "$1" "$2")"; }
        nftban_plan_txn_begin ddos portscan || exit 1
        stage ddos 1; stage portscan 1
        nftban_plan_txn_commit || exit 2
        nftban_plan_txn_begin ddos || exit 3
        stage ddos 2
        nftban_plan_txn_commit || exit 4
        echo "gen=$(nftban_plan_generation_current)"' _ "$AUTH" 2>&1)" || out="rc=$? $out"
    eq "real transaction (begin/commit x2) committed generation 2" "$out" "gen=2"
    eq "convergence-generation owner/mode" "$(stat -c '%U:%G:%a' "$W/convergence-generation" 2>/dev/null)" "root:nftban:640"
    eq "carried-forward module-plan-portscan.env.2 owner/mode" "$(stat -c '%U:%G:%a' "$W/module-plan-portscan.env.2" 2>/dev/null)" "root:nftban:640"
    eq "nftban reads the generation" "$(as_nftban cat "$W/convergence-generation" || echo DENIED)" "2"
    r="$(as_nftban cat "$W/module-plan-portscan.env.2" || echo DENIED)"
    [[ "$r" == *"NFTBAN_PLAN_BOUND_GENERATION=2"* ]] && ok "nftban reads the carried-forward plan record" || fail "nftban cannot read the plan record ($r)"
    if as_nftban ls "$W" >/dev/null; then fail "nftban can list the directory"; else ok "nftban cannot list the directory"; fi
    if as_nftban touch "$W/planted"; then fail "nftban created a file"; else ok "nftban cannot create a file"; fi
    if as_nftban rm -f "$W/convergence-generation" && [[ ! -e "$W/convergence-generation" ]]; then
        fail "nftban unlinked the generation"; else ok "nftban cannot unlink the generation"; fi
    as_nftban mv -f "$W/module-plan-portscan.env.2" "$W/module-plan-portscan.env.9" || true
    [[ -e "$W/module-plan-portscan.env.2" ]] && ok "nftban cannot rename a record" || fail "nftban renamed a record"
    if as_nftban sh -c "echo 9 > '$W/convergence-generation'"; then fail "nftban wrote the generation"; else ok "nftban cannot write the generation"; fi

    # REAL write boundary: the intent is 0600 and still names the CALLER (release removes it).
    out="$(NFTBAN_WRITERS_DIR="$W" bash -c '
        source "$1" >/dev/null 2>&1 || exit 9
        nftban_writers_acquire || exit 1
        printf "%s|%s|%s\n" "$(stat -c "%U:%a" "$2/nft_writers.intent")" "$(cat "$2/nft_writers.intent")" "pid=$BASHPID"
        nftban_writers_release
        [[ -e "$2/nft_writers.intent" ]] && echo LEFT || echo GONE' _ "$NW" "$W" 2>&1)" || out="rc=$? $out"
    IFS='|' read -r i_st i_body i_pid <<<"${out%%$'\n'*}" || true
    eq "intent written root-owned 0600 (group from setgid, no group access)" "$i_st" "root:600"
    [[ "$i_body" == "$i_pid boot="* ]] && ok "intent names the caller's pid" || fail "intent pid ($i_body vs $i_pid)"
    eq "release removes the caller's intent" "${out##*$'\n'}" "GONE"
fi

echo ""
echo "RESULTS: FAILURES=$FAILURES SKIP=$SKIP"
[[ $FAILURES -eq 0 ]]
