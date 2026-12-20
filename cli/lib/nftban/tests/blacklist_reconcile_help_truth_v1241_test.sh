#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: blacklist reconcile help says what the daemon does
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="blacklist-reconcile-help-truth-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="blacklist_reconcile_help_truth_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-help"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="DOC-BLACKLIST-RECONCILE-DESCRIBED-AS-VERIFY (CI-A066). Up to v1.240 `nftban blacklist help` described reconcile as 'verify kernel matches daemon state', but the daemon's reconcile (cmd/nftband/daemon_reconciliation.go runReconciliation) rewrites the set counters from the kernel, reconciles the source index and prunes expired source-index entries: it changes daemon state, not the firewall. Reads the authority (the three calls in runReconciliation) and the help line; a negative arm replays the v1.240 wording and must FAIL. Static, hermetic. NFTBAN_TEST_SUBJECT can point at another copy of cmd_blacklist.sh (BEFORE run)."
# meta:inventory.files="cli/lib/nftban/cli/cmd_blacklist.sh,cmd/nftband/daemon_reconciliation.go"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
SUBJECT="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/cli/cmd_blacklist.sh}"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

# The reconcile help entry: its line and the indented continuation lines, joined.
reconcile_help() {
    awk '/^  reconcile  /{f=1; sub(/^  reconcile +/, ""); printf "%s ", $0; next}
         f && /^                      [^ ]/{sub(/^ +/, ""); printf "%s ", $0; next}
         f{exit}' "$1"
}
help_ok() {
    local h; h=$(reconcile_help "$1")
    [[ -n "$h" ]] || return 1
    [[ "$h" != *"verify kernel matches"* ]] || return 1
    [[ "$h" == *counters* && "$h" == *"source"* && "$h" == *prune* ]] || return 1
    [[ "$h" == *"daemon state only"* && "$h" == *"no firewall rule or set is changed"* ]]
}

echo "=== blacklist reconcile help truth ==="
GO="$ROOT/cmd/nftband/daemon_reconciliation.go"
body=$(awk '/^func \(d \*Daemon\) runReconciliation\(/{f=1} f{print} f&&/^}/{exit}' "$GO")
if [[ "$body" == *"reconcileSetCountersFromKernel("* && "$body" == *"ReconcileWithBackend("* \
      && "$body" == *"PruneExpired()"* ]]; then
    ok "A1 authority: runReconciliation rewrites counters, reconciles the source index, prunes expired entries"
else
    bad "A1 authority changed: re-read runReconciliation before trusting the help"
fi
if help_ok "$SUBJECT"; then ok "H1 help names counters + source index + prune and says daemon state only"
else bad "H1 help: $(reconcile_help "$SUBJECT")"; fi

# Negative arm: the v1.240 wording must fail the same check.
printf '%s\n' "COMMANDS:" \
  "  reconcile           Trigger manual reconciliation (verify kernel matches daemon state)" "" > "$W/old.sh"
if help_ok "$W/old.sh"; then bad "N1 the v1.240 wording passed (check is blind)"
else ok "N1 the v1.240 wording fails the check"; fi

echo "=== blacklist_reconcile_help_truth: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
