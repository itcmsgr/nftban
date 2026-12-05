#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239.1 S1: commit-confirm automatic rollback with DDoS on
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="commit_confirm_ddos_txn_s1_v1239_1_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-04"
# meta:description="BEHAVIORAL regression for the v1.239.1 S1 findings (lab evidence_s13_controls_2026_12_03). Drives the REAL lib/commit_confirm.sh entry points (cc_record_applied_baseline, cc_apply_begin, cc_rollback --auto) and the REAL DDoS transaction composer (_nftban_ddos_compose_replace_txn + _nft_fragment_write, extracted verbatim from core/nftban_ddos_classic.sh and lib/nft_fragment.sh) in a sandbox with stubbed nft, systemd-run, systemctl, logger. The next real step after the apply is reproduced: the rebuild's DDoS re-apply rewrites rules.d/*-txn.nft AFTER the candidate is recorded. Asserts: (S1a) the automatic rollback with DDoS on ends rolled-back (rc 0, no hold marker, kernel transaction written); (S1a-ctl) an operator edit to a hand-written rules.d file after the apply is still a conflict (rollback-failed + marker) and the generated txn files are not; (S1-timing) a deadline rollback while the rebuild still holds the nft operations lock does not touch the kernel and re-arms a retry for the same apply ID; (S1-timing-ctl) the rebuild's own abort path (NFTBAN_NFTLOCK_HELD) is not blocked by it; (S1-retry) the retries are armed with the apply (never by systemd-run inside the confined rollback unit, which EL9 refuses), a busy deadline attempt arms nothing and leaves the apply pending, and an arm failure is refused before any change with systemd-run's own error text."
# meta:input="None (self-contained sandbox; stubbed system tools)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,awk,grep,sed,tar,sha256sum,flock,join,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,awk,grep,sed,tar,sha256sum,flock,join,mktemp"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_LIB_DIR,NFTBAN_WRITERS_DIR,CC_TRUST_UID,CC_TRUST_TOP,NFTBAN_NFTLOCK_HELD"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="commit_confirm_ddos_txn_s1_v1239_1_test"
# meta:ta.owner="firewall"
# meta:ta.module="lifecycle"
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
REPO_ROOT=$(cd "$SCRIPT_DIR/../../../.." && pwd)
LIBDIR="$REPO_ROOT/cli/lib/nftban"
CC="$LIBDIR/lib/commit_confirm.sh"
DDOS="$LIBDIR/core/nftban_ddos_classic.sh"
FRAG="$LIBDIR/lib/nft_fragment.sh"

pass=0; fail=0
ok(){ echo "  [PASS] $1"; pass=$((pass+1)); }
ko(){ echo "  [FAIL] $1"; fail=$((fail+1)); }
has(){ grep -qF -- "$2" "$1" 2>/dev/null; }

echo "==============================================="
echo "v1.239.1 S1: commit-confirm automatic rollback with DDoS on"
echo "==============================================="
for f in "$CC" "$DDOS" "$FRAG"; do
    [[ -f "$f" ]] || { echo "  [FAIL] S0 FAIL-BY-ABSENCE: $f missing"; echo "TOTAL: pass=0 fail=1"; exit 1; }
done
for t in flock join tar sha256sum; do
    command -v "$t" >/dev/null 2>&1 || { echo "  NOT_EXECUTED: $t not installed"; echo "TOTAL: pass=0 fail=1"; exit 1; }
done

SB=$(mktemp -d); trap 'rm -rf "$SB"' EXIT
umask 022
# The REAL composer and writer, verbatim (a function body extracted from the shipped file).
extract(){ awk -v fn="$2() {" 'index($0, fn) == 1 { on = 1 } on { print } on && /^}/ { exit }' "$1"; }
extract "$FRAG" _nft_fragment_write > "$SB/composer.sh"
extract "$DDOS" _nftban_ddos_compose_replace_txn >> "$SB/composer.sh"
if ! grep -q '^_nftban_ddos_compose_replace_txn() {' "$SB/composer.sh" || ! grep -q '^_nft_fragment_write() {' "$SB/composer.sh"; then
    echo "  [FAIL] S0 FAIL-BY-ABSENCE: composer functions not found"; echo "TOTAL: pass=0 fail=1"; exit 1
fi

STUB="$SB/bin"; mkdir -p "$STUB"
cat > "$STUB/nft" <<'EOF'
#!/usr/bin/env bash
echo "nft $*" >> "$SBX/calls.log"
case "$*" in
    "list tables") printf 'table ip nftban\ntable ip6 nftban\n' ;;
    "list table ip nftban")  printf 'table ip nftban {\n\tchain ddos_protection {\n\t}\n}\n' ;;
    "list table ip6 nftban") printf 'table ip6 nftban {\n}\n' ;;
    "-f "*) exit 0 ;;
