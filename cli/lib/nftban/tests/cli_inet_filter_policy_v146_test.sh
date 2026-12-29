#!/usr/bin/env bash
# =============================================================================
# NFTBan - CVE-2025-NFTBAN-001 inet-filter classify-then-act test (v1.146 Phase-D)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="cli_inet_filter_policy_v146_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-06-03"
# meta:description="v1.146 Phase-D — asserts the shared CVE-2025-NFTBAN-001 inet-filter classifier and the deliberate DEB/RPM divergence in the terminal 'refuse' action. (1) Functional: the classifier (extracted from packaging/deb/postinst sentinels) returns NONE when no inet filter exists, EMPTY for the empty default distro skeleton, POPULATED when operator rules are present and OVERRIDE with the opt-in, and never issues `nft delete` (v1.242: the installer decides after its check for other firewalls) — exercised via a PATH-shadow nft stub. (2) DEB postinst refuses a populated fresh install with `exit 1`; RPM %post (packaging/build_nftban.sh) carries the verbatim skip-activation runbook message. (3) Both files define the classifier. Hermetic — PATH-shadow nft stub, no real nft, no daemon, no host mutation."
# meta:input="packaging/deb/postinst, packaging/build_nftban.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,grep"
# meta:inventory.files="packaging/deb/postinst,packaging/build_nftban.sh"
# meta:inventory.binaries="bash,awk,grep"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="cli_inet_filter_policy_v146_test"
# meta:ta.owner="packaging"
# meta:ta.module="inet-filter"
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

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$SCRIPT_DIR/../../../.." && pwd)

PASS=0; FAIL=0; FAILED=()
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s (%s)\n' "$1" "$2"; FAIL=$((FAIL+1)); FAILED+=("$1"); }

POSTINST="$REPO/packaging/deb/postinst"
BUILD="$REPO/packaging/build_nftban.sh"
for f in "$POSTINST" "$BUILD"; do
    [[ -f "$f" ]] || { echo "FAIL: missing $f"; exit 1; }
done

REQUIRED_MSG='nftban installed but firewall activation was skipped because an operator-owned inet filter table exists. Remove or migrate the conflicting table, then run: nftban-installer --repair'

TMPD=$(mktemp -d)
trap 'rm -rf "$TMPD"' EXIT

# --- Extract the classifier from postinst sentinels and source it ----------
FN="$TMPD/classify.sh"
awk '/# >>> NFTBAN_INETFILTER_FN_BEGIN >>>/{f=1;next} /# <<< NFTBAN_INETFILTER_FN_END <<</{f=0} f' "$POSTINST" > "$FN"
if [[ -s "$FN" ]] && grep -q '_nftban_classify_inet_filter' "$FN"; then
    ok "T0 extracted _nftban_classify_inet_filter from postinst sentinels"
else
    no "T0 extracted _nftban_classify_inet_filter from postinst sentinels" "extract empty"
fi

# --- PATH-shadow nft stub --------------------------------------------------
BIN="$TMPD/bin"; mkdir -p "$BIN"
cat > "$BIN/nft" <<'STUB'
#!/bin/sh
# Fixture-driven nft stub. NFT_FIXTURE: none|empty|populated.
# Records `delete` calls to NFT_DELETE_MARKER.
op="$1 $2 $3 $4"
case "$op" in
    "list table inet filter")
        case "${NFT_FIXTURE:-none}" in
            none) exit 1 ;;
            empty)
                printf '%s\n' 'table inet filter {' \
                    '	chain input {' \
                    '		type filter hook input priority 0; policy accept;' \
                    '	}' \
                    '	chain forward {' \
                    '		type filter hook forward priority 0; policy accept;' \
                    '	}' \
                    '}'
                exit 0 ;;
            populated)
                printf '%s\n' 'table inet filter {' \
                    '	chain input {' \
                    '		type filter hook input priority 0; policy drop;' \
                    '		tcp dport 22 accept' \
                    '		ct state established,related accept' \
                    '	}' \
                    '}'
                exit 0 ;;
        esac ;;
    "delete table inet filter")
        echo deleted >> "${NFT_DELETE_MARKER:-/dev/null}"; exit 0 ;;
esac
exit 0
STUB
chmod +x "$BIN/nft"

# shellcheck source=/dev/null
. "$FN"

run_classify() { # fixture -> echoes verdict; resets delete marker; override OFF
    NFT_DELETE_MARKER="$TMPD/deleted"; : > "$NFT_DELETE_MARKER"
    export NFT_DELETE_MARKER NFT_FIXTURE="$1" NFTBAN_ALLOW_REMOVE_INET_FILTER=0
    PATH="$BIN:$PATH" _nftban_classify_inet_filter
}

