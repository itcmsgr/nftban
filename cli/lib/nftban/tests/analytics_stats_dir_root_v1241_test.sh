#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 FS-NOFOLLOW (D13 B): analytics/, stats/ and stats/history are root's; never swept
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="analytics_stats_dir_root_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 FS-NOFOLLOW-001 group S4 Go JSON writers (D13 B, owner GO 2026-12-22). /var/lib/nftban/analytics (nftban-core, root), /var/lib/nftban/stats and stats/history (nftband stats collector, root), and stats/profiles, recorder/, suricata/, suricata/cache, panels/ (nftband, nftban-core, root) and exports/ (nftban stats export, nftban-core metrics export, root) were nftban:nftban 0750 and their JSON was swept to nftban:nftban 0640, while every writer is root. S (static, real files): fhs-spec declares each directory root:nftban 2750 with no fs_contract, the generated tmpfiles d/z lines match, the installer RequiredDirs entries match and PendingD13Dirs no longer lists them. G: the REAL generated fhs-permissions.sh /var/lib/nftban lines and P: the REAL perms_enforce_var_files, both with recording chown/chmod stubs: nothing under analytics/ or stats/ is chowned nftban:nftban or chmodded 0640, while an ordinary state file still is. E (root only): the REAL generated glob policy restores a swept JSON file in each directory to root:nftban 0640 in place. Sandbox only; no firewall change."
# meta:input="build/fhs-spec.yaml,install/systemd/tmpfiles.d/nftban.conf,internal/installer/fhs/paths.go,internal/installer/executor/real.go,cli/lib/nftban/setup/fhs-permissions.sh,cli/lib/nftban/setup/fhs-state-policy.sh,cli/lib/nftban/core/nftban_permissions.sh (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,find,grep,sed,stat,awk"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,find,grep,sed,stat,awk"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (the E arm runs only as root)"
# meta:ta.id="analytics_stats_dir_root_v1241_test"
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
LIBDIR="${ASD_SUBJECT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
REPO="$(cd "$LIBDIR/../../.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
V="$W/var/lib/nftban"
DIRS=(analytics stats stats/history stats/profiles recorder suricata suricata/cache panels exports)
mk_tree() {
    rm -rf "$V"; mkdir -p "$V/analytics" "$V/stats/history" "$V/stats/profiles" "$V/recorder/events" "$V/recorder/snapshots" "$V/suricata/cache" "$V/panels" "$V/exports" "$V/ordinary"
    echo "{}" > "$V/analytics/country-bans.json"
    echo "{}" > "$V/stats/current.json"
    echo "{}" > "$V/stats/history/2026-12-22.json"
    echo "p" > "$V/stats/profiles/heap_1.pprof"; echo "{}" > "$V/stats/profiles/heap_1.pprof.json"
    echo "{}" > "$V/recorder/events/events_1.jsonl"; echo "{}" > "$V/recorder/snapshots/snapshot_1.json"
    echo "[]" > "$V/suricata/cache/sid-stats.json"; echo "cpanel=enabled" > "$V/panels/enabled.conf"; echo "{}" > "$V/exports/stats.json"
    echo "state" > "$V/ordinary/country.txt"
}

echo "=== S. declared authority (spec, tmpfiles, installer) ==="
tf="$REPO/install/systemd/tmpfiles.d/nftban.conf"
for d in "${DIRS[@]}"; do
    p="/var/lib/nftban/$d"
    blk=$(awk -v P="    - path: $p" '$0==P{f=1;print;next} f&&/^    - path: /{exit} f{print}' "$REPO/build/fhs-spec.yaml")
    if grep -q '^      mode: "2750"' <<<"$blk" && grep -q '^      owner: root$' <<<"$blk" && grep -q '^      group: nftban$' <<<"$blk" && ! grep -q 'fs_contract:' <<<"$blk"; then
        ok "S1 fhs-spec: $d/ root:nftban 2750, no fs_contract"
    else no "S1 fhs-spec $d block" "$(grep -E 'mode|owner|group|fs_contract' <<<"$blk" | tr -s ' ' | tr '\n' '|')"; fi
    if grep -qE "^d $p 2750 root nftban" "$tf" && grep -qE "^z $p 2750 root nftban" "$tf"; then
        ok "S2 tmpfiles: d and z lines for $d root nftban 2750"
    else no "S2 tmpfiles $d lines" "$(grep -E " $p " "$tf" | tr '\n' '|')"; fi
    want="{DataDir + \"/$d\", 02750, \"root:nftban\"}"
    [[ "$d" == panels ]] && want='{PanelsDir, 02750, "root:nftban"}'
    if [[ "$d" == suricata/cache ]]; then # created by tmpfiles only: the parent entry covers it
        grep -qF "\"$p\"," "$REPO/internal/installer/executor/real.go" && no "S3 $d still in PendingD13Dirs" || ok "S3 $d: tmpfiles-created, not in PendingD13Dirs"
        continue
    fi
    if grep -qF "$want" "$REPO/internal/installer/fhs/paths.go" \
       && ! grep -qF "\"$p\"," "$REPO/internal/installer/executor/real.go"; then
        ok "S3 installer RequiredDirs $d root:nftban 02750; not in PendingD13Dirs"
    else no "S3 installer entries for $d"; fi
