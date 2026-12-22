#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 D22: the /var/lib/nftban sweep never re-owns generated/
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="generated_logrotate_sweep_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 D22 BUG-GENERATED-LOGROTATE-FILES-CHOWNED-NFTBAN-AFTER-UPGRADE-UNKNOWN-WRITER (VM 2026-12-22: after an upgrade the installer validate phase ran nftban permissions enforce, whose recursive /var/lib/nftban sweep made the root-written log-retention state record nftban:nftban 0640). G: the REAL generated fhs-permissions.sh /var/lib/nftban lines (path rewritten to a sandbox) and P: the REAL perms_enforce_var_files, both run with recording chown/chmod stubs: nothing under generated/ is chowned nftban:nftban or chmodded 0640, while an ordinary state file still is. E (root only): the REAL generated exact-entry policy restores a record and lock left nftban:nftban 0640 by the former sweep to root:root 0644 in place. Sandbox only; no firewall change."
# meta:input="cli/lib/nftban/setup/fhs-permissions.sh,cli/lib/nftban/setup/fhs-state-policy.sh,cli/lib/nftban/core/nftban_permissions.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,find,grep,sed,stat,awk"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,find,grep,sed,stat,awk"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (the E arm runs only as root)"
# meta:ta.id="generated_logrotate_sweep_v1241_test"
# meta:ta.owner="packaging"
# meta:ta.module="install-update-package"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
V="$W/var/lib/nftban"
G="$V/generated/logrotate"
mk_tree() {
    rm -rf "$V"; mkdir -p "$G" "$V/ordinary"
    echo '{"policy":"x"}' > "$G/nftban-effective.state.json"
    : > "$G/.nftban-logrotate.gen.lock"
    echo "state" > "$V/ordinary/country.txt"
}
mkdir -p "$W/bin"
for c in chown chmod; do
    printf '#!/bin/bash\nop="$1"; shift\n[[ "$op" == -h ]] && { op="$1"; shift; }\nfor f in "$@"; do [[ "$f" == ./* ]] && f="$PWD/${f#./}"; echo "%s $op $f" >> "%s/log"; done\n' "$c" "$W" > "$W/bin/$c"
    chmod +x "$W/bin/$c"
done
check_log() { # check_log <label> [account]
    local L="$W/log" own="${2:-nftban}" bad cf="$V/ordinary/country.txt"
    bad=$(grep -E " ($own:$own|0640) .*/generated/" "$L" 2>/dev/null)
    [[ -z "$bad" ]] && ok "$1: nothing under generated/ swept to $own:$own / 0640" || no "$1: generated/ files swept" "$(head -n 3 <<<"$bad")"
    if grep -qF "chown $own:$own $cf" "$L" && { grep -qF "chmod 0640 $cf" "$L" || [[ "$(stat -c '%a' "$cf")" == 640 ]]; }; then
        ok "$1: an ordinary state file is still swept to $own:$own 0640"
    else
        no "$1: ordinary state file not swept (the sweep did not run: the result above proves nothing)" "$(grep -F "$cf" "$L" | tr '\n' '|')"
    fi
}

echo "=== G. generated fhs-permissions.sh (the recursive /var/lib/nftban lines) ==="
mk_tree; rm -f "$W/log"
GEN=$(grep -E '^    find "/var/lib/nftban" -type f' "$LIBDIR/setup/fhs-permissions.sh")
if [[ $(grep -c . <<<"$GEN") -eq 2 ]]; then
    PATH="$W/bin:$PATH" bash -c "${GEN//\/var\/lib\/nftban/$V}"
    check_log G
else
    no "expected the 2 recursive /var/lib/nftban lines (chown, chmod)" "found $(grep -c . <<<"$GEN")"
fi

echo "=== P. perms_enforce_var_files (nftban permissions enforce) ==="
# Same account substitution as backup_ownership_sweep_v1240_test.sh: without an nftban account,
# find refuses `-user nftban` and the chown step never runs, which would prove nothing.
ACCT=nftban
if ! getent passwd nftban >/dev/null 2>&1 || ! getent group nftban >/dev/null 2>&1; then
    ACCT=daemon
    if ! getent passwd daemon >/dev/null 2>&1 || ! getent group daemon >/dev/null 2>&1; then
        echo "NOT_EXECUTED: neither the nftban nor the daemon account exists (precondition, not a verdict)"; exit 2
    fi
    echo "  - no nftban account on this host: the sweep's account is replaced by '$ACCT' for this arm"
fi
mk_tree; rm -f "$W/log"
PATH="$W/bin:$PATH" PERMS_VAR="$V" PERMS_LIB="$W/nolib" ACCT="$ACCT" bash -c '
    perms_say(){ :; }; perms_warn(){ :; }; perms_log_audit(){ :; }
    perms_run(){ "$@"; }
    perms_sweep(){ shift; local a=() x; for x in "$@"; do [[ "$x" == -- ]] || a+=("$x"); done; "${a[@]}"; }; perms_not_applied(){ :; }
    fn=$(awk "/^perms_enforce_var_files\\(\\)/{f=1} f{print} f&&/^\\}/{exit}" "$1")
    if [[ "$ACCT" != nftban ]]; then
        fn=${fn//nftban:nftban/$ACCT:$ACCT}; fn=${fn//-user nftban/-user $ACCT}; fn=${fn//-group nftban/-group $ACCT}
    fi
    eval "$fn"
    perms_enforce_var_files' _ "$LIBDIR/core/nftban_permissions.sh"
check_log P "$ACCT"

echo "=== E. generated exact-entry policy restores a former sweep's result (root only) ==="
POL=$(grep -E '^    _nftban_fhs_exact file root:root 0644 "/var/lib/nftban/generated/logrotate/' "$LIBDIR/setup/fhs-state-policy.sh")
if [[ $(grep -c . <<<"$POL") -ne 2 ]]; then
    no "expected 2 exact entries for generated/logrotate in fhs-state-policy.sh" "found $(grep -c . <<<"$POL")"
elif [[ $EUID -ne 0 ]]; then
    echo "  - skipped: needs root to chown (precondition, not a verdict); entries present (checked above)"
    ok "exact entries for the state record and the lock are generated (root:root 0644)"
elif ! getent passwd nftban >/dev/null; then
    echo "  - skipped: no nftban account on this host (precondition, not a verdict)"
else
    mk_tree; chmod 0755 "$W" "$W/var" "$W/var/lib" "$V" "$V/generated" "$G"
    chown nftban:nftban "$G/nftban-effective.state.json" "$G/.nftban-logrotate.gen.lock"
    chmod 0640 "$G/nftban-effective.state.json" "$G/.nftban-logrotate.gen.lock"
    ino=$(stat -c '%i' "$G/nftban-effective.state.json")
    bash -c 'source "$1"; eval "$2"' _ "$LIBDIR/setup/fhs-state-policy.sh" "${POL//\/var\/lib\/nftban/$V}"
    got=$(stat -c '%U:%G %a' "$G/nftban-effective.state.json" "$G/.nftban-logrotate.gen.lock" | tr '\n' '|')
    [[ "$got" == "root:root 644|root:root 644|" ]] && ok "record and lock restored to root:root 0644" || no "after the policy" "$got"
    [[ "$(stat -c '%i' "$G/nftban-effective.state.json")" == "$ino" ]] && ok "restored in place (same inode)" || no "inode changed"
fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
