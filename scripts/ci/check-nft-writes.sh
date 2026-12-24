#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# =============================================================================
# NFTBan v1.0.0 - CI Gate: nft Write Detection
# =============================================================================
# meta:name="check-nft-writes"
# meta:type="script"
# meta:version="1.0.1"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="Enforce single-writer architecture for nftables operations"
# meta:inventory.files=""
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
# TWO-TIER ENFORCEMENT:
#   WRITE operations - ENFORCED (blocks PR when not in allowed paths)
#   READ operations  - WARNED (allowed temporarily during migration)
#
# Exit codes:
#   0 = No WRITE violations (READ warnings don't fail)
#   1 = WRITE violations found (PR must not merge)
#
# Usage:
#   ./scripts/ci/check-nft-writes.sh              # Enforce writes, warn reads
#   ./scripts/ci/check-nft-writes.sh --warn-all   # Warn only (migration mode)
# =============================================================================

set -Eeuo pipefail

# Mode
WARN_ALL=0
[[ "${1:-}" == "--warn-all" ]] && WARN_ALL=1

# =============================================================================
# PATTERNS
# =============================================================================

# WRITE operations - these MUST go through daemon (ENFORCED)
# Matches: nft add, nft delete, nft flush, nft insert, nft create, nft destroy, nft replace
NFT_WRITE_PATTERN='nft[[:space:]]+(add|delete|flush|insert|create|destroy|replace)[[:space:]]'

# Also catch: nft -f (apply ruleset)
NFT_APPLY_PATTERN='nft[[:space:]]+-[cfj]*f[[:space:]]'

# Go exec.Command patterns for writes
# Catches: add, delete, flush, insert, create
# Note: "-f" is handled separately to exclude "-c", "-f" (validation only)
GO_WRITE_PATTERN='exec\.Command\("nft".*"(add|delete|flush|insert|create)"'
GO_APPLY_PATTERN='exec\.Command\("nft",\s*"-f"'

# READ operations - allowed temporarily but should migrate (WARNED)
# Matches: nft list, nft get
NFT_READ_PATTERN='nft[[:space:]]+(list|get)[[:space:]]'

