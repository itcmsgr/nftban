#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 UX-L1 (row 1319) - auditor text = what the auditor group gets
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="auditor_scope_wording_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-20"
# meta:description="v1.241 UX-L1, HANDLES row 1319 (an nftban-auditor member cannot run the nftban CLI; measured). G1-G3 ground truth in the shipped files: the dispatcher admits only root or the nftban group; 20-nftban-auditor.rules allows only read verbs (status/show/is-*/list-*); the FHS spec gives /var/lib/nftban/reports/auditors to group nftban-auditor. T1-T3: the three cmd_polkit.sh auditor descriptions (groups list, test, help) no longer say 'Read-only access (status/logs)' and name polkit status/show + reports/auditors and that the CLI needs the nftban group. T4-T5: the dispatcher permission-denied hint (cli/sbin/nftban) and the `polkit test` [NONE] grant hint no longer offer nftban-auditor as CLI access and state its real scope. T6: the 20-nftban-auditor.rules comments no longer claim /var/log/nftban group access or auditor CLI commands (comments only; G2 checks the rule's verbs). Static read. Set PRP_SUBJECT_ROOT to an older tree: T1-T6 FAIL there."
# meta:inventory.files="cli/sbin/nftban,packaging/polkit-1/rules.d/20-nftban-auditor.rules,cli/lib/nftban/core/nftban_fhs_spec.sh,cli/lib/nftban/cli/cmd_polkit.sh"
# meta:inventory.binaries="bash"
# meta:inventory.env_vars="PRP_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="auditor_scope_wording_v1241_test"
# meta:ta.owner="security"
# meta:ta.module="polkit"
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
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
rd(){ [[ -f "$ROOT/$1" ]] && printf '%s' "$(<"$ROOT/$1")"; }

echo "=== v1.241 row 1319: auditor scope wording ==="
DISP="$(rd cli/sbin/nftban)"; RULES="$(rd packaging/polkit-1/rules.d/20-nftban-auditor.rules)"
FHS="$(rd cli/lib/nftban/core/nftban_fhs_spec.sh)"; POL="$(rd cli/lib/nftban/cli/cmd_polkit.sh)"
[[ -n "$POL" ]] || { echo "  NOT_EXECUTED: cmd_polkit.sh missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }

[[ "$DISP" == *"Be a member of the 'nftban' group (operators)"* ]] && ok "G1 dispatcher admits root or the nftban group" || no "G1 dispatcher requirement text changed"
allowed="${RULES#*var allowedVerbs = [}"; allowed="${allowed%%];*}"
[[ "$allowed" == *'"status"'* && "$allowed" == *'"show"'* && "$allowed" != *'"start"'* && "$allowed" != *'"restart"'* ]] \
    && ok "G2 auditor polkit rule: read verbs only (status/show/...)" || no "G2 allowedVerbs" "$allowed"
[[ "$FHS" == *'["/var/lib/nftban/reports/auditors"]="0770|root|nftban-auditor|'* ]] && ok "G3 FHS: reports/auditors 0770 root:nftban-auditor" || no "G3 FHS row"

[[ "$POL" != *"Read-only access (status/logs)"* && "$POL" == *"systemctl status/show (polkit) + reports/auditors"* && "$POL" == *"(the nftban CLI needs the nftban group)"* ]] \
    && ok "T1 groups list: polkit status/show + reports/auditors; CLI needs nftban" || no "T1 groups list text"
[[ "$POL" != *"[AUDITOR] Read-only access (status, logs, reports)"* && "$POL" == *"[AUDITOR] Read-only: systemctl status/show of units (polkit) and"* ]] \
    && ok "T2 polkit test role line" || no "T2 role line"
[[ "$POL" != *"Auditors - Read-only access (status, logs)"* && "$POL" == *"/var/lib/nftban/reports/auditors; not the nftban CLI"* ]] \
    && ok "T3 polkit help groups" || no "T3 help text"
[[ "$DISP" != *"For read-only auditor access:"* && "$DISP" == *"The nftban-auditor group does not run nftban. It grants read-only"* ]] \
    && ok "T4 dispatcher permission-denied hint: auditor does not run nftban; real scope" || no "T4 dispatcher hint"
[[ "$POL" != *'$user  # Auditor access"'* && "$POL" == *'# Auditor: systemctl status/show (polkit)"'* ]] \
    && ok "T5 polkit test [NONE] hint: auditor scope, not 'Auditor access'" || no "T5 polkit grant hint"
[[ "$RULES" != *"/var/log/nftban/: nftban:nftban-auditor 750"* && "$RULES" != *"(group: nftban-auditor, mode: 750)"* \
   && "$RULES" != *"defines which CLI commands auditors can run"* && "$RULES" == *"members cannot run the nftban CLI"* ]] \
    && ok "T6 20-nftban-auditor.rules comments: no log/CLI access claims; states the CLI limit" || no "T6 rules comments"

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
