#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_auditor_acl_recheck_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="nftban_health_check_auditor_acls says AUTO-FIXED only when the ACL is present after the fix ran; otherwise it stays a warning and names the directories. getfacl and the fix are stand-ins; the check is the real function."
# meta:input="cli/lib/nftban/core/nftban_health_checks_core.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep,sed"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,grep,sed"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_auditor_acl_recheck_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="health-permissions"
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
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ - $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/bin"
CORE="$ROOT/cli/lib/nftban/core/nftban_health_checks_core.sh"
sed -n '/^nftban_health_check_auditor_acls() {/,/^}/p' "$CORE" > "$W/fn.sh"
grep -q 'AUTO-FIXED' "$W/fn.sh" || { no "function not found"; exit 1; }
sed -i -e "s#\"/etc/nftban\"#\"$W/etc\"#" -e "s#\"/var/lib/nftban\"#\"$W/lib\"#" -e 's/\$EUID -eq 0/0 -eq 0/' "$W/fn.sh"
mkdir -p "$W/etc" "$W/lib" "$W/log"
printf '#!/bin/bash\n[ ! -e "${!#}/.acl" ] || echo "group:nftban-auditor:--x"\n' > "$W/bin/getfacl"
printf '#!/bin/bash\necho nftban-auditor:x:990:\n' > "$W/bin/getent"; chmod +x "$W/bin/"*
check() { # <body of the fix function>
    rm -f "$W"/{etc,lib,log}/.acl
    # shellcheck disable=SC2097,SC2098  # W is set above; the prefix only exports the same value
    PATH="$W/bin:$PATH" NFTBAN_LOG_DIR="$W/log" W="$W" bash -uo pipefail -c '
        HEALTH_OK=0; HEALTH_WARNING=1; declare -A NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES; NFTBAN_HEALTH_WARNINGS=()
        . "$W/fn.sh"; [[ -z "$1" ]] || eval "nftban_health_fix_auditor_acls() { $1; }"
        nftban_health_check_auditor_acls 1; echo "rc=$? ${NFTBAN_HEALTH_ISSUES[auditor_acls]}"' _ "$1"
}
out=$(check 'touch "$W"/{etc,lib,log}/.acl')
[[ "$out" == rc=0*AUTO-FIXED* ]] && ok "all ACLs present afterwards: AUTO-FIXED" || no "fixed" "$out"
out=$(check 'touch "$W"/{etc,log}/.acl; return 0')
[[ "$out" == "rc=1 "*"NOT FIXED: auditor ACL still missing on $W/lib" && "$out" != *AUTO-FIXED* ]] && ok "one still missing although the fix returned 0: warning, named" || no "partial" "$out"
out=$(check '')
[[ "$out" == rc=1*"NOT FIXED"* ]] && ok "no fix function: warning" || no "no function" "$out"
grep -rq 'nftban_install_set_auditor_acls' "$ROOT/cli/lib/nftban/core" && no "a call to a function that does not exist is back" || ok "no call to nftban_install_set_auditor_acls"
echo "PASS=$PASS FAIL=$FAIL"; [[ $FAIL -eq 0 ]]
