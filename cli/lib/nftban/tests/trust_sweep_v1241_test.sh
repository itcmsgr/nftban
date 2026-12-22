#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 D22: the /var/lib/nftban sweep never re-owns trust/ or trust/cache/
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="trust_sweep_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 D22 class closure (owner GO option b): trust/ and trust/cache/ are root-written (nftban-core trust update, the root shell trust module) and were swept to nftban:nftban 0640 by the recursive /var/lib/nftban rule, so the service account owned the trusted-provider lists root turns into whitelist state. G: the REAL generated fhs-permissions.sh /var/lib/nftban lines (path rewritten to a sandbox) and P: the REAL perms_enforce_var_files, both with recording chown/chmod stubs: nothing under trust/ is chowned nftban:nftban or chmodded 0640, while an ordinary state file still is. E (root only): the REAL generated glob policy restores provider lists to root:root 0644 and caches to root:nftban 0640 in place. Sandbox only; documentation-range content only; no firewall change."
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
# meta:ta.id="trust_sweep_v1241_test"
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
T="$V/trust"
mk_tree() {
    rm -rf "$V"; mkdir -p "$T/cache" "$V/ordinary"
    echo "192.0.2.0/24" > "$T/cloudflare.txt"
    echo "192.0.2.0/24" > "$T/cache/cloudflare-ipv4.txt"
    echo "2001:db8::/32" > "$T/cache/cloudflare-ipv6.txt"
    echo "state" > "$V/ordinary/country.txt"
}
mkdir -p "$W/bin"
for c in chown chmod; do
    printf '#!/bin/bash\nop="$1"; shift\n[[ "$op" == -h ]] && { op="$1"; shift; }\nfor f in "$@"; do [[ "$f" == ./* ]] && f="$PWD/${f#./}"; echo "%s $op $f" >> "%s/log"; done\n' "$c" "$W" > "$W/bin/$c"
    chmod +x "$W/bin/$c"
done
check_log() { # check_log <label> [account]
    local L="$W/log" own="${2:-nftban}" bad cf="$V/ordinary/country.txt"
    bad=$(grep -E " ($own:$own|0640) .*/trust/" "$L" 2>/dev/null)
    [[ -z "$bad" ]] && ok "$1: nothing under trust/ swept to $own:$own / 0640" || no "$1: trust/ files swept" "$(head -n 3 <<<"$bad")"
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

echo "=== E. generated glob policy restores a former sweep's result (root only) ==="
POL=$(grep -E '^    for _nftban_fhs_p in "/var/lib/nftban/trust(/cache)?"/\*\.txt; do _nftban_fhs_exact file ' "$LIBDIR/setup/fhs-state-policy.sh")
if [[ $(grep -c . <<<"$POL") -ne 2 ]]; then
    no "expected 2 glob entries for trust/ and trust/cache/ in fhs-state-policy.sh" "found $(grep -c . <<<"$POL")"
elif [[ $EUID -ne 0 ]]; then
    echo "  - skipped: needs root to chown (precondition, not a verdict); entries present (checked above)"
    ok "glob entries for trust/*.txt (root:root 0644) and trust/cache/*.txt (root:nftban 0640) are generated"
elif ! getent passwd nftban >/dev/null; then
    echo "  - skipped: no nftban account on this host (precondition, not a verdict)"
else
    mk_tree; chmod 0755 "$W" "$W/var" "$W/var/lib" "$V"; chmod 0750 "$T" "$T/cache"
    files=("$T/cloudflare.txt" "$T/cache/cloudflare-ipv4.txt" "$T/cache/cloudflare-ipv6.txt")
    chown nftban:nftban "${files[@]}"; chmod 0640 "${files[@]}"
    ino=$(stat -c '%i' "$T/cloudflare.txt")
    bash -c 'source "$1"; eval "$2"' _ "$LIBDIR/setup/fhs-state-policy.sh" "${POL//\/var\/lib\/nftban/$V}"
    got=$(stat -c '%U:%G %a' "${files[@]}" | tr '\n' '|')
    [[ "$got" == "root:root 644|root:nftban 640|root:nftban 640|" ]] && ok "provider list root:root 0644, caches root:nftban 0640" || no "after the policy" "$got"
    [[ "$(stat -c '%i' "$T/cloudflare.txt")" == "$ino" ]] && ok "restored in place (same inode)" || no "inode changed"
fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
