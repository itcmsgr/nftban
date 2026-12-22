#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 D23: /var/lib/nftban/pro is root's; upgrade, repair and reboot keep it so
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="pro_state_class_b_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 D23 (owner GO 2026-12-22): PRO state root sends or relies on (inventory.json, inventory.sha256, last_submit.json, the legacy opt-out status.json) lives in the root-only /var/lib/nftban/pro. Before, the recursive /var/lib/nftban sweep made every file there nftban:nftban 0640 on install, upgrade and `permissions enforce`, and the inventory run chowned the directory to nftban:nftban (lib/nftban_pro.sh:252). G: the REAL generated fhs-permissions.sh recursive lines and P: the REAL perms_enforce_var_files (upgrade / repair simulation), run with recording chown/chmod on a sandbox tree: nothing under pro/ is swept, an ordinary state file still is. E (root): the REAL generated exact-entry policy restores files left nftban-owned by the former sweep to root:root 0644 in place. T (reboot simulation): the generated tmpfiles lines keep pro/ root:nftban 0750 and pro/license nftban:nftban 0750 (d and z). W (root): the REAL inventory run writes root:root 0644 files through the atomic writer, never chowns the directory, replaces a file left nftban-owned and does not follow a planted symlink; it refuses a directory that is not root-only. N: a non-root caller cannot write PRO state. Set PSB_SUBJECT_ROOT to an older tree: G, P, T and W must FAIL there. Sandbox only; no firewall change."
# meta:input="cli/lib/nftban/setup/fhs-permissions.sh,cli/lib/nftban/setup/fhs-state-policy.sh,cli/lib/nftban/core/nftban_permissions.sh,cli/lib/nftban/lib/nftban_pro.sh,cli/lib/nftban/cli/cmd_pro.sh,install/systemd/tmpfiles.d/nftban.conf (repo, read-only); temp dir"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,find,grep,stat,awk,sha256sum"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,find,grep,stat,awk,sha256sum"
# meta:inventory.env_vars="PSB_SUBJECT_ROOT,PSB_REPO_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (the E and W arms run only as root)"
# meta:ta.id="pro_state_class_b_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="pro"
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
LIBDIR="${PSB_SUBJECT_ROOT:-$(cd "$HERE/.." && pwd)}"
REPO="${PSB_REPO_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
PASS=0; FAIL=0; SKIP=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }; sk(){ SKIP=$((SKIP+1)); echo "  [SKIP] $1"; }
ROOT=false; [[ $EUID -eq 0 ]] && ROOT=true
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
chmod 755 "$W"
V="$W/var/lib/nftban"
mk_tree() {
    rm -rf "$V"; mkdir -p "$V/pro/license" "$V/geoip"
    for f in inventory.json inventory.sha256 last_submit.json status.json; do echo x > "$V/pro/$f"; done
    echo '{"status":"active"}' > "$V/pro/license/license.json"
    echo "state" > "$V/geoip/country.txt"
}
mkdir -p "$W/bin"
for c in chown chmod; do
    printf '#!/bin/bash\nop="$1"; shift\n[[ "$op" == -h ]] && { op="$1"; shift; }\nfor f in "$@"; do echo "%s $op $f" >> "%s/log"; done\n' "$c" "$W" > "$W/bin/$c"
    chmod +x "$W/bin/$c"
done
check_log() { # check_log <label> [account]
    local L="$W/log" own="${2:-nftban}" bad cf="$V/geoip/country.txt"
    bad=$(grep -E " ($own:$own|0640) .*/pro/" "$L" 2>/dev/null)
    [[ -z "$bad" ]] && ok "$1: nothing under pro/ swept to $own:$own / 0640" || no "$1: pro/ files swept" "$(head -n 3 <<<"$bad" | tr '\n' '|')"
    if grep -qF "chown $own:$own $cf" "$L"; then
        ok "$1: an ordinary state file is still swept (the sweep ran)"
    else
        no "$1: ordinary state file not swept (the sweep did not run: the result above proves nothing)"
    fi
}