# Allowed paths — each entry carries a rationale (v1.150 AUTH-3: allowlist is
# annotated, not a bare list). Categories: AUTHORITY (the daemon writer),
# IPC (client lib), RENDER/REPAIR (root-only rebuild/restore/repair),
# EMERGENCY-GATED (direct write only under NFTBAN_EMERGENCY_MODE / daemon-down),
# LOW-LEVEL-TOOL (apply/rollback helpers), TEST-ONLY.
#   AUTHORITY:
#     cmd/nftband/                — the daemon (sole intended nft writer)
#     internal/nftbackend/        — Backend: the declared single write authority
#     internal/setsync/           — NFTManager netlink set ops (shared by the authority)  [v1.150 AUTH-2]
#   IPC:
#     nft_ipc.sh                  — shell IPC client (+ gated emergency fallback)
#   RENDER/REPAIR (root-only):
#     health_fixes, maintenance, autoheal, nft_fragment,
#     (firewall-init-with-delay removed v1.241: it no longer loads last.nft, so it writes nothing)
#     cmd_firewall, cmd_flush, firewall_conflicts, health_checks_security,
#     cmd_whitelist, cmd_zabbix, cmd_health_core, cmd_firewall_logs
#   EMERGENCY-GATED:
#     ddos_classic   — penalty escalation now routes via daemon IPC (v1.150 AUTH-1);
#                      remaining direct write is the gated NFTBAN_EMERGENCY_MODE fallback only
#     service_control— nftban disable --flush-rules (daemon may not be running)
#     nftban_system_ip— whitelist fallback when daemon is down (postinst safety)
#   LOW-LEVEL-TOOL (extensionless cli/sbin — v1.150 AUTH-2 now in scan scope):
#     cli/sbin/nftban-apply      — ruleset apply (nft -f)
#     cli/sbin/nftban-rollback   — emergency rollback (nft -f + table delete)
#     cli/lib/nftban/lib/commit_confirm.sh — v1.235 commit-confirm rollback: ONE nft -f
#                      transaction replacing ONLY ip/ip6 nftban with the pre-apply dump
#                      (takes over the retired nftban-rollback role; daemon may be down)
#     install/helpers/nftban-boot-early.sh — v1.235 emergency-bypass BACKSTOP: deletes
#                      ONLY ip/ip6 nftban in early boot (no daemon by design)
#   TEST-ONLY:
#     scripts/ci/                 — this gate + CI helpers
#     scripts/test_server_cleanup.sh — lab teardown (nft delete table)
#     commit_confirm_v1235_test.sh, row486_disable_bypass_v1235_test.sh — assert ON these
#                      writers (stubbed nft; contain nft-write command strings)
#     nft_writer_authority_v150_test.sh — asserts ON this policy (contains nft-write
#                                   text in descriptions/patterns; never runs in production)
#     blacklist_refresh_no_failopen_v192_test.sh — v1.192 set-refresh atomicity
#                                   harness: raw nft writes target a THROWAWAY test
#                                   table (nftban_failopen_test_$$), never production;
#                                   lab/root-only, skips without root/nft.
# REMOVED v1.150 AUTH-4: nftban_geoban.sh (0 direct nft writes — routes via nft_ipc_apply_ruleset).
#     legacy_restore_neutralized_v1229_test.sh — R2/O1 gate. Its T4 falsifiability
#                                   arm REINTRODUCES the removed destructive prefix
#                                   (`nft delete table ip nftban`) to prove the harness
#                                   can still detect it; without that arm T2/T3 would be
#                                   vacuous. Every nft/systemctl/vendor call is
#                                   PATH-SHADOWED to a recording mock inside a mktemp
#                                   sandbox — the real nft binary is never reached, so
#                                   this is strictly weaker than the v1.192 throwaway-
#                                   table precedent.
#     firewall_restore_scoped_v1235_test.sh — v1.235 A1 hermetic harness. nft and
#                                   systemctl are shell FUNCTIONS that only record their
#                                   arguments; the matched text is the recorded-call
#                                   patterns (`^nft -f`, `^nft -c -f`) and the R5 assertion
#                                   that names `nft flush ruleset` as the forbidden command.
#                                   The real nft binary is never reached.
#     firewall_restore_foreign_tables_netns_v1235_test.sh — v1.235 A1 F-A1-1 kernel arm
#                                   (ROOT_LAB, lab-manual). Every nft write runs inside a
#                                   THROWAWAY network namespace (a1f_$$) deleted on exit,
#                                   never against the host ruleset; systemctl is stubbed.
#                                   Same class as the v1.192 throwaway-table precedent.
#     forward_policy_netns_v1235_test.sh — v1.235 forwarding kernel arm (ROOT_LAB,
#                                   lab-manual). Every nft write (ruleset load, DNAT
#                                   fixture, ban/whitelist elements) runs inside THROWAWAY
#                                   network namespaces (fp$$*) deleted on exit; the host
#                                   ruleset is never addressed. Same class as above.
#     internal/opqueue/family_resolution_netns_v1238_1_test.go — v1.238.1 F2 kernel arm
#                                   (ROOT_LAB, lab-manual). Its nft calls (flush ruleset, nft -f -)
#                                   run ONLY inside a private network namespace (`unshare -n`,
#                                   NFTBAN_NETNS_TEST=1); requirePrivateNetns refuses the host
#                                   netns (netns id == PID 1's) and skips otherwise. The host
#                                   ruleset is never addressed. Same class as above.
#     health_feeds_kernel_parity_cli_v1239_1_test.sh — v1.239.1 O1 CLI arm (ROOT_LAB,
#                                   lab-manual). Its nft writes (load of a COPY of the host
#                                   ruleset, flush of the two feed sets, one control element)
#                                   run ONLY via `ip netns exec` in a THROWAWAY namespace
#                                   (nfbo1$$) deleted on exit; the host ruleset is only read.
#                                   Same class as the two netns tests above.
#     icmp_echo_ddos_limiter_netns_v1240_test.sh — v1.240 ICMP limiter kernel arm (ROOT_LAB
#                                   kernel test; writes only inside a throwaway ip netns, f2icmpH$$ /
#                                   f2icmpP$$, deleted on exit). Same class as the netns tests above.
#     forward_antispoof_netns_v1241_test.sh — v1.241 forward anti-spoofing kernel arm (ROOT_LAB,
#                                   lab-manual). Its nft writes (ruleset load, `nft replace rule` of the
#                                   anti-spoof rule for the falsifiability arms) run ONLY via `ip netns
#                                   exec` in THROWAWAY namespaces deleted on exit; the host ruleset is
#                                   never addressed. Same class as the netns tests above.
#     forward_publish_coexist_netns_v1241_test.sh — v1.241 C2/C3 published port + foreign forward chain kernel arm (ROOT_LAB, lab-manual).
#     forward_route_netns_v1241_test.sh — v1.241 S2 route rows kernel arm (ROOT_LAB, lab-manual).
#                                   Its nft writes (ruleset load and reload, an internet-side counter
#                                   table) run ONLY via `ip netns exec` in THROWAWAY namespaces deleted
#                                   on exit; the host ruleset is never addressed. Same class as above.
#     forward_hostzone_netns_v1241_test.sh — v1.241 S4 host destination kernel arm (ROOT_LAB, lab-manual).
#     whitelist_scope_netns_v1241_test.sh — v1.241 whitelist INPUT vs FORWARD kernel arm (ROOT_LAB,
#                                   lab-manual). Same class as forward_hostzone (throwaway namespaces only).
#     whitelist_seed_spoof_netns_v1241_test.sh — v1.241 seed-spoof kernel arm (ROOT_LAB, lab-manual).
#                                   Same class as forward_hostzone (throwaway namespaces only).
#     boot_emergency_e1_v1241_test.sh — v1.241 boot emergency-ruleset kernel arm (section D,
#                                   ROOT_LAB). Its nft writes (flush, fixture tables, projection
#                                   loads) run ONLY under `unshare -n` with NFTBAN_NETNS_TEST=1;
#                                   the arm refuses the host netns (netns id == PID 1's) and skips
#                                   without root. Sections A-C write nothing. Same class as above.
#     internal/opqueue/table_absent_netns_v1241_test.go — v1.241 boot stage b kernel arm (ROOT_LAB).
#                                   Its nft calls (flush ruleset, nft -f - fixtures) run ONLY inside a
#                                   private network namespace (`unshare -n`, NFTBAN_NETNS_TEST=1); it
#                                   refuses the host netns (netns id == PID 1's) and skips otherwise.
#                                   Same class as family_resolution_netns_v1238_1_test.go.
#     commit_confirm_lists_kernel_v1241_test.sh — v1.241 rollback boundary kernel arm (ROOT_LAB,
#                                   lab-manual). Its nft writes (a small nftban table and the bans of
#                                   the test) run ONLY under `unshare -n`; the test refuses the host
#                                   netns (netns id == PID 1's). Same class as the netns tests above.
ALLOWED_REGEX='^(cmd/nftband/|internal/nftbackend/|internal/setsync/|scripts/ci/|scripts/test_server_cleanup\.sh|cli/lib/nftban/tests/nft_writer_authority_v150_test\.sh|cli/lib/nftban/tests/blacklist_refresh_no_failopen_v192_test\.sh|cli/lib/nftban/tests/rebuild_atomic_rollback_v1228_10_test\.sh|cli/lib/nftban/tests/ghost_table_foreign_preservation_v1228_11_test\.sh|cli/lib/nftban/tests/legacy_restore_neutralized_v1229_test\.sh|cli/lib/nftban/tests/firewall_restore_scoped_v1235_test\.sh|cli/lib/nftban/tests/firewall_restore_foreign_tables_netns_v1235_test\.sh|cli/lib/nftban/tests/forward_policy_netns_v1235_test\.sh|cli/lib/nftban/tests/health_feeds_kernel_parity_cli_v1239_1_test\.sh|cli/lib/nftban/tests/icmp_echo_ddos_limiter_netns_v1240_test\.sh|cli/lib/nftban/tests/forward_antispoof_netns_v1241_test\.sh|cli/lib/nftban/tests/boot_emergency_e1_v1241_test\.sh|internal/opqueue/family_resolution_netns_v1238_1_test\.go|internal/opqueue/table_absent_netns_v1241_test\.go|cli/sbin/nftban-apply|cli/sbin/nftban-rollback|cli/lib/nftban/lib/nft_ipc\.sh|cli/lib/nftban/core/nftban_health_fixes\.sh|cli/lib/nftban/cron/maintenance\.sh|cli/lib/nftban/helpers/autoheal\.sh|cli/lib/nftban/lib/nft_fragment\.sh|cli/lib/nftban/cli/cmd_firewall\.sh|cli/lib/nftban/cli/cmd_flush\.sh|cli/lib/nftban/core/nftban_ddos_classic\.sh|cli/lib/nftban/core/nftban_firewall_conflicts\.sh|cli/lib/nftban/core/nftban_health_checks_security\.sh|cli/lib/nftban/cli/cmd_whitelist\.sh|cli/lib/nftban/cli/cmd_zabbix\.sh|cli/lib/nftban/cli/cmd_health_core\.sh|cli/lib/nftban/cli/cmd_firewall_logs\.sh|cli/lib/nftban/lib/service_control\.sh|cli/lib/nftban/core/nftban_system_ip\.sh|cli/lib/nftban/lib/commit_confirm\.sh|install/helpers/nftban-boot-early\.sh|cli/lib/nftban/tests/commit_confirm_v1235_test\.sh|cli/lib/nftban/tests/row486_disable_bypass_v1235_test\.sh|cli/lib/nftban/tests/forward_route_netns_v1241_test\.sh|cli/lib/nftban/tests/forward_publish_coexist_netns_v1241_test\.sh|cli/lib/nftban/tests/forward_hostzone_netns_v1241_test\.sh|cli/lib/nftban/tests/whitelist_scope_netns_v1241_test\.sh|cli/lib/nftban/tests/whitelist_seed_spoof_netns_v1241_test\.sh|cli/lib/nftban/tests/commit_confirm_lists_kernel_v1241_test\.sh)'