esac
exit 0
EOF
cat > "$STUB/systemd-run" <<'EOF'
#!/usr/bin/env bash
echo "systemd-run $*" >> "$SBX/calls.log"
if [[ -s "$SBX/sdrun_err" ]]; then cat "$SBX/sdrun_err" >&2; exit 1; fi
exit 0
EOF
cat > "$STUB/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$SBX/calls.log"
case "$1" in is-active) exit 1 ;; esac
exit 0
EOF
cat > "$STUB/logger" <<'EOF'
#!/usr/bin/env bash
echo "logger $*" >> "$SBX/calls.log"
EOF
chmod +x "$STUB"/*

RD="$SB/etc/rules.d"
REC="$SB/data/state/commit-confirm.state"
MARK="$SB/data/state/commit-confirm.rollback-failed"
get(){ sed -n "s/^$1=//p" "$REC" 2>/dev/null; }

cc(){  # snippet with the REAL engine and the REAL composer loaded
    local rc=0
    env -i PATH="$STUB:/usr/bin:/bin" SBX="$SB" HOME="$SB" \
        NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_RUN_DIR="$SB/run" NFTBAN_WRITERS_DIR="$SB/run" NFTBAN_LIB_DIR="$LIBDIR" \
        CC_TRUST_UID="$(id -u)" CC_TRUST_TOP="$SB" ${CCENV:+"$CCENV"} \
        bash -c 'set -Eeuo pipefail; source "$1"; source "$2"; shift 2
            _firewall_publish_conf(){ echo "publish $2" >> "$SBX/calls.log"; mv -f "$1" "$2"; }
            eval "$1"' _ "$CC" "$SB/composer.sh" "$1" > "$SB/cc.out" 2>&1 || rc=$?
    return "$rc"
}

# One DDoS (re-)apply as the product does it: render the fragment (header + new timestamp),
# then compose its replace transaction next to it with the real composer.
ddos_apply(){  # generation
    local g="$1" f
    for f in 18-ddos-prefix 20-ddos-classic; do
        printf '#!/usr/sbin/nft -f\n# NFTBan DDoS fragment\n# Generated: %s\n# Managed by nftband - DO NOT EDIT MANUALLY\nadd chain ip nftban ddos_protection\n' "$g" > "$RD/$f.nft"
        cc "_nftban_ddos_compose_replace_txn '$RD/$f.nft' 'flush chain ip nftban ddos_protection' >/dev/null" || return 1
    done
}

fresh(){
    rm -rf "${SB:?}/etc" "${SB:?}/data" "${SB:?}/run" "${SB:?}/calls.log" "${SB:?}/sdrun_err"
    mkdir -p "$RD" "$SB/etc/conf.d/ddos" "$SB/etc/generated" "$SB/data/state" "$SB/run"
    : > "$SB/calls.log"
    echo 'DDOS_ENABLED="true"' > "$SB/etc/conf.d/ddos/main.conf.local"
    echo 'add chain ip nftban custom' > "$RD/50-custom.nft"
    echo 'projection' > "$SB/etc/generated/nftban-boot.nft"
    echo 'baseline-ruleset' > "$SB/loaded.nft"
}

# The real sequence of `nftban firewall rebuild --confirm=N` with DDoS on, up to the deadline:
#   applied baseline (last plain rebuild, DDoS on) -> a later DDoS apply -> cc_apply_begin
#   (candidate recorded, rollback armed) -> the rebuild's own DDoS re-apply rewrites the txn files.
stage(){
    fresh
    ddos_apply G1
    cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || return 1
    ddos_apply G2
    cc 'cc_apply_begin 120' || return 1
    ddos_apply G3
    : > "$SB/calls.log"
}

# ---- S1a: automatic rollback, DDoS on ----------------------------------------
stage
ID=$(get apply_id)
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if [[ $rc -eq 0 && "$(get status)" == "rolled-back" && ! -e "$MARK" ]] && has "$SB/calls.log" "nft -f"; then
    ok "S1a DDoS on: the automatic rollback ends rolled-back (rc 0, no hold marker, kernel transaction written)"
else
    ko "S1a DDoS on: rc=$rc status=$(get status) marker=$([[ -e $MARK ]] && echo present || echo absent) error=[$(get error)]"
fi
hdr(){ awk 'NR > 5 { exit } /^# Managed by nftband/ { f = 1 } END { exit !f }' "$1"; }
if hdr "$RD/20-ddos-classic-txn.nft" && hdr "$RD/18-ddos-prefix-txn.nft"; then
    ok "S1a the composed txn files carry the rendered-file marker in their first 5 lines"
else ko "S1a txn files lack the '# Managed by nftband' marker"; fi

# ---- S1a control: an operator edit is still a conflict -----------------------
# edit 1 is in the candidate (so the file is in the change set); edit 2 comes after the apply
fresh; ddos_apply G1; cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || true
echo '# operator edit 1' >> "$RD/50-custom.nft"; ddos_apply G2; cc 'cc_apply_begin 120' || true
ddos_apply G3; echo '# operator edit 2 after the apply' >> "$RD/50-custom.nft"
ID=$(get apply_id); rc=0; cc "cc_rollback $ID --auto" || rc=$?
if [[ $rc -ne 0 && "$(get status)" == "rollback-failed" && -e "$MARK" ]] && [[ "$(get conflicts)" == "rules.d/50-custom.nft" ]]; then
    ok "S1a-ctl an operator edit after the apply is still a conflict (rollback-failed + marker); the txn files are not"
else
    ko "S1a-ctl operator conflict: rc=$rc status=$(get status) conflicts=[$(get conflicts)]"
fi

# ---- S1 timing: the deadline fires while the rebuild still holds the nft lock --
stage
ID=$(get apply_id)
( exec 8>>"$SB/run/nft_operations.lock"; flock 8; sleep 20 ) & HP=$!
for _ in $(seq 1 50); do flock -n "$SB/run/nft_operations.lock" true 2>/dev/null || break; sleep 0.1; done
rc=0; cc "CC_NFTLOCK_WAIT=1; cc_rollback $ID --auto" || rc=$?
kill "$HP" 2>/dev/null || true; wait "$HP" 2>/dev/null || true
if [[ $rc -eq 0 && "$(get status)" == "pending" && ! -e "$MARK" ]] && ! has "$SB/calls.log" "nft -f" \
   && has "$SB/cc.out" "nft operations lock busy" && has "$SB/cc.out" "retry 1/5 is armed"; then
    ok "S1-timing a rollback due while the rebuild holds the nft lock leaves the kernel alone; retry 1 of the same apply takes over"
else
    ko "S1-timing rc=$rc status=$(get status) nft-f=$(grep -c 'nft -f' "$SB/calls.log" || true): $(head -c 300 "$SB/cc.out")"
fi
# control: the rebuild's own abort path runs while IT holds the lock (NFTBAN_NFTLOCK_HELD)
stage
ID=$(get apply_id)
( exec 8>>"$SB/run/nft_operations.lock"; flock 8; sleep 20 ) & HP=$!
for _ in $(seq 1 50); do flock -n "$SB/run/nft_operations.lock" true 2>/dev/null || break; sleep 0.1; done
rc=0; CCENV="NFTBAN_NFTLOCK_HELD=1" cc "CC_NFTLOCK_WAIT=1; cc_rollback $ID --auto" || rc=$?
kill "$HP" 2>/dev/null || true; wait "$HP" 2>/dev/null || true
if [[ $rc -eq 0 && "$(get status)" == "rolled-back" ]] && has "$SB/calls.log" "nft -f"; then
    ok "S1-timing-ctl the rebuild's own rollback (lock already held by it) is not blocked"
else ko "S1-timing-ctl rc=$rc status=$(get status)"; fi

# ---- S1-retry: the retries are armed with the apply, never from the rollback unit ----
# EL9 (v1.239.0): the retry was armed by systemd-run INSIDE the confined rollback unit and systemd
# refused it ("Failed to start transient timer unit: Access denied"). Now: armed by cc_apply_begin.
fresh; ddos_apply G1; cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || true; ddos_apply G2; : > "$SB/calls.log"
cc 'cc_apply_begin 120' || true; ID=$(get apply_id)
armed=$(grep -cE -- "--unit=nftban-commit-rollback-${ID}-retry[1-5] " "$SB/calls.log" || true)
: > "$SB/calls.log"
rc=0; cc "cc_lock(){ return 1; }; cc_rollback $ID --auto" || rc=$?
if [[ "$armed" -eq 5 && $rc -eq 0 && "$(get status)" == "pending" && ! -e "$MARK" ]] && ! has "$SB/calls.log" "systemd-run" \
   && ! has "$SB/calls.log" "nft -f" && has "$SB/cc.out" "retry 1/5 is armed"; then
    ok "S1-retry retries 1..5 armed with the apply; a busy deadline attempt arms nothing from the unit and leaves the apply pending"
else
    ko "S1-retry armed-with-apply=$armed busy rc=$rc status=$(get status) sdrun-from-unit=$(grep -c systemd-run "$SB/calls.log" || true)"
fi
# systemd-run's own error is shown, not discarded
fresh; ddos_apply G1; cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || true; ddos_apply G2
echo 'Failed to start transient timer unit: Access denied' > "$SB/sdrun_err"
rc=0; cc 'cc_apply_begin 120' || rc=$?
if [[ $rc -ne 0 && ! -e "$REC" ]] && has "$SB/cc.out" "Failed to start transient timer unit: Access denied"; then
    ok "S1-retry an arm failure is refused before any change WITH systemd-run's error text"
else ko "S1-retry arm error text (rc=$rc): $(head -c 300 "$SB/cc.out")"; fi

echo
echo "TOTAL: pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
