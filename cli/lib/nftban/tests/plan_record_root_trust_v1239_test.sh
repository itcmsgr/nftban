#!/usr/bin/env bash
# =============================================================================
# NFTBan - plan records: root-only location, input trust, no-follow staging (v1.239)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="plan_record_root_trust_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="SEC-ROOT-PLAN-RECORD-WRITE-FOLLOWS-SYMLINK-IN-NFTBAN-RUN-DIR. The convergence transaction (nftban_plan_txn_begin/commit, shared by firewall rebuild and DDoS enable) runs as root. (a) a symlink planted at the old predictable staging name of the generation commit is not written through; (b) a record directory owned by another account is not trusted: the transaction refuses (rc 5) and never carries a forged record forward; the default record and generation paths are the root-only /run/nftban-writers; (c) rebuild-shaped and DDoS-enable-shaped transactions still commit the same records; (d) the PortScan readers (shell and Go) and module_txn resolve the same root-only directory. Temp dirs only, no root, no firewall change."
# meta:ta.id="plan_record_root_trust_v1239_test"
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
# meta:inventory.files="cli/lib/nftban/lib/module_authority.sh,cli/lib/nftban/lib/module_txn.sh,cli/lib/nftban/core/nftban_portscan.sh,cli/lib/nftban/core/nftban_ddos.sh"
# meta:inventory.binaries="bash,sed,grep,stat,mktemp"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_PLAN_RECORD_DIR,NFTBAN_PLAN_GENERATION_FILE,NFTBAN_PLAN_TRUST_UID,NFTBAN_RUN_DIR,NFTBAN_WRITERS_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (config, record and lock dirs redirected to a temp dir)"
# =============================================================================

set -Eeuo pipefail