# =============================================================================
# MAIN
# =============================================================================

echo "========================================"
echo "NFTBan Architecture Check: nft Operations"
echo "========================================"
echo ""
echo "Policy: All nft WRITE operations must go through nftband daemon"
echo "See: ARCHITECTURE-NFT-POLICY.md"
echo ""

WRITE_FILE=$(mktemp)
READ_FILE=$(mktemp)
trap 'rm -f "$WRITE_FILE" "$READ_FILE"' EXIT

# -----------------------------------------------------------------------------
# WRITE VIOLATIONS (ENFORCED)
# -----------------------------------------------------------------------------

echo "Scanning for WRITE violations..."

# Shell: nft add/delete/flush/insert/create/destroy/replace
# v1.150 AUTH-2: scan scope widened to scripts/ and the extensionless cli/sbin/*
# tools (previously blind spots). cli/sbin is scanned WITHOUT the *.sh filter
# because nftban-apply/nftban-rollback have no extension.
grep -rn -E "$NFT_WRITE_PATTERN" \
    --include="*.sh" \
    cli/ pkg/ install/ scripts/ 2>/dev/null | \
    grep -v -E "$ALLOWED_REGEX" | \
    grep -v -E '^[^:]+:[0-9]+:[[:space:]]*#' | \
    grep -v -E 'echo.*nft[[:space:]]+(add|delete|flush)' | \
    grep -v -E 'printf.*nft[[:space:]]+(add|delete|flush)' \
    >> "$WRITE_FILE" || true

