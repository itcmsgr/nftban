#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.145 - PR-C2 apply-path hardening tests
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="v145_pr_c2_apply_hardening_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="Tests for v1.145 PR-C2 apply-path hardening: the live (never-cached) readiness helper nftban_ssh_apply_state (ready/no-table/no-sets) and the post-apply verifier nftban_ssh_port_in_both_sets, plus static assertions that maintenance/health advance state/config only on verified kernel success and no longer gate SSH-port apply on the once-cached _nft_table_available."
# meta:input="None (mocks nft)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,grep"
# meta:inventory.files=""
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="v145_pr_c2_apply_hardening_test"
# meta:ta.owner="firewall"
# meta:ta.module="ssh-port-apply"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="policy-gates"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
# The SUBJECT's libraries, never /usr/lib/nftban (audit I24, 2026-10-08: same class as I23).
export NFTBAN_LIB_DIR="$REPO_ROOT/cli/lib/nftban"
# shellcheck source=/dev/null
source "$REPO_ROOT/cli/lib/nftban/lib/ssh_port_detect.sh"

pass=0; fail=0
ok()  { echo "  PASS  $1"; pass=$((pass+1)); }
bad() { echo "  FAIL  $1"; fail=$((fail+1)); }

# Mock nft. MODE controls table/set presence; TCP_ELEMS/SSH_ELEMS the contents.
MODE="ready"; TCP_ELEMS="22, 80, 443"; SSH_ELEMS="22"
nft() {
    local a="$*"
    case "$a" in
        # v1.228.4 PR-3: the typed probe establishes readability POSITIVELY via
        # `nft list tables` / `nft list sets <family>` rather than probing a single
        # object and reading its failure as absence. The mock must answer those.
        # For the absent cases it returns a READABLE listing that simply does not
        # contain nftban — returning empty would be CANNOT_READ by design, since
        # rc=0 with no output is not proof that anything is absent.
        "list tables")
            [[ "$MODE" == "cannot-read" ]] && {
                echo "mnl.c:61: Unable to initialize Netlink socket: Address family not supported by protocol" >&2
                return 1; }
            [[ "$MODE" == "no-table" ]] && { printf 'table ip filter\n'; return 0; }
            printf 'table ip filter\ntable ip nftban\n'; return 0 ;;
        # v1.240: the set probe reads the terse listing (`nft -t list sets ip`).
        "list sets ip"|"-t list sets ip")
            [[ "$MODE" == "no-table" ]] && { printf 'table ip filter\n'; return 0; }
            [[ "$MODE" == "no-sets" ]] && {
                printf 'table ip nftban {\n\tset tcp_ports_in {\n'; return 0; }
            printf 'table ip nftban {\n\tset tcp_ports_in {\n\tset ssh_ports {\n'
            return 0 ;;
        "list table ip nftban")
            [[ "$MODE" == "no-table" ]] && return 1; return 0 ;;
        "list set ip nftban tcp_ports_in")
            [[ "$MODE" == "no-table" ]] && return 1
            echo "set tcp_ports_in { elements = { $TCP_ELEMS } }"; return 0 ;;
        "list set ip nftban ssh_ports")
            { [[ "$MODE" == "no-table" || "$MODE" == "no-sets" ]]; } && return 1
            echo "set ssh_ports { elements = { $SSH_ELEMS } }"; return 0 ;;
        *) return 0 ;;
    esac
}

eq() { if [[ "$1" == "$2" ]]; then ok "$3"; else bad "$3 (got '$1')"; fi; }

echo "== nftban_ssh_apply_state =="
MODE=ready;    eq "$(nftban_ssh_apply_state 'ip nftban')" "ready"    "ready when table+both sets present"
MODE=no-table; eq "$(nftban_ssh_apply_state 'ip nftban')" "no-table" "no-table when table absent"
MODE=no-sets;  eq "$(nftban_ssh_apply_state 'ip nftban')" "no-sets"  "no-sets when ssh_ports missing"
# v1.228.4 PR-3 — the FOURTH state. An unreadable ruleset must NOT collapse into
# no-table: "absent" authorises a rebuild, "cannot-read" must not.
MODE=cannot-read
eq "$(nftban_ssh_apply_state 'ip nftban')" "cannot-read" \
   "cannot-read when the ruleset is unreadable (NOT reported as no-table)"
MODE=ready

echo "== nftban_ssh_port_in_both_sets =="
MODE=ready; TCP_ELEMS="22, 80, 443"; SSH_ELEMS="22"
if nftban_ssh_port_in_both_sets "ip nftban" 22; then ok "22 in BOTH sets -> verified"; else bad "22 both"; fi
TCP_ELEMS="55000, 80, 443"; SSH_ELEMS="22"   # 55000 only in tcp, not ssh_ports
if nftban_ssh_port_in_both_sets "ip nftban" 55000; then bad "55000 only-in-tcp wrongly verified"; else ok "55000 only-in-tcp -> NOT verified"; fi
TCP_ELEMS="22, 80, 443"; SSH_ELEMS="55000"   # 55000 only in ssh_ports, not tcp
if nftban_ssh_port_in_both_sets "ip nftban" 55000; then bad "55000 only-in-ssh wrongly verified"; else ok "55000 only-in-ssh -> NOT verified"; fi

echo "== static: verified-commit gating in maintenance/health =="
M="$REPO_ROOT/cli/lib/nftban/cron/maintenance.sh"
H="$REPO_ROOT/cli/lib/nftban/core/nftban_health_checks_security.sh"
has() { if grep -q "$2" "$1"; then ok "$3"; else bad "$3"; fi; }
has "$M" 'nftban_ssh_apply_state' "maintenance uses live nftban_ssh_apply_state"
has "$M" 'nftban_ssh_port_in_both_sets' "maintenance verifies both sets"
if grep -q '_kernel_applied' "$M" && grep -q 'kernel apply unverified' "$M"; then ok "maintenance gates active-state on _kernel_applied"; else bad "maintenance state-gate"; fi
has "$H" 'nftban_ssh_apply_state' "health uses live nftban_ssh_apply_state"
has "$H" 'nftban_ssh_port_in_both_sets' "health verifies both sets via kernel (not the add return code)"
# the SSH-port apply blocks must no longer gate on the once-cached value
if grep -nE '_nft_table_available == "true"' "$M" | grep -q .; then bad "maintenance still has _nft_table_available gate in an apply block"; else ok "maintenance: no _nft_table_available gate on SSH apply blocks"; fi

echo
echo "RESULT: pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