ROOT="${NFTBAN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
AUTH="$ROOT/cli/lib/nftban/lib/module_authority.sh"
MTXN="$ROOT/cli/lib/nftban/lib/module_txn.sh"
PS="$ROOT/cli/lib/nftban/core/nftban_portscan.sh"
DD="$ROOT/cli/lib/nftban/core/nftban_ddos.sh"
FAILURES=0
fail() { FAILURES=$((FAILURES + 1)); echo "  FAIL  $1"; }
ok()   { echo "  ok    $1"; }
eq()   { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1 (expected [$3], got [$2])"; fi; }

echo "=== plan records: root-only location, input trust, no-follow staging (v1.239) ==="
for f in "$AUTH" "$MTXN" "$PS" "$DD"; do
    [[ -f "$f" ]] || { echo "::error::SUBJECT_NOT_FOUND: $f"; exit 1; }
done

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/conf.d/ddos" "$TMP/conf.d/portscan" "$TMP/run" "$TMP/writers" "$TMP/attacker"
chmod 0700 "$TMP/writers"

# ---------------------------------------------------------------------------
# (b0)/(d) defaults: resolved in a clean child, before any test redirection.
# ---------------------------------------------------------------------------
echo "--- (b0)(d) default locations ---"
defaults="$(env -u NFTBAN_PLAN_RECORD_DIR -u NFTBAN_PLAN_GENERATION_FILE \
    NFTBAN_CONFIG_DIR="$TMP" NFTBAN_WRITERS_DIR="$TMP/writers" bash -c '
        source "$1" >/dev/null 2>&1; source "$2" >/dev/null 2>&1
        printf "%s|%s|%s|%s\n" "$NFTBAN_PLAN_RECORD_DIR" "$NFTBAN_PLAN_GENERATION_FILE" \
            "$(nftban_plan_record_path portscan 3)" "$(nftban_mtxn_record_path portscan)"
    ' _ "$AUTH" "$MTXN" 2>/dev/null)" || defaults=""
IFS='|' read -r d_dir d_gen d_ps d_txn <<<"$defaults" || true
eq "default plan record dir is the root-only writers dir" "$d_dir" "/run/nftban-writers"
eq "default generation file is in the root-only writers dir" "$d_gen" "/run/nftban-writers/convergence-generation"
eq "PortScan plan record path (reader + publisher) resolves there" "$d_ps" "/run/nftban-writers/module-plan-portscan.env.3"
eq "module_txn record path resolves there" "$d_txn" "/run/nftban-writers/module-txn-portscan.env"
# The PortScan daemon (Go) reads the same directory.
if grep -q '^var PlanRecordDir = "/run/nftban-writers"$' "$ROOT/internal/nftbanconf/modeplan.go" \
   && ! grep -q 'loadModeConfig(cfg.ConfigDir, cfg.RunDir' "$ROOT/internal/portscan/module.go"; then
    ok "Go PortScan reader uses nftbanconf.PlanRecordDir = /run/nftban-writers"
else
    fail "Go PortScan reader still reads plans from cfg.RunDir (/run/nftban)"
fi

# ---------------------------------------------------------------------------
# Hermetic redirection for the functional arms.
# ---------------------------------------------------------------------------
export NFTBAN_CONFIG_DIR="$TMP"
export NFTBAN_RUN_DIR="$TMP/run"
export NFTBAN_WRITERS_DIR="$TMP/writers"
export NFTBAN_PLAN_RECORD_DIR="$TMP/writers"
export NFTBAN_PLAN_GENERATION_FILE="$TMP/writers/convergence-generation"
# shellcheck source=/dev/null
source "$AUTH"

setcfg() {  # setcfg <module> <enabled> <mode>
    local K; K="$( [[ $1 == ddos ]] && echo DDOS || echo PORTSCAN )"
    printf '%s_ENABLED="%s"\n%s_MODE="%s"\n' "$K" "$2" "$K" "$3" > "$TMP/conf.d/$1/main.conf"
}
stage() {   # stage <module> <generation> <effective> — what a publisher writes
    printf 'NFTBAN_PLAN_MODULE=%s\nNFTBAN_PLAN_CONFIGURED_MODE=%s\nNFTBAN_PLAN_EFFECTIVE_MODE=%s\nNFTBAN_PLAN_BOUND_GENERATION=%s\n' \
        "$1" "classic" "$3" "$2" > "$(nftban_plan_record_path "$1" "$2")"
}
setcfg ddos true classic
setcfg portscan true classic

# ---------------------------------------------------------------------------
# (c) rebuild shape, then DDoS-enable shape (carry-forward), in a trusted dir.
# ---------------------------------------------------------------------------
echo "--- (c) normal transactions ---"
rc=0; nftban_plan_txn_begin ddos portscan || rc=$?
eq "rebuild-shaped begin succeeds in a root-only dir" "$rc" "0"
stage ddos 1 classic; stage portscan 1 classic
rc=0; nftban_plan_txn_commit || rc=$?
eq "rebuild-shaped commit succeeds" "$rc" "0"
eq "generation advanced to 1" "$(nftban_plan_generation_current)" "1"
rc=0; nftban_plan_txn_begin ddos || rc=$?
eq "DDoS-enable-shaped begin (carries portscan forward) succeeds" "$rc" "0"
stage ddos 2 classic
rc=0; nftban_plan_txn_commit || rc=$?
eq "DDoS-enable-shaped commit succeeds" "$rc" "0"
eq "generation advanced to 2" "$(nftban_plan_generation_current)" "2"
exp="$(sed 's/^NFTBAN_PLAN_BOUND_GENERATION=.*/NFTBAN_PLAN_BOUND_GENERATION=2/' "$TMP/writers/module-plan-portscan.env.1")"
eq "carried-forward portscan record is the same record bound to 2" \
    "$(cat "$TMP/writers/module-plan-portscan.env.2")" "$exp"
eq "PortScan reader sees the committed record" \
    "$(nftban_module_report_modes portscan | sed -n 's/^NFTBAN_REPORT_EFFECTIVE_MODE=//p')" "classic"
left="$(find "$TMP/writers" -name '*.tmp.*' -o -name 'convergence-generation.?*' | wc -l)"
eq "no staging files left behind" "$left" "0"

# ---------------------------------------------------------------------------
# (a) a symlink at the old predictable staging name is NOT written through.
#     Old code: tmp="${gf}.$$"; printf > "$tmp"; mv — the planted link is followed.
# ---------------------------------------------------------------------------
echo "--- (a) planted symlink at the old staging name ---"
printf 'VICTIM-ORIGINAL\n' > "$TMP/attacker/victim"
ln -s "$TMP/attacker/victim" "$TMP/writers/convergence-generation.$$"
rc=0; nftban_plan_txn_begin ddos portscan || rc=$?
stage ddos 3 classic; stage portscan 3 classic
nftban_plan_txn_commit || rc=$?
eq "transaction with a planted link still completes" "$rc" "0"
eq "symlink target untouched" "$(cat "$TMP/attacker/victim")" "VICTIM-ORIGINAL"
if [[ -L "$TMP/writers/convergence-generation" ]]; then
    fail "generation file became the attacker's symlink"
else
    ok "generation file is a regular file, not the planted link"
fi
eq "generation advanced to 3" "$(nftban_plan_generation_current)" "3"
rm -f "$TMP/writers/convergence-generation.$$"

# ---------------------------------------------------------------------------
# (b) a record directory another account controls is NOT trusted.
# ---------------------------------------------------------------------------
echo "--- (b) forged record in a service-account-controlled dir ---"
svc="$TMP/svc"; mkdir -p "$svc"; chmod 0755 "$svc"
printf '1\n' > "$svc/convergence-generation"
# The forged record: what a compromised account wants root to carry forward.
printf 'NFTBAN_PLAN_MODULE=portscan\nNFTBAN_PLAN_CONFIGURED_MODE=classic\nNFTBAN_PLAN_EFFECTIVE_MODE=inactive\nNFTBAN_PLAN_BOUND_GENERATION=1\nFORGED=1\n' \
    > "$svc/module-plan-portscan.env.1"
# Root expects uid 0; the dir belongs to another uid (the service account). Simulated
# without root: NFTBAN_PLAN_TRUST_UID names an owner other than the test's own uid.
other=$(( EUID == 0 ? 65534 : 0 ))
rc="$( ( export NFTBAN_PLAN_RECORD_DIR="$svc" NFTBAN_PLAN_GENERATION_FILE="$svc/convergence-generation" \
               NFTBAN_PLAN_TRUST_UID="$other"
         nftban_plan_txn_begin ddos 2>"$TMP/b.err" ) && echo 0 || echo $? )"
eq "dir owned by another account: transaction refused (rc 5)" "$rc" "5"
grep -q 'NOT trusted' "$TMP/b.err" && ok "refusal says why" || fail "refusal message missing"
[[ -e "$svc/module-plan-portscan.env.2" ]] \
    && fail "forged record was carried forward to generation 2" \
    || ok "forged record NOT carried forward"

echo ""
if (( FAILURES > 0 )); then
    echo "RESULT: FAIL ($FAILURES)"
    exit 1
fi
echo "RESULT: PASS"