run_classify_override() { # fixture -> echoes verdict with override ON
    NFT_DELETE_MARKER="$TMPD/deleted"; : > "$NFT_DELETE_MARKER"
    export NFT_DELETE_MARKER NFT_FIXTURE="$1" NFTBAN_ALLOW_REMOVE_INET_FILTER=1
    PATH="$BIN:$PATH" _nftban_classify_inet_filter
}

# --- T-F: functional classification ----------------------------------------
v=$(run_classify none)
[[ "$v" == "NONE" ]] && ok "T-F1 no inet filter -> NONE" || no "T-F1 no inet filter -> NONE" "got '$v'"

v=$(run_classify empty)
if [[ "$v" == "EMPTY" ]]; then ok "T-F2 empty skeleton -> EMPTY"; else no "T-F2 empty skeleton -> EMPTY" "got '$v'"; fi
# v1.242 (owner 2026-12-29): the package script deletes no table; the installer decides after its
# check for other firewalls.
if [[ ! -s "$TMPD/deleted" ]]; then ok "T-F3 empty skeleton NOT deleted by the package script"; else no "T-F3 empty skeleton NOT deleted by the package script" "delete was recorded"; fi

v=$(run_classify populated)
if [[ "$v" == "POPULATED" ]]; then ok "T-F4 populated table -> POPULATED"; else no "T-F4 populated table -> POPULATED" "got '$v'"; fi
if [[ ! -s "$TMPD/deleted" ]]; then ok "T-F5 populated table NOT deleted (operator content preserved)"; else no "T-F5 populated table NOT deleted" "delete was recorded"; fi

# explicit opt-in override: NFTBAN_ALLOW_REMOVE_INET_FILTER=1
v=$(run_classify_override populated)
if [[ "$v" == "OVERRIDE" ]]; then ok "T-F6 populated + override -> OVERRIDE"; else no "T-F6 populated + override -> OVERRIDE" "got '$v'"; fi
if [[ ! -s "$TMPD/deleted" ]]; then ok "T-F7 override: still nothing deleted by the package script"; else no "T-F7 override: nothing deleted by the package script" "delete was recorded"; fi
v=$(run_classify_override empty)
if [[ "$v" == "EMPTY" ]]; then ok "T-F8 empty skeleton -> EMPTY even with override (not mislabelled)"; else no "T-F8 empty skeleton -> EMPTY with override" "got '$v'"; fi
if ! grep -qE '^ *nft +delete +table +inet +filter' "$POSTINST" "$BUILD"; then ok "T-F9 no table delete left in the DEB and RPM scripts"; else no "T-F9 no table delete left in the DEB and RPM scripts" "found one"; fi

# --- T-D: DEB refuse semantics ---------------------------------------------
if grep -q 'will NOT delete operator-owned' "$POSTINST" && grep -qE '^\s*exit 1' "$POSTINST"; then
    ok "T-D1 postinst refuses populated fresh install (exit 1, no delete)"
else
    no "T-D1 postinst refuses populated fresh install" "missing refuse path"
fi
if grep -q '_nftban_classify_inet_filter' "$POSTINST"; then
    ok "T-D2 postinst defines + uses the classifier"
else
    no "T-D2 postinst defines + uses the classifier" "missing"
fi

# --- T-R: RPM skip-activation semantics ------------------------------------
if grep -Fq "$REQUIRED_MSG" "$BUILD"; then
    ok "T-R1 build_nftban.sh %post carries the verbatim skip-activation runbook"
else
    no "T-R1 build_nftban.sh %post carries the verbatim skip-activation runbook" "message missing/altered"
fi
if grep -q '_nftban_classify_inet_filter' "$BUILD"; then
    ok "T-R2 build_nftban.sh defines the classifier (RPM previously had none)"
else
    no "T-R2 build_nftban.sh defines the classifier" "missing"
fi

# --- T-O: explicit operator override present + deterministic (both PMs) -----
for f in "$POSTINST" "$BUILD"; do
    base=$(basename "$f")
    if grep -q 'NFTBAN_ALLOW_REMOVE_INET_FILTER' "$f"; then
        ok "T-O override env var honoured in $base"
    else
        no "T-O override env var honoured in $base" "missing"
    fi
done
# no interactive PROMPT in either scriptlet (automation-safe). The -p flag is
# the interactive-prompt signature; `while read -r` file-iteration is fine.
if ! grep -qE 'read +-[a-z]*p' "$POSTINST" "$BUILD"; then
    ok "T-O no interactive 'read -p' prompt in postinst/%post (automation-safe)"
else
    no "T-O no interactive 'read -p' prompt in postinst/%post" "found a prompt"
fi

echo
echo "=== RESULT: $PASS passed, $FAIL failed ==="
if [[ $FAIL -gt 0 ]]; then
    printf 'FAILED: %s\n' "${FAILED[@]}"
    exit 1
fi
exit 0
