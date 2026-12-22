#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: nftban update refuses arguments it does not use
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_unexpected_args_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="An unknown argument must not start an update: 'update github --dryrun' (a typing error) used to run a real one. Runs the REAL nftban_cmd_update dispatcher with recorders in place of the update, rollback and repair workers: unsupported options and extra words exit 1, name the argument, say that nothing was changed and reach no worker; the documented forms still reach it with the same values. No traffic, no package change."
# meta:input="cmd_update.sh (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,mktemp"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update.sh"
# meta:inventory.binaries="bash,mktemp"
# meta:inventory.env_vars="NFTBAN_TEST_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_unexpected_args_v1241_test"
# meta:ta.owner="cli"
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
[[ -r "$LIB/cli/cmd_update.sh" ]] || { echo "NOT_EXECUTED: cmd_update.sh missing" >&2; exit 2; }
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1"; }
T="$(mktemp -d)" || exit 2
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/etc" "$T/data" "$T/log" "$T/run" "$T/cache"

run() { # args... : the real dispatcher; every worker only writes its name and arguments
    : > "$T/rec"
    OUT="$(REC="$T/rec" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_DATA_DIR="$T/data" NFTBAN_LOG_DIR="$T/log" \
        NFTBAN_RUN_DIR="$T/run" NFTBAN_CACHE_DIR="$T/cache" NFTBAN_NO_BANNER=1 NFTBAN_BANNER_MODE=none bash -c '
        source "$NFTBAN_LIB_DIR/cli/cmd_update.sh" >/dev/null 2>&1
        rec() { printf "%s\n" "$*" >> "$REC"; }
        _cmd_update_main() { rec "main [$1] [$2] force=${_NFTBAN_UPDATE_FORCE:-0}"; }
        _cmd_update_repair() { rec repair; }
        _cmd_update_recommit() { rec recommit; }
        _do_rollback() { rec "rollback $*"; }
        _list_backups() { rec list; }
        _cmd_update_help() { rec help; }
        _update_banner() { :; }
        nftban_cmd_update "$@" || exit $?' _ "$@" 2>&1)"
    RC=$?
    REC="$(cat "$T/rec")"
}
refused() { # <argument named in the message> args...
    local want="$1"; shift
    run "$@"
    if [[ $RC -eq 1 && -z "$REC" && "$OUT" == *"'$want'"* && "$OUT" == *"No changes were made."* ]]; then ok "refused: update $*"
    else no "update $* (rc=$RC, worker='$REC')"; fi
}
reaches() { # <worker line> args...
    local want="$1"; shift
    run "$@"
    if [[ $RC -eq 0 && "$REC" == "$want" ]]; then ok "accepted: update $*"; else no "update $* (rc=$RC, worker='$REC', want '$want')"; fi
}

for s in github git local; do
    refused --dryrun "$s" --dryrun
    refused --check "$s" --check
    refused -n "$s" value -n
    refused extra "$s" value extra
done
refused --skip-checksum git --skip-checksum
refused --dryrun repair --dryrun
refused --check force --check
refused now recommit now

reaches "main [github] [] force=0" github
reaches "main [github] [1.241.0] force=0" github 1.241.0
reaches "main [github] [1.241.0] force=1" github --force 1.241.0
reaches "main [github] [] force=1" github --skip-checksum -f
reaches "main [github] [] force=0" github --json
reaches "main [git] [develop] force=0" git develop
reaches "main [local] [/srv/nftban] force=1" local /srv/nftban force
reaches repair repair
reaches repair github repair
reaches recommit recommit
reaches list git list
reaches "rollback list" github rollback list
reaches help github --help
reaches help local help
reaches "main [auto] [] force=1" force

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
