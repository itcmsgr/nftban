#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239: legacy /run/nftban root locks retired + v1.238 upgrade bridge
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="legacy_run_locks_retired_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="v1.239 SEC-LEGACY-RUN-NFTBAN-LOCKS-STILL-TAKEN-SERVICE-ACCOUNT-CAN-HOLD (owner GO 2026-11-30). A census: no product code line (shell, Go, systemd units, packaging; comments excluded) names nft_operations.lock, session_whitelist.lock, maintenance.lock or nft_writers.lock under /run/nftban or builds them from NFTBAN_RUN_DIR; the Go and shell legacy-lock helpers are gone; the maintenance unit takes one flock, on /run/nftban-writers. Behaviour: with the old /run/nftban copy of nft_operations.lock HELD (sandbox), the shell compatibility helper takes nothing and the REAL module_authority.sh convergence lock is acquired (it holds the writers lock only). Upgrade gate: the REAL nftban_lock_bridge_preflight (shared package library) proceeds for a fresh install and for 1.238.x or later, and refuses 1.237.x or older and an unknown installed version with exactly the owner message; the REAL DEB preinst refuses an upgrade from 1.237.0 and from an unknown version before running any command, and DEB preinst / RPM %pre call the gate first. Sandbox only; no firewall change, no /run access."
# meta:input="None (repo source read-only; temp dirs)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,sh,flock,grep,find"
# meta:inventory.files="cli/lib/nftban/lib/nft_writers.sh,cli/lib/nftban/lib/module_authority.sh,cli/lib/nftban/lib/nftban_immutable_owned.sh,packaging/deb/preinst,packaging/build_nftban.sh,install/systemd/nftban-maintenance.service"
# meta:inventory.binaries="bash,sh,flock,grep,find"
# meta:inventory.env_vars="NFTBAN_RUN_DIR,NFTBAN_WRITERS_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="legacy_run_locks_retired_v1239_test"
# meta:ta.owner="core"
# meta:ta.module="fhs-state-ownership"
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
LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO="$(cd "$LIB/../../.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
command -v flock >/dev/null || { echo "SKIP: flock missing"; exit 0; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
MSG="Install NFTBan v1.238.4 and let any active rebuild or maintenance job finish. Then retry the v1.239 upgrade."

echo "=== census: no product code takes a root lock in /run/nftban ==="
LOCKS='(nft_operations|session_whitelist|maintenance|nft_writers)\.lock'
PAT="/run/nftban/${LOCKS}|NFTBAN_RUN_DIR[^}]*}/${LOCKS}"
hits="$W/hits"; : > "$hits"
while IFS= read -r -d '' f; do
    case "$f" in */tests/*|*_test.go|*/testdata/*) continue ;; esac
    # comment lines (shell/unit '#', Go '//') describe history; only code is counted
    grep -nE "$PAT" "$f" 2>/dev/null | grep -vE '^[0-9]+:[[:space:]]*(#|//)' | sed "s|^|${f#"$REPO"/}:|" >> "$hits" || true
done < <(find "$REPO/cli/lib/nftban" "$REPO/cli/sbin" "$REPO/internal" "$REPO/cmd" "$REPO/install" "$REPO/packaging" \
              -type f \( -name '*.sh' -o -name '*.go' -o -name '*.service' -o -name '*.timer' -o -name '*.conf' \
                         -o -name 'preinst' -o -name 'postinst' -o -name 'prerm' -o -name 'postrm' \
                         -o -path '*/cli/sbin/*' -o -path '*/cli/lib/nftban/cli/*' \) -print0)
[[ -s "$hits" ]] && no "root lock path in /run/nftban still in product code" "$(tr '\n' ';' < "$hits")" \
                 || ok "no code line names a root lock under /run/nftban (shell, Go, units, packaging)"
if grep -qE 'LegacyLockPath|openLegacyLockFile' "$REPO/internal/nftlock/lock.go" \
   || grep -qE 'sessionWhitelistLegacyLockPath|lockSessionWhitelistLegacy' "$REPO/internal/installer/safety/session_whitelist.go" \
   || grep -q 'nftban_legacy_lock_path' "$LIB/lib/nft_writers.sh"; then
    no "Go/shell legacy-lock helpers still present"
else
    ok "Go nftlock / installer safety / shell nft_writers carry no legacy-lock helper"
fi
U="$REPO/install/systemd/nftban-maintenance.service"
es=$(grep -E '^ExecStart=' "$U" || true)
[[ "$es" == "ExecStart=/usr/bin/flock -n /run/nftban-writers/maintenance.lock /usr/lib/nftban/cron/maintenance.sh" ]] \
  && ok "maintenance unit: one flock, on /run/nftban-writers" || no "maintenance unit ExecStart" "$es"
grep -q 'LIMITATION until v1.239' "$REPO/build/fhs-spec.yaml" && no "fhs-spec still carries the double-lock LIMITATION note" \
  || ok "fhs-spec double-lock LIMITATION note removed"

echo "=== behaviour: a held /run/nftban copy blocks nothing (sandbox) ==="
mkdir -p "$W/run" "$W/writers"
exec 7>"$W/run/nft_operations.lock"; flock -n 7      # the old location, held (v1.237 / service account)
rc=0; out=$(NFTBAN_RUN_DIR="$W/run" NFTBAN_WRITERS_DIR="$W/writers" bash -c '
    source "$1"; nftban_legacy_lock_take nft_operations.lock -n || exit 3
    [[ -z "${NFTBAN_LEGACY_LOCK_FD:-}" ]] || exit 4' _ "$LIB/lib/nft_writers.sh" 2>&1) || rc=$?
[[ $rc -eq 0 ]] && ok "compatibility helper takes nothing while the old copy is held" || no "legacy helper" "rc=$rc $out"
rc=0; out=$(NFTBAN_RUN_DIR="$W/run" NFTBAN_WRITERS_DIR="$W/writers" bash -c '
    source "$1" >/dev/null 2>&1 || true
    _nftban_plan_lock_acquire || exit 3
    [[ -n "${NFTBAN_PLAN_TXN_LOCKFD:-}" ]] || exit 4
    flock -n "$2/nft_operations.lock" true && exit 5       # the writers lock IS held
    _nftban_plan_lock_release "$NFTBAN_PLAN_TXN_LOCKFD"
    flock -n "$2/nft_operations.lock" true || exit 6' _ "$LIB/lib/module_authority.sh" "$W/writers" 2>&1) || rc=$?
[[ $rc -eq 0 ]] && ok "REAL convergence lock acquired (writers lock held, then released) with the old copy held" \
                || no "module_authority convergence lock" "rc=$rc $out"
exec 7>&-

echo "=== upgrade gate: nftban_lock_bridge_preflight (shared package library) ==="
pf(){ sh -c '. "$1"; nftban_lock_bridge_preflight "$2" "$3"' _ "$LIB/lib/nftban_immutable_owned.sh" "$1" "$2" 2>&1; }
for c in "install|" "upgrade|1.238.4" "upgrade|1.238.0" "upgrade|1.239.0" "upgrade|1:1.238.4-1" "upgrade|2.0.0"; do
    rc=0; out=$(pf "${c%%|*}" "${c#*|}") || rc=$?
    [[ $rc -eq 0 && -z "$out" ]] && ok "proceed: ${c%%|*} ${c#*|}" || no "proceed ${c}" "rc=$rc $out"
done
for c in "upgrade|1.237.0" "upgrade|1.236.2" "upgrade|0.9.0" "upgrade|" "upgrade|unknown" "upgrade|1.x" "upgrade|1"; do
    rc=0; out=$(pf "${c%%|*}" "${c#*|}") || rc=$?
    [[ $rc -ne 0 && "$out" == "$MSG" ]] && ok "refuse with the owner message: ${c#*|}" || no "refuse ${c}" "rc=$rc $out"
done

echo "=== upgrade gate: wired first in the package scripts ==="
P="$REPO/packaging/deb/preinst"
mkdir -p "$W/emptybin"
for v in 1.237.0 ""; do
    rc=0; out=$(cd "$W" && PATH="$W/emptybin" /bin/sh "$P" upgrade "$v" 2>&1) || rc=$?
    [[ $rc -ne 0 && "$out" == "$MSG" ]] && ok "REAL DEB preinst upgrade from '${v:-<unknown>}': refused before any command (empty PATH)" \
                                       || no "DEB preinst refusal '${v}'" "rc=$rc $out"
done
first=$(awk '/^case "\$1" in/{c=1} c && /nftban_(lock_bridge|immut_pkg)_preflight/ {print; exit}' "$P")
[[ "$first" == *'nftban_lock_bridge_preflight "$1" "${2:-}"'* ]] && ok "DEB preinst: bridge gate is the first check" || no "DEB order" "$first"
B="$REPO/packaging/build_nftban.sh"
pre=$(awk '/^%pre$/{p=1; next} p && /^%/{exit} p' "$B")
gl=$(grep -n 'nftban_lock_bridge_preflight upgrade' <<<"$pre" | cut -d: -f1 || true)
ml=$(grep -n '^nftban_master_switch_preflight' <<<"$pre" | cut -d: -f1 || true)
[[ -n "$gl" && -n "$ml" && "$gl" -lt "$ml" && "$pre" == *'nftban_lock_bridge_preflight upgrade "\$(head -n 1 /usr/lib/nftban/VERSION 2>/dev/null)"'* ]] \
  && ok "RPM %pre: bridge gate on upgrade, from the old VERSION file, before the other checks" || no "RPM %pre wiring" "gate=$gl master=$ml"

echo ""
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