done
mkdir -p "$W/bin"
for c in chown chmod; do
    printf '#!/bin/bash\nop="$1"; shift\n[[ "$op" == -h ]] && { op="$1"; shift; }\nfor f in "$@"; do [[ "$f" == ./* ]] && f="$PWD/${f#./}"; echo "%s $op $f" >> "%s/log"; done\n' "$c" "$W" > "$W/bin/$c"
    chmod +x "$W/bin/$c"
done
check_log() { # check_log <label> [account]
    local L="$W/log" own="${2:-nftban}" bad cf="$V/ordinary/country.txt"
    bad=$(grep -E " ($own:$own|0640) .*/(analytics|stats|recorder|suricata|panels|exports)/" "$L" 2>/dev/null)
    [[ -z "$bad" ]] && ok "$1: nothing under analytics/, stats/, recorder/, suricata/, panels/ or exports/ swept to $own:$own / 0640" || no "$1: files swept" "$(head -n 3 <<<"$bad")"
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
POL=$(grep -E '^    for _nftban_fhs_p in "/var/lib/nftban/(analytics|stats|stats/history)"/\*\.json; do _nftban_fhs_exact file root:nftban 0640 ' "$LIBDIR/setup/fhs-state-policy.sh")
if [[ $(grep -c . <<<"$POL") -ne 3 ]]; then
    no "expected 3 glob entries (analytics, stats, stats/history *.json root:nftban 0640) in fhs-state-policy.sh" "found $(grep -c . <<<"$POL")"
elif [[ $EUID -ne 0 ]]; then
    echo "  - skipped: needs root to chown (precondition, not a verdict); entries present (checked above)"
    ok "glob entries for analytics/, stats/, stats/history *.json are generated"
elif ! getent passwd nftban >/dev/null; then
    echo "  - skipped: no nftban account on this host (precondition, not a verdict)"
else
    mk_tree; chmod 0755 "$W" "$W/var" "$W/var/lib" "$V"
    for d in "${DIRS[@]}"; do chown root:nftban "$V/$d"; chmod 2750 "$V/$d"; done
    files=("$V/analytics/country-bans.json" "$V/stats/current.json" "$V/stats/history/2026-12-22.json")
    chown nftban:nftban "${files[@]}"; chmod 0640 "${files[@]}"
    ino=$(stat -c '%i' "${files[1]}")
    bash -c 'source "$1"; eval "$2"' _ "$LIBDIR/setup/fhs-state-policy.sh" "${POL//\/var\/lib\/nftban/$V}"
    got=$(stat -c '%U:%G %a' "${files[@]}" | tr '\n' '|')
    [[ "$got" == "root:nftban 640|root:nftban 640|root:nftban 640|" ]] && ok "analytics, stats, history JSON restored to root:nftban 0640" || no "after the policy" "$got"
    [[ "$(stat -c '%i' "${files[1]}")" == "$ino" ]] && ok "restored in place (same inode)" || no "inode changed"
fi

for e in 'stats/profiles"/*.pprof' 'stats/profiles"/*.pprof.json' 'recorder/events"/*.jsonl' 'recorder/snapshots"/*.json' 'suricata/cache"/*.json' 'panels"/*.conf' 'exports"/*.json' 'exports"/*.csv' 'exports"/*.prom'; do
    grep -qF "for _nftban_fhs_p in \"/var/lib/nftban/$e; do _nftban_fhs_exact file root:nftban 0640 " "$LIBDIR/setup/fhs-state-policy.sh" \
        && ok "E2 generated glob entry ${e/\"/}" || no "E2 generated glob entry missing" "$e"
done
echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
