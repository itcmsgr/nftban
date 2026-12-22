#!/usr/bin/env bash
# =============================================================================
# NFTBan Update Safety Lint (U1 + U2)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="lint_update_safety"
# meta:type="ci"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-04-03"
# meta:description="CI lint: the package postinst reports an installer (rebuild) failure as a failure and never falls back to a reload"
# meta:input="Optional: RPM postinst source and DEB postinst paths (self-test fixtures)"
# meta:output="PASS/FAIL lint result to stdout"
# meta:depends=""
# meta:inventory.files="scripts/lint-update-safety.sh"
# meta:inventory.binaries="grep sed"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
#
# Usage: lint-update-safety.sh [RPM_SOURCE DEB_POSTINST]
#   With no arguments the shipped files are checked:
#     packaging/build_nftban.sh (RPM %post heredoc) and packaging/deb/postinst.
#   scripts/ci/tests/lint-update-safety_test.sh passes fixture copies.
#
# The contract (v1.241 D10). Since v1.70 the postinst no longer rebuilds the
# firewall itself: the Go installer does (switchop.Rebuild), and a failed rebuild
# reaches the postinst only as the installer's exit status. The checks therefore
# anchor on that exit status. Until v1.241 they anchored on "rebuild failed"
# strings and an NFTBAN_INSTALL_FAILED=1 assignment that no postinst contains any
# more, so both gates matched nothing and passed without checking anything.
#
#   U2a  every installer call captures its exit status:
#          INSTALLER_EXIT=0 on the line before, "|| INSTALLER_EXIT=$?" on the call
#   U2b  every "— COMMITTED" banner is in the "if [ $INSTALLER_EXIT -eq 0 ]" branch
#   U2c  the outcome case treats exactly 0|1|14 as activated and its "*)" branch
#        prints "FIREWALL NOT ACTIVATED"
#   U1   between the installer call and the end of that case there is no fallback
#        "systemctl reload/restart/start nftables" and no "nft -f"
#   Each anchor must be found: a missing file or a missing anchor is a FAIL.
#
# The package exit status after an installer failure is NOT checked here: it is
# 0 except for FAILED_CONFIG_INVALID, and stays an open GA requirement (see the
# v1.235 comment at the outcome case in both postinsts).
#
# Exit codes:
#   0  All checks passed
#   1  One or more violations found
# =============================================================================

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

RPM_POSTINST="${1:-${REPO_ROOT}/packaging/build_nftban.sh}"
DEB_POSTINST="${2:-${REPO_ROOT}/packaging/deb/postinst}"

# The RPM %post lives in an unquoted heredoc in build_nftban.sh, where "$" is
# written "\$". D matches both spellings.
D='\\?\$'

u1_violations=0
u2_violations=0

violation() { # gate file line message
    echo "::error file=${2},line=${3}::${1} VIOLATION: ${4}"
    if [[ "$1" == U1 ]]; then
        u1_violations=$((u1_violations + 1))
    else
        u2_violations=$((u2_violations + 1))
    fi
}

# first_line_after FILE START ERE -> first line number > START matching ERE (empty if none)
first_line_after() {
    local n
    n=$(sed -n "$(($2 + 1)),\$p" "$1" | grep -nE -m1 "$3" | cut -d: -f1 || true)
    [[ -n "$n" ]] && echo $((n + $2))
    return 0
}