# Shell: extensionless cli/sbin/* tools (AUTH-2)
grep -rnI -E "$NFT_WRITE_PATTERN" cli/sbin/ 2>/dev/null | \
    grep -v -E "$ALLOWED_REGEX" | \
    grep -v -E '^[^:]+:[0-9]+:[[:space:]]*#' | \
    grep -v -E 'echo.*nft[[:space:]]+(add|delete|flush)' | \
    grep -v -E 'printf.*nft[[:space:]]+(add|delete|flush)' \
    >> "$WRITE_FILE" || true

# Shell: nft -f (apply ruleset)
grep -rn -E "$NFT_APPLY_PATTERN" \
    --include="*.sh" \
    cli/ pkg/ install/ scripts/ 2>/dev/null | \
    grep -v -E "$ALLOWED_REGEX" | \
    grep -v -E '^[^:]+:[0-9]+:[[:space:]]*#' \
    >> "$WRITE_FILE" || true

# Shell: nft -f in extensionless cli/sbin/* tools (AUTH-2)
grep -rnI -E "$NFT_APPLY_PATTERN" cli/sbin/ 2>/dev/null | \
    grep -v -E "$ALLOWED_REGEX" | \
    grep -v -E '^[^:]+:[0-9]+:[[:space:]]*#' \
    >> "$WRITE_FILE" || true

