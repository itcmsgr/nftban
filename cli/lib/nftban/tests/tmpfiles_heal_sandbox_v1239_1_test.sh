#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.239.1 B2 — obsolete /etc/tmpfiles.d/nftban.conf: the maintenance
# sandbox reports failure (never "Auto-heal: OK"); the package hook removes it
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="tmpfiles_heal_sandbox_v1239_1_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="v1.239.1 B2 (v1.239.0 RC R1/R2: nftban-maintenance.service runs with ProtectSystem=strict, rm of the verified obsolete /etc/tmpfiles.d/nftban.conf failed after a backup, maintenance still logged 'Auto-heal: OK'; R1: after the next reboot /run/nftban-writers was missing and nftband did not start). REAL SANDBOX on a lab host as root: systemd-run --wait with the unit's own ProtectSystem/PrivateTmp/ReadWritePaths (parsed from install/systemd/nftban-maintenance.service) runs the shipped check (lib/tmpfiles_override.sh) in heal mode against an override directory UNDER /etc (read-only in the sandbox, like /etc/tmpfiles.d), plus helpers/autoheal.sh's own tmpfiles block + failure flag + final status. S1 verified obsolete copy (the real v1.98.1 file, sha256 in data/tmpfiles_nftban_conf_shipped.list) -> NOT removed, no backup, rc 1, and the autoheal block ends ERROR (maintenance then logs 'Auto-heal reported issues', not OK). S2 non-matching custom copy -> kept + reported, NOT a failed heal. P1 package-hook path (root, no sandbox; the exact command the RPM %post and DEB postinst run) -> verified copy backed up (same sha256) + removed + packaged rules applied once; P2 custom copy kept. H1 both package hooks carry that command. Reboot proof (nftband starts) is an RC row. Temp paths only (/etc/<unique>, /tmp/<unique>); /etc/tmpfiles.d is never touched."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure, 2 precondition missing"
# meta:depends="bash,systemd-run,sha256sum,git(optional),awk"
# meta:inventory.files="cli/lib/nftban/lib/tmpfiles_override.sh,cli/lib/nftban/helpers/autoheal.sh,install/systemd/nftban-maintenance.service,packaging/deb/postinst,packaging/build_nftban.sh"
# meta:inventory.binaries="systemd-run"
# meta:inventory.env_vars="NFTBAN_TMPFILES_ETC_DIR,NFTBAN_TMPFILES_USR_DIR,NFTBAN_TMPFILES_SHIPPED_LIST,NFTBAN_TMPFILES_BACKUP_DIR,NFTBAN_TMPFILES_BIN"
# meta:inventory.config_files=""
# meta:inventory.systemd_units="nftban-maintenance.service"
# meta:inventory.network=""
# meta:inventory.privileges="root"
# meta:ta.id="tmpfiles_heal_sandbox_v1239_1_test"
# meta:ta.owner="maintenance"
# meta:ta.module="tmpfiles-override"
# meta:ta.execution_class="ROOT_LAB"
# meta:ta.gate="lab-manual"
# meta:ta.hermetic="false"
# meta:ta.requires_root="true"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="true"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIB="$ROOT/cli/lib/nftban/lib/tmpfiles_override.sh"
AH="$ROOT/cli/lib/nftban/helpers/autoheal.sh"
UNIT="$ROOT/install/systemd/nftban-maintenance.service"
LIST="$ROOT/cli/lib/nftban/data/tmpfiles_nftban_conf_shipped.list"
PKG_USR="$ROOT/install/systemd/tmpfiles.d/nftban.conf"
PASS=0; FAIL=0
ok(){ printf '  ✓ %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  ✗ %s — %s\n' "$1" "${2:-}"; FAIL=$((FAIL+1)); }
sha(){ sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

[[ $EUID -eq 0 ]] || { echo "PRECONDITION: needs root (systemd-run sandbox)"; exit 2; }
command -v systemd-run >/dev/null || { echo "PRECONDITION: systemd-run missing"; exit 2; }
for f in "$LIB" "$AH" "$UNIT" "$LIST" "$PKG_USR"; do [[ -f "$f" ]] || { echo "PRECONDITION: $f missing"; exit 2; }; done

# The real v1.98.1 shipped copy (its sha256 is in the shipped list): from git, else the embedded hash check fails loudly.
OBS_SHA="91ade9972033ca8967bf30d34beb393c8b2f114c137ce198da699bdd787d14be"
grep -q "^$OBS_SHA" "$LIST" || { echo "PRECONDITION: v1.98.1 sha not in $LIST"; exit 2; }

U="l1b2.$$.$RANDOM"
ETCD="/etc/$U/tmpfiles.d"          # under /etc: read-only inside ProtectSystem=strict, like /etc/tmpfiles.d
WORK="/tmp/$U"                     # usr copy, shipped list, backup parent, stub, logs
cleanup(){ rm -rf -- "/etc/${U:?}" "${WORK:?}"; }
trap cleanup EXIT
mkdir -p "$ETCD" "$WORK/usr" "$WORK/state"
chmod 0755 "$WORK" "$WORK/usr"; chmod 0755 "$WORK/state"; chown root:root "$WORK/state"
cp "$PKG_USR" "$WORK/usr/nftban.conf"; cp "$LIST" "$WORK/list"; cp "$LIB" "$WORK/tmpfiles_override.sh"
printf '#!/bin/bash\necho "$*" >> %s/stub.calls\n' "$WORK" > "$WORK/stub-tmpfiles"; chmod 0755 "$WORK/stub-tmpfiles"
if ( cd "$ROOT" && git cat-file -e v1.98.1:install/systemd/tmpfiles.d/nftban.conf 2>/dev/null ); then
    ( cd "$ROOT" && git show v1.98.1:install/systemd/tmpfiles.d/nftban.conf ) > "$WORK/obsolete.conf"
elif [[ -r "${NFTBAN_TEST_V1981_COPY:-}" ]]; then   # a tree without tags (git archive): a copy, sha-checked below
    cp "$NFTBAN_TEST_V1981_COPY" "$WORK/obsolete.conf"
else
    echo "PRECONDITION: git tag v1.98.1 (or NFTBAN_TEST_V1981_COPY) needed to recreate the shipped copy"; exit 2
fi
[[ "$(sha "$WORK/obsolete.conf")" == "$OBS_SHA" ]] || { echo "PRECONDITION: recreated v1.98.1 copy has the wrong sha256"; exit 2; }
{ cat "$PKG_USR"; echo "d /run/nftban-local-extra 0755 root root -"; } > "$WORK/custom.conf"

# The autoheal block exactly as shipped (from `_ah_tmpf=` to its closing `fi`) + its failure flag
# + the final status decision, with log stubs; exit 1 = autoheal would end non-zero.
{
    echo 'log_info(){ echo "INFO $*"; }; log_warn(){ echo "WARN $*"; }'
    echo "NFTBAN_LIB_DIR='$WORK/libroot'"
    awk '/^_ah_tmpf="\$\{NFTBAN_LIB_DIR/{d=1} d{print} d&&/^fi$/{exit}' "$AH"
    awk '/^if \[ "\$\{_ah_tmpf_failed:-0\}" = "1" \]; then/{d=1} d{print} d&&/^fi$/{exit}' "$AH"
    echo '[ "${HEALTH_STATUS:-OK}" = "ERROR" ] && exit 1; exit 0'
} > "$WORK/ah_block.sh"
# Only the heal call is a precondition; a missing failure flag (v1.239.0) must show up as S1 FAIL.
grep -q 'nftban_tmpfiles_override_check heal' "$WORK/ah_block.sh" \
    || { echo "PRECONDITION: could not extract the autoheal tmpfiles block"; exit 2; }
mkdir -p "$WORK/libroot/lib"; cp "$LIB" "$WORK/libroot/lib/tmpfiles_override.sh"
chmod 0755 "$WORK/libroot" "$WORK/libroot/lib"; chmod 0644 "$WORK/libroot/lib/tmpfiles_override.sh"

ENVS=(NFTBAN_TMPFILES_ETC_DIR="$ETCD" NFTBAN_TMPFILES_USR_DIR="$WORK/usr" NFTBAN_TMPFILES_SHIPPED_LIST="$WORK/list"
      NFTBAN_TMPFILES_BACKUP_DIR="$WORK/state/tmpfiles-override" NFTBAN_TMPFILES_BIN="$WORK/stub-tmpfiles")
# The unit's own sandbox: ProtectSystem, PrivateTmp and ReadWritePaths parsed from the shipped unit.
RWP="$(sed -n 's/^ReadWritePaths=//p' "$UNIT" | tr '\n' ' ')"
PS="$(sed -n 's/^ProtectSystem=//p' "$UNIT" | tail -1)"
[[ "$PS" == strict && -n "$RWP" ]] || { echo "PRECONDITION: unit sandbox not parsed (ProtectSystem=$PS)"; exit 2; }
# $WORK is test scaffolding (the real backup parent /var/lib/nftban/state is in the unit list); PrivateTmp is
# replaced by an explicit $WORK bind so the test can read results — /etc stays read-only as in production.
sandbox(){  # sandbox <script> -> prints output, returns rc
    local ea=() rwa=() p
    for p in "${ENVS[@]}"; do ea+=(-E "$p"); done
    for p in $RWP; do [[ -e "$p" ]] && rwa+=(-p "ReadWritePaths=$p"); done
    systemd-run --quiet --wait --pipe --collect -p ProtectSystem=strict -p PrivateTmp=no \
        "${rwa[@]}" -p "ReadWritePaths=$WORK" "${ea[@]}" /bin/bash "$1" 2>&1
}
printf '. %q && nftban_tmpfiles_override_check heal\n' "$WORK/tmpfiles_override.sh" > "$WORK/heal.sh"

echo "== S: inside the nftban-maintenance.service sandbox (ProtectSystem=$PS, unit ReadWritePaths) =="
cp "$WORK/obsolete.conf" "$ETCD/nftban.conf"; : > "$WORK/stub.calls"
out="$(sandbox "$WORK/heal.sh")"; rc=$?
if [[ $rc -eq 1 && "$out" == *"NOT removed: $ETCD is read-only"* && "$(sha "$ETCD/nftban.conf")" == "$OBS_SHA" ]]; then
    ok "S1 verified obsolete copy: NOT removed, reported read-only with the next step (rc 1)"
else no "S1 sandbox heal" "rc=$rc out=$out"; fi
[[ ! -e "$WORK/state/tmpfiles-override" && ! -s "$WORK/stub.calls" ]] \
    && ok "S1 no backup made, packaged rules not applied (no 15-min backup pile-up)" || no "S1 side effects" "$(ls -la "$WORK/state" 2>&1; cat "$WORK/stub.calls")"
out="$(sandbox "$WORK/ah_block.sh")"; rc=$?
if [[ $rc -eq 1 && "$out" == *"WARN Obsolete /etc/tmpfiles.d/nftban.conf NOT removed"* ]]; then
    ok "S1 autoheal block ends ERROR -> autoheal exits non-zero -> maintenance logs 'Auto-heal reported issues', not 'Auto-heal: OK'"
else no "S1 autoheal failure path" "rc=$rc out=$out"; fi

cp "$WORK/custom.conf" "$ETCD/nftban.conf"; csha="$(sha "$ETCD/nftban.conf")"
out="$(sandbox "$WORK/heal.sh")"; rc=$?
[[ "$(sha "$ETCD/nftban.conf")" == "$csha" && "$out" != *"NOT removed"* ]] \
    && ok "S2 custom copy: kept, not a heal attempt (rc $rc)" || no "S2 custom copy" "rc=$rc out=$out"
out="$(sandbox "$WORK/ah_block.sh")"; rc=$?
[[ $rc -eq 0 ]] && ok "S2 custom copy is a report, not a failed heal (autoheal block ends OK)" || no "S2 autoheal status" "rc=$rc out=$out"

echo "== P: package-hook path (root, no sandbox; the command RPM %post / DEB postinst run) =="
cp "$WORK/obsolete.conf" "$ETCD/nftban.conf"; : > "$WORK/stub.calls"
out="$(env "${ENVS[@]}" bash -c ". '$WORK/tmpfiles_override.sh' && nftban_tmpfiles_override_check heal" 2>&1)"; rc=$?
bk="$(ls "$WORK/state/tmpfiles-override"/nftban.conf.* 2>/dev/null | head -1)"
if [[ $rc -eq 0 && ! -e "$ETCD/nftban.conf" && -n "$bk" && "$(sha "$bk")" == "$OBS_SHA" && "$(grep -c -- --create "$WORK/stub.calls")" -eq 1 ]]; then
    ok "P1 verified copy backed up (same sha256), removed, packaged rules applied once"
else no "P1 package-hook heal" "rc=$rc out=$out bk=$bk calls=$(cat "$WORK/stub.calls")"; fi
cp "$WORK/custom.conf" "$ETCD/nftban.conf"
env "${ENVS[@]}" bash -c ". '$WORK/tmpfiles_override.sh' && nftban_tmpfiles_override_check heal" >/dev/null 2>&1
[[ "$(sha "$ETCD/nftban.conf")" == "$csha" ]] && ok "P2 custom copy kept by the package hook" || no "P2 custom copy removed"

echo "== H: both package hooks run that command =="
for f in "$ROOT/packaging/deb/postinst" "$ROOT/packaging/build_nftban.sh"; do
    grep -qF ". /usr/lib/nftban/lib/tmpfiles_override.sh && nftban_tmpfiles_override_check heal" "$f" \
        && ok "H1 ${f#"$ROOT"/} runs the shared heal" || no "H1 ${f#"$ROOT"/} missing the heal"
done

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
