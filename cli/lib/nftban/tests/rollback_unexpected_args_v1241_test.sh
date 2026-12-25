#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: nftban rollback restores only without an argument
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="rollback_unexpected_args_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="'nftban rollback --list' restored the latest backup over the installation, because every argument except help was ignored. Runs the REAL nftban_cmd_update handler with two backup files in a sandbox data directory, through every entry that reaches the restore (update rollback, github, git and local rollback): list, --list and status show the backups; every other argument exits 1, is named and restores nothing; the bare command still restores the newest backup. The restore (tar) and the immutable-flag step are recorders: no archive is extracted. The registry and the bash completion advise no unsupported rollback argument."
# meta:input="cmd_update.sh, cmd_update_backup.sh, registry, bash completion (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,grep,mktemp,tar"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/cli/cmd_update_backup.sh,commands.registry.yml,install/bash-completion/nftban"
# meta:inventory.binaries="bash,grep,mktemp,tar"
# meta:inventory.env_vars="NFTBAN_TEST_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="rollback_unexpected_args_v1241_test"
# meta:ta.owner="update"
# meta:ta.module="rollback"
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
ROOT="${NFTBAN_TEST_SUBJECT_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
LIB="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1"; }
for f in "$LIB/cli/cmd_update.sh" "$LIB/cli/cmd_update_backup.sh" "$ROOT/commands.registry.yml" "$ROOT/install/bash-completion/nftban"; do
    [[ -r "$f" ]] || { echo "NOT_EXECUTED: subject missing: $f" >&2; exit 2; }
done
T="$(mktemp -d)" || exit 2
trap 'rm -rf "$T"' EXIT
REC="$T/touched"; B="$T/data/update-backups"
mkdir -p "$B" "$T/etc" "$T/log" "$T/run"
# Real archives: since v1.242 a backup is read and checked before it is restored.
mkdir -p "$T/src/usr/lib/nftban" "$T/src/usr/sbin" "$T/src/etc/nftban"; : > "$T/src/usr/sbin/nftban"
for b in 1.0.0-20260101-000000 2.0.0-20260201-000000; do
    echo "${b%%-*}" > "$T/src/usr/lib/nftban/VERSION"
    tar -czf "$B/nftban-$b.tar.gz" -C "$T/src" usr/lib/nftban usr/sbin/nftban etc/nftban || exit 2
done

# run args... : the real handler in a clean shell. Everything that could change the host is a recorder.
run() {
    : > "$REC"
    OUT="$(NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_DATA_DIR="$T/data" NFTBAN_LOG_DIR="$T/log" \
        NFTBAN_RUN_DIR="$T/run" NFTBAN_WRITERS_DIR="$T/run" NFTBAN_NO_BANNER=1 REC="$REC" bash -c '
            source "$NFTBAN_LIB_DIR/lib/cmd_common.sh" || exit 99
            source "$NFTBAN_LIB_DIR/cli/cmd_update.sh" || exit 99
            tar() { case "$1" in -tzf|-xzOf) command tar "$@"; return ;; esac; local IFS=" "; printf "tar %s\n" "$*" >> "$REC"; }
            dpkg() { return 1; }
            _remove_immutable_flags() { printf "unlock\n" >> "$REC"; }
            _restore_owned_immutable_flags() { :; }
            _fix_broken_dpkg() { printf "dpkg-repair\n" >> "$REC"; }
            _cmd_update_main() { printf "update %s\n" "$*" >> "$REC"; }
            _cmd_update_repair() { printf "repair\n" >> "$REC"; }
            nftban_cmd_update "$@"' _ "$@" 2>&1 </dev/null)"
    RC=$?
}
touched() { [[ -s "$REC" ]]; }

# refused <named argument> args...
refused() {
    local bad="$1"; shift; run "$@"
    if [[ $RC -eq 1 ]] && ! touched && grep -qF -- "'$bad'" <<< "$OUT" && grep -qF "No changes were made" <<< "$OUT" \
        && grep -qF "nftban rollback list" <<< "$OUT"; then ok "refused, nothing touched: update $*"
    else no "update $* (rc=$RC, touched: $(tr '\n' ' ' < "$REC"))"; fi
}
# lists args...
lists() {
    run "$@"
    if [[ $RC -eq 0 ]] && ! touched && grep -qF "nftban-1.0.0-20260101-000000" <<< "$OUT" \
        && grep -qF "nftban-2.0.0-20260201-000000" <<< "$OUT"; then ok "lists the backups, nothing touched: update $*"
    else no "update $* does not list (rc=$RC, touched: $(tr '\n' ' ' < "$REC"))"; fi
}

for a in list --list status; do lists rollback "$a"; done
for m in github git local; do lists "$m" rollback --list; done

refused --version rollback --version 1.17.0
refused 1.17.0 rollback 1.17.0
refused --dryrun rollback --dryrun
refused --json rollback --json
refused --force rollback --force
refused execute rollback execute
refused "" rollback ""
refused --bogus rollback list --bogus
refused 1.17.0 --rollback 1.17.0
for m in github git local; do refused --bogus "$m" rollback --bogus; done

# --dry-run is refused by the update command itself, before the rollback code.
run rollback --dry-run
[[ $RC -eq 1 ]] && ! touched && ok "refused, nothing touched: update rollback --dry-run" || no "rollback --dry-run (rc=$RC)"
run rollback --help
[[ $RC -eq 0 ]] && ! touched && grep -qF "/var/lib/nftban/update-backups/" <<< "$OUT" \
    && ok "help touches nothing and names the real backup directory" || no "rollback --help (rc=$RC)"

# Positive control: the bare command still restores the newest backup, so the recorder can see a restore.
run rollback
[[ $RC -eq 0 ]] && grep -q "^tar -xzf .*/nftban-2.0.0-20260201-000000.tar.gz -C /$" "$REC" \
    && ok "control: bare rollback restores the newest backup" || no "control: bare rollback (rc=$RC, touched: $(tr '\n' ' ' < "$REC"))"

block="$(sed -n '/^rollback:/,/^[a-z][a-z-]*:/p' "$ROOT/commands.registry.yml" | sed '$d')"
bad="$(grep -nE 'rollback --|supports_dry_run: true|has_json: true|^    --' <<< "$block")"
[[ -n "$block" && -z "$bad" ]] && ok "registry advises no unsupported rollback argument" || no "registry: $bad"
line="$(grep -E '^[[:space:]]*local rollback_cmds=' "$ROOT/install/bash-completion/nftban")"
[[ "$line" == *'"list help"' ]] && ok "completion offers list and help only" || no "completion: $line"

echo "RESULT: pass=$PASS fail=$FAIL"
[[ $FAIL -eq 0 ]]
