#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - result of the fresh-install guard: EXECUTED or NOT TESTED
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="fresh-install-guard-result"
# meta:type="ci-script"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="CI-FRESH-INSTALL-SKIP-REPORTS-SUCCESS-001. ci-fresh-install-namespace-guard.yml was green when the package could not be downloaded. platform: turns the outcomes of the download and guard steps into 'EXECUTED - PASS', 'EXECUTED - FAIL' or 'NOT TESTED' and fails for NOT TESTED. summary: one line per platform of the workflow matrix; a platform without a result is NOT TESTED; exit 0 only when every platform is EXECUTED - PASS."
# meta:inventory.files=".github/workflows/ci-fresh-install-namespace-guard.yml"
# meta:inventory.binaries="bash,sed,jq"
# meta:inventory.env_vars="DISTRO,ARTIFACT,UPSTREAM_RUN,DOWNLOAD,GUARD,RESULTS,GITHUB_OUTPUT,GITHUB_STEP_SUMMARY"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORKFLOW="$ROOT/.github/workflows/ci-fresh-install-namespace-guard.yml"
OUT="${GITHUB_OUTPUT:-/dev/null}"; PAGE="${GITHUB_STEP_SUMMARY:-/dev/null}"
RUN="upstream run ${UPSTREAM_RUN:-unknown}"

case "${1:-}" in
    platform)
        if [[ "$DOWNLOAD" != success ]]; then r="NOT TESTED"; why="the package was not available"
        elif [[ "$GUARD" == success ]]; then r="EXECUTED - PASS"; why="installed, all 4 assertions passed"
        elif [[ "$GUARD" == failure ]]; then r="EXECUTED - FAIL"; why="exit 1 setup, 2 service inactive, 3 NAMESPACE, 4 cache directory absent, 5 failed units"
        else r="NOT TESTED"; why="the guard step did not run (outcome: ${GUARD:-none})"; fi
        echo "${DISTRO//./}=$r" >> "$OUT"
        echo "$DISTRO: $r ($why; artifact $ARTIFACT, $RUN)" | tee -a "$PAGE"
        [[ "$r" != "NOT TESTED" ]] || { echo "::error title=NOT TESTED::$DISTRO: no installation was tested, $why"; exit 1; }
        ;;
    summary)
        mapfile -t platforms < <(sed -n 's/^ *- distro: *//p' "$WORKFLOW")
        (( ${#platforms[@]} > 0 )) || { echo "::error::no platform found in $WORKFLOW"; exit 1; }
        pass=0
        { echo "| Platform | Result ($RUN) |"; echo "|---|---|"; } | tee -a "$PAGE"
        for p in "${platforms[@]}"; do
            r="$(jq -r --arg k "${p//./}" '.[$k] // "" | if . == "" then "NOT TESTED" else . end' <<< "${RESULTS:-null}")"
            [[ "$r" == "EXECUTED - PASS" ]] && pass=$((pass + 1))
            echo "| $p | $r |" | tee -a "$PAGE"
        done
        echo "${pass} of ${#platforms[@]} platforms: installation executed and passed" | tee -a "$PAGE"
        (( pass == ${#platforms[@]} )) || { echo "::error title=NOT PROVEN::a platform failed or was not tested, see the table"; exit 1; }
        ;;
    *) echo "usage: $0 platform|summary" >&2; exit 2 ;;
esac