echo "=== G. generated fhs-permissions.sh (install / upgrade) ==="
mk_tree; rm -f "$W/log"
GEN=$(grep -E '^    find "/var/lib/nftban" -type f' "$LIBDIR/setup/fhs-permissions.sh")
if [[ $(grep -c . <<<"$GEN") -eq 2 ]]; then
    PATH="$W/bin:$PATH" bash -c "${GEN//\/var\/lib\/nftban/$V}"
    check_log G
else
    no "expected the 2 recursive /var/lib/nftban lines" "found $(grep -c . <<<"$GEN")"
fi

echo "=== P. perms_enforce_var_files (nftban permissions enforce / repair) ==="
ACCT=nftban
if ! getent passwd nftban >/dev/null 2>&1 || ! getent group nftban >/dev/null 2>&1; then
    ACCT=daemon
    getent passwd daemon >/dev/null 2>&1 && getent group daemon >/dev/null 2>&1 \
        || { echo "NOT_EXECUTED: neither the nftban nor the daemon account exists (precondition, not a verdict)"; exit 2; }
    echo "  - no nftban account on this host: the sweep's account is replaced by '$ACCT' for this arm"
fi
mk_tree; rm -f "$W/log"
PATH="$W/bin:$PATH" PERMS_VAR="$V" PERMS_LIB="$W/nolib" ACCT="$ACCT" bash -c '
    perms_say(){ :; }; perms_warn(){ :; }; perms_log_audit(){ :; }
    perms_run(){ "$@"; }
    fn=$(awk "/^perms_enforce_var_files\\(\\)/{f=1} f{print} f&&/^\\}/{exit}" "$1")
    if [[ "$ACCT" != nftban ]]; then
        fn=${fn//nftban:nftban/$ACCT:$ACCT}; fn=${fn//-user nftban/-user $ACCT}; fn=${fn//-group nftban/-group $ACCT}
    fi
    eval "$fn"
    perms_enforce_var_files' _ "$LIBDIR/core/nftban_permissions.sh"
check_log P "$ACCT"

echo "=== E. generated exact-entry policy restores pro/ files in place (root) ==="
POL=$(grep -E '^    _nftban_fhs_exact file root:root 0644 "/var/lib/nftban/pro/' "$LIBDIR/setup/fhs-state-policy.sh")
if [[ $(grep -c . <<<"$POL") -eq 4 ]]; then
    ok "E: the policy restores 4 pro/ entries to root:root 0644"
else
    no "E: expected 4 pro/ exact entries in the policy" "found $(grep -c . <<<"$POL")"
fi
if [[ $ROOT == true ]] && getent passwd nobody >/dev/null; then
    mk_tree; chown root:root "$V" "$V/pro"; chmod 0750 "$V/pro"
    chown nobody "$V/pro/inventory.json" "$V/pro/last_submit.json"; chmod 0640 "$V/pro/inventory.json"
    bash -c 'source "$1"; eval "$2"' _ "$LIBDIR/setup/fhs-state-policy.sh" "${POL//\/var\/lib\/nftban/$V}" >/dev/null 2>&1
    st="$(stat -c '%U:%G %a' "$V/pro/inventory.json") $(stat -c '%U:%G %a' "$V/pro/last_submit.json")"
    [[ "$st" == "root:root 644 root:root 644" ]] && ok "E: files left nftban-owned are restored to root:root 0644" || no "E: after policy: $st"
elif [[ $ROOT != true ]]; then
    sk "E restore needs root"
fi

echo "=== T. reboot simulation: generated tmpfiles lines ==="
TF="$REPO/install/systemd/tmpfiles.d/nftban.conf"
want="d /var/lib/nftban/pro 0750 root nftban -
z /var/lib/nftban/pro 0750 root nftban -
d /var/lib/nftban/pro/license 0750 nftban nftban -
z /var/lib/nftban/pro/license 0750 nftban nftban -"
got=$(grep -E '^[dz] /var/lib/nftban/pro(/license)? ' "$TF" | sort)
[[ "$got" == "$(sort <<<"$want")" ]] && ok "T: tmpfiles keep pro/ root:nftban 0750 and pro/license nftban:nftban 0750" \
    || no "T: tmpfiles lines" "$(tr '\n' '|' <<<"$got")"

echo "=== W. the inventory run writes root-only state (root) ==="
run_inv() { # run_inv <pro dir>
    env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" HOME="$W" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIBDIR" \
        NFTBAN_PRO_DATA_DIR="$1" NFTBAN_PRO_TOKEN_FILE="$W/etc/pro.token" NFTBAN_PRO_SERVER_ID_FILE="$W/etc/server_id" \
        NFTBAN_RUN_DIR="$W/run" bash -c 'source "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1
            source "$NFTBAN_LIB_DIR/cli/cmd_pro.sh" >/dev/null 2>&1; set +e +o pipefail
            nftban_pro_consent_given() { return 0; }; nftban_pro_is_enabled() { return 1; }
            nftban_pro_cmd_inventory_run; echo "rc=$?"' 2>&1
}
mkdir -p "$W/etc" "$W/run"; printf 'f2f2f2f2f2f2f2f2-5e5e5e5e\n' > "$W/etc/server_id"
if [[ $ROOT == true ]] && getent passwd nobody >/dev/null; then
    P="$W/w/pro"; rm -rf "$W/w"; mkdir -p "$P"; chmod 0750 "$P"; chown root:root "$W/w" "$P"
    echo old > "$P/inventory.json"; chown nobody "$P/inventory.json"
    echo victim > "$W/victim"; ln -s ../../victim "$P/inventory.sha256"
    out=$(run_inv "$P")
    st="$(stat -c '%U:%G %a' "$P/inventory.json") $(stat -c '%U:%G %a' "$P/inventory.sha256") $(stat -c '%U:%G %a' "$P")"
    if grep -qx "rc=0" <<<"$out" && [[ "$st" == "root:root 644 root:root 644 root:root 750" && ! -L "$P/inventory.sha256" ]] \
       && [[ "$(cat "$W/victim")" == victim ]] && [[ -z "$(find "$P" -name '*.tmp*')" ]]; then
        ok "W: root:root 0644 files, directory not chowned, nftban-owned file replaced, symlink not followed, no temp left"
    else
        no "W: $(tr '\n' '|' <<<"$out") st=$st victim=$(cat "$W/victim")"
    fi
    P2="$W/w2/pro"; rm -rf "$W/w2"; mkdir -p "$P2"; chown nobody "$P2"
    out=$(run_inv "$P2")
    [[ ! -e "$P2/inventory.json" ]] && grep -q "not a root-only directory" <<<"$out" \
        && ok "W: a directory owned by the service account is refused; nothing written" || no "W refuse: $(tr '\n' '|' <<<"$out")"
else
    sk "W needs root"
fi

echo "=== N. a non-root caller cannot write PRO state ==="
if [[ $ROOT == true ]]; then
    out=$(runuser -u nobody -- bash -c 'source "$1" >/dev/null 2>&1; set +e; echo x | _nftban_pro_root_write /tmp/f2-pro-n-never; echo "rc=$?"' _ "$LIBDIR/lib/nftban_pro.sh" 2>&1)
else
    out=$(bash -c 'source "$1" >/dev/null 2>&1; set +e; echo x | _nftban_pro_root_write "$2/never"; echo "rc=$?"' _ "$LIBDIR/lib/nftban_pro.sh" "$W" 2>&1)
fi
grep -qx "rc=1" <<<"$out" && grep -q "requires root" <<<"$out" && ok "N: refused for a non-root caller" || no "N: $(tr '\n' '|' <<<"$out")"

echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[[ $FAIL -eq 0 ]]