check_postinst() { # file
    local file=$1
    if [[ ! -f "$file" ]]; then
        violation U2 "$file" 0 "postinst source not found; nothing was checked"
        return 0
    fi

    # ---- U2a: installer exit captured --------------------------------------
    local calls call_line prev first_call=""
    calls=$(grep -nE 'NFTBAN_INSTALLER"? --(deb|rpm)( |$)' "$file" | cut -d: -f1 || true)
    if [[ -z "$calls" ]]; then
        violation U2 "$file" 0 "no installer call (\"\$NFTBAN_INSTALLER\" --deb|--rpm) found"
        return 0
    fi
    for call_line in $calls; do
        [[ -z "$first_call" ]] && first_call=$call_line
        if ! sed -n "${call_line}p" "$file" | grep -qE "\|\| INSTALLER_EXIT=${D}\?"; then
            violation U2 "$file" "$call_line" "installer call does not capture its exit (|| INSTALLER_EXIT=\$?)"
        fi
        prev=$(sed -n "$((call_line - 1))p" "$file")
        if ! grep -qE '^[[:space:]]*INSTALLER_EXIT=0[[:space:]]*$' <<< "$prev"; then
            violation U2 "$file" "$call_line" "INSTALLER_EXIT=0 is not set on the line before the installer call"
        fi
    done

    # ---- U2c: outcome case ---------------------------------------------------
    local case_line esac_line region
    case_line=$(first_line_after "$file" "$first_call" "case \"${D}INSTALLER_EXIT\" in")
    if [[ -z "$case_line" ]]; then
        violation U2 "$file" "$first_call" "no 'case \"\$INSTALLER_EXIT\" in' after the installer call"
        return 0
    fi
    esac_line=$(first_line_after "$file" "$case_line" '^[[:space:]]*esac([[:space:]]|$)')
    if [[ -z "$esac_line" ]]; then
        violation U2 "$file" "$case_line" "the INSTALLER_EXIT case has no esac"
        return 0
    fi
    region=$(sed -n "${case_line},${esac_line}p" "$file")
    if ! grep -qE '^[[:space:]]*0\|1\|14\)[[:space:]]*;;' <<< "$region"; then
        violation U2 "$file" "$case_line" "the activated outcomes must be exactly '0|1|14) ;;' (any other exit is a failure)"
    fi
    if ! grep -qE '^[[:space:]]*\*\)' <<< "$region" || ! grep -q 'FIREWALL NOT ACTIVATED' <<< "$region"; then
        violation U2 "$file" "$case_line" "the '*)' branch must print 'FIREWALL NOT ACTIVATED'"
    fi

    # ---- U2b: COMMITTED only on exit 0 ---------------------------------------
    local committed c branch
    committed=$(sed -n "${first_call},${case_line}p" "$file" | grep -n -- '— COMMITTED' | cut -d: -f1 || true)
    if [[ -z "$committed" ]]; then
        violation U2 "$file" "$first_call" "no '— COMMITTED' banner between the installer call and the outcome case"
    fi
    for c in $committed; do
        c=$((c + first_call - 1))
        branch=$(sed -n "${first_call},${c}p" "$file" |
            grep -E "^[[:space:]]*(if|elif|else)([[:space:]]|$)" | tail -1 || true)
        if ! grep -qE "^[[:space:]]*if \[ \"?${D}INSTALLER_EXIT\"? -eq 0 \]" <<< "$branch"; then
            violation U2 "$file" "$c" "'— COMMITTED' is printed outside the 'if [ \$INSTALLER_EXIT -eq 0 ]' branch"
        fi
    done

    # ---- U1: no fallback reload between the call and the end of the case -------
    local hits h
    hits=$(sed -n "${first_call},${esac_line}p" "$file" |
        grep -nE 'systemctl[[:space:]]+(reload|restart|start)[[:space:]]+nftables|(^|[[:space:];&|])nft[[:space:]]+-f' |
        grep -vE '^[0-9]+:[[:space:]]*#' | cut -d: -f1 || true)
    for h in $hits; do
        violation U1 "$file" "$((h + first_call - 1))" "fallback reload after the installer: the kernel keeps the old ruleset while the package reports the new version"
    done
}

echo "=== U1/U2: postinst installer-outcome contract ==="
check_postinst "$RPM_POSTINST"
check_postinst "$DEB_POSTINST"

if [[ $u1_violations -gt 0 ]]; then
    echo "FAIL: $u1_violations U1 violation(s): no fallback reload after an installer failure"
else
    echo "PASS: U1 no fallback reload after the installer call"
fi
if [[ $u2_violations -gt 0 ]]; then
    echo "FAIL: $u2_violations U2 violation(s): an installer failure must be reported as a failure"
else
    echo "PASS: U2 installer exit captured; COMMITTED only on 0; 0|1|14 activated, all else FIREWALL NOT ACTIVATED"
fi

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
failures=$((u1_violations + u2_violations))
if [[ $failures -gt 0 ]]; then
    echo "FAIL: $failures update safety violation(s) found"
    exit 1
fi
echo "PASS: All update safety checks passed (U1 + U2)"
exit 0