# Go: exec.Command("nft", "add/delete/flush...")
# v1.150 AUTH-2: internal/ added (the authority lives there; a rogue internal/
# writer using exec was previously invisible to the gate).
grep -rn -E "$GO_WRITE_PATTERN" \
    --include="*.go" \
    pkg/ cmd/ internal/ 2>/dev/null | \
    grep -v -E "$ALLOWED_REGEX" \
    >> "$WRITE_FILE" || true

# Go: exec.Command("nft", "-f", ...) but NOT "-c", "-f" (validation)
grep -rn -E "$GO_APPLY_PATTERN" \
    --include="*.go" \
    pkg/ cmd/ internal/ 2>/dev/null | \
    grep -v -E "$ALLOWED_REGEX" | \
    grep -v '"-c"' \
    >> "$WRITE_FILE" || true

# Deduplicate
sort -u "$WRITE_FILE" -o "$WRITE_FILE"
WRITE_COUNT=$(wc -l < "$WRITE_FILE" | tr -d ' ')

# -----------------------------------------------------------------------------
# READ VIOLATIONS (WARNED)
# -----------------------------------------------------------------------------

echo "Scanning for READ operations (informational)..."

grep -rn -E "$NFT_READ_PATTERN" \
    --include="*.sh" \
    cli/ pkg/ install/ 2>/dev/null | \
    grep -v -E "$ALLOWED_REGEX" | \
    grep -v -E '^[^:]+:[0-9]+:[[:space:]]*#' \
    >> "$READ_FILE" || true

sort -u "$READ_FILE" -o "$READ_FILE"
READ_COUNT=$(wc -l < "$READ_FILE" | tr -d ' ')

# =============================================================================
# OUTPUT
# =============================================================================

echo ""
echo "========================================"
echo "RESULTS"
echo "========================================"
echo ""

# WRITE violations
if [[ "$WRITE_COUNT" -gt 0 ]]; then
    echo "WRITE VIOLATIONS: $WRITE_COUNT (MUST FIX)"
    echo "----------------------------------------"
    echo "Files with WRITE violations:"
    cut -d: -f1 "$WRITE_FILE" | sort | uniq -c | sort -rn | while read -r count file; do
        echo "  $file ($count)"
    done
    echo ""
    echo "Details:"
    cat "$WRITE_FILE"
    echo ""
else
    echo "WRITE VIOLATIONS: 0 (PASS)"
fi

echo ""

# READ warnings
if [[ "$READ_COUNT" -gt 0 ]]; then
    echo "READ OPERATIONS: $READ_COUNT (info only, not enforced)"
    echo "----------------------------------------"
    echo "Files with direct nft reads:"
    # v1.241 row 1291: no `| head` here. head exits after 10 lines; under pipefail the
    # upstream sort then dies of SIGPIPE and the gate intermittently exits 141.
    _read_top="$(cut -d: -f1 "$READ_FILE" | sort | uniq -c | sort -rn)"
    _read_n=0
    while read -r count file; do
        _read_n=$((_read_n + 1)); [[ $_read_n -le 10 ]] || break
        echo "  $file ($count)"
    done <<<"$_read_top"
    echo "  (showing top 10, $READ_COUNT total)"
else
    echo "READ OPERATIONS: 0"
fi

echo ""
echo "========================================"

# =============================================================================
# EXIT CODE
# =============================================================================

if [[ "$WRITE_COUNT" -eq 0 ]]; then
    echo "RESULT: PASS - No WRITE violations"
    echo ""
    exit 0
fi

# WRITE violations exist
echo ""
echo "To fix WRITE violations:"
echo "  1. For bash: use nft_ipc_* functions from lib/nft_ipc.sh"
echo "  2. For Go: use pkg/ipc.Client{}.Call()"
echo "  3. For bulk operations: use nft_ipc_apply_ruleset with .nft files"
echo ""
echo "See: ARCHITECTURE-NFT-POLICY.md"
echo ""

if [[ "$WARN_ALL" -eq 1 ]]; then
    echo "MODE: --warn-all (migration in progress, not enforced)"
    exit 0
else
    echo "MODE: ENFORCED (PR will fail)"
    exit 1
fi
