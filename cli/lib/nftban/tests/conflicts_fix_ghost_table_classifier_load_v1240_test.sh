#!/usr/bin/env bash
# =============================================================================
# NFTBan - conflicts --fix: ghost-table cleanup has its classifier (v1.240 RC C4)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="conflicts_fix_ghost_table_classifier_load_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-08"
# meta:description="v1.240 RC arm C row C4: `nftban health conflicts --fix` aborted with 'nftban_table_content_class: command not found' and 'TC_CONTENT_EMPTY: unbound variable' in nftban_delete_ghost_table_if_empty, because core/nftban_firewall_conflicts.sh never loaded core/nftban_table_classify.sh (only the firewall rebuild and autoheal did). The sibling test conflicts_fix_iptables_backup_v1240 replaced nftban_delete_ghost_table_if_empty and nftban_cleanup_ghost_tables with empty stubs, so the real step was never run. This test sources the REAL conflicts script in a child bash under set -Eeuo pipefail (as `health conflicts` does: the classifier NOT preloaded) and calls the REAL nftban_delete_ghost_table_if_empty with only `nft` and `nftban_nft_write` stubbed (recording). Pins: an empty ip filter skeleton is deleted (one recorded delete, rc 0); a populated table is preserved with a warning; an absent table is a no-op; with the classifier file absent the table is preserved as UNREADABLE and the call still returns 0. With CONFLICTS_REF_SRC=<previous nftban_firewall_conflicts.sh> the empty-table case must FAIL on that file (negative control). In-memory stubs only: no nft, no firewall change."
# meta:input="cli/lib/nftban/core/nftban_firewall_conflicts.sh, cli/lib/nftban/core/nftban_table_classify.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,cp,mkdir"
# meta:inventory.files="cli/lib/nftban/core/nftban_firewall_conflicts.sh,cli/lib/nftban/core/nftban_table_classify.sh"
# meta:inventory.binaries="bash,mktemp,cp,mkdir"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,CONFLICTS_REF_SRC"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="conflicts_fix_ghost_table_classifier_load_v1240_test"
# meta:ta.owner="firewall"
# meta:ta.module="firewall-conflicts"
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

# Two library trees: full (conflicts + classifier) and one without the classifier file.
mk_tree() { # mk_tree <dir> <conflicts src> <with_classifier yes|no>
    mkdir -p "$1/core"
    cp -r "$LIB/lib" "$1/lib"
    cp "$2" "$1/core/nftban_firewall_conflicts.sh"
    [[ "$3" == yes ]] && cp "$LIB/core/nftban_table_classify.sh" "$1/core/"
    return 0
}

# run_case <lib dir> <table body: empty|populated|absent> -> prints "rc=<n>" and the recorded writes / stderr
run_case() {
    local dir="$1" body="$2"
    NFTBAN_LIB_DIR="$dir" BODY="$body" REC="$SB/rec.$$.$RANDOM" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/core/nftban_firewall_conflicts.sh"
        nft() {
            local IFS=" "   # the CLI IFS is \n\t; join the argv with spaces for matching
            case "$*" in
                "list table ip filter")
                    case "$BODY" in
                        empty)     printf "table ip filter {\n\tchain INPUT {\n\t\ttype filter hook input priority filter; policy accept;\n\t}\n}\n" ;;
                        populated) printf "table ip filter {\n\tchain INPUT {\n\t\ttype filter hook input priority filter; policy accept;\n\t\ttcp dport 22 accept\n\t}\n}\n" ;;
                        absent)    return 1 ;;
                    esac ;;
                "list tables") [[ "$BODY" == absent ]] || echo "table ip filter" ;;
                *) return 1 ;;
            esac
        }
        nftban_nft_write() { local IFS=" "; echo "WRITE $*" >> "$REC"; }
        rc=0
        nftban_delete_ghost_table_if_empty ip filter || rc=$?
        echo "rc=$rc"
        [[ -f "$REC" ]] && cat "$REC"
        exit 0
    ' 2>&1
}

echo "=== conflicts_fix_ghost_table_classifier_load_v1240 ==="
SRC="$LIB/core/nftban_firewall_conflicts.sh"
mk_tree "$SB/full" "$SRC" yes
mk_tree "$SB/nocls" "$SRC" no

out="$(run_case "$SB/full" empty)"
if grep -qx "rc=0" <<<"$out" && grep -qx "WRITE delete table ip filter" <<<"$out" \
   && ! grep -qE "command not found|unbound variable" <<<"$out"; then
    ok "empty ip filter skeleton deleted through the real classifier (rc 0, one delete)"
else no "empty skeleton case: $(tr '\n' '|' <<<"$out")"; fi

out="$(run_case "$SB/full" populated)"
if grep -qx "rc=0" <<<"$out" && ! grep -q "^WRITE" <<<"$out" && grep -q "NOT removed" <<<"$out"; then
    ok "populated table preserved with a warning (no delete, rc 0)"
else no "populated case: $(tr '\n' '|' <<<"$out")"; fi

out="$(run_case "$SB/full" absent)"
if grep -qx "rc=0" <<<"$out" && ! grep -q "^WRITE" <<<"$out"; then
    ok "absent table is a no-op (rc 0)"
else no "absent case: $(tr '\n' '|' <<<"$out")"; fi

out="$(run_case "$SB/nocls" empty)"
if grep -qx "rc=0" <<<"$out" && ! grep -q "^WRITE" <<<"$out" && grep -q "PRESERVED" <<<"$out" \
   && ! grep -qE "command not found|unbound variable" <<<"$out"; then
    ok "classifier file absent: table preserved as unreadable, call returns 0"
else no "no-classifier case: $(tr '\n' '|' <<<"$out")"; fi

if [[ -n "${CONFLICTS_REF_SRC:-}" ]]; then
    mk_tree "$SB/ref" "$CONFLICTS_REF_SRC" yes
    out="$(run_case "$SB/ref" empty)"
    if grep -qE "command not found|unbound variable" <<<"$out" || ! grep -qx "rc=0" <<<"$out"; then
        ok "negative control: the reference file fails the empty-skeleton case"
    else no "negative control did not fail on the reference file: $(tr '\n' '|' <<<"$out")"; fi
fi

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
