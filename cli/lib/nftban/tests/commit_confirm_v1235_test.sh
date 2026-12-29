#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.235 commit-confirm / automatic rollback engine
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="commit_confirm_v1235_test"
# meta:type="test"
# meta:version="1.2.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-10-06"
# meta:description="BEHAVIORAL regression for the repaired commit-confirm engine (contract NFTBAN_ROADMAP/CLI_AUDIT_V1235/ROW486_BEHAVIOUR_CONTRACT_V1235.md section 4; the pre-v1.235 mechanism was orphaned and restored by merging). Drives the REAL lib/commit_confirm.sh in a sandbox with stubbed nft, systemd-run and systemctl. Asserts: last-known-good is the APPLIED BASELINE recorded at a successful load; apply refuses without a baseline, while an apply is pending and while a rollback has failed; the rollback is ARMED (systemd-run) BEFORE any nft -f, and a failed arm leaves no record; the change set lists modified, added and removed config files; confirm commits the candidate projection by rename while the rollback is armed and only then records confirmed; a wrong apply ID and a passed deadline are refused; a failed publication keeps the apply pending; a crash after the commit point is completed only with a recorded confirm for that apply ID (an identical projection is not proof); rollback restores only the change set, leaves a file edited after the apply untouched and lists it as a conflict, and an unresolved conflict holds the writers (D10 hold, no daemon restart) until the file is resolved and the rollback retried or abandoned; never writes files outside the change set, and its single kernel transaction deletes only ip/ip6 nftban; a failed transaction KEEPS the kernel state, records rollback-failed with the verbatim error and the kernel fact, sets the marker and keeps all artifacts (owner D10); boot mode makes no nft call; a boot after a failed rollback raises the alarm again and changes nothing, also through the command the boot unit runs (D30, audit H2); abandon clears the marker, stops the apply's remaining retry timers and clears its failed rollback units (D23b, v1.241 O4/O2); a plain rebuild during a pending apply keeps the applied baseline (D29, audit H1). v1.241 GAP-1 (D40-D49): with the stored choice OFF or INVALID, the boot unit command, the deadline timer and a manual retry change nothing (no nft call, no projection published, change set still applied, status pending, evidence kept, deferral recorded); --enable decides the apply (change set only); the real nftban enable entry decides it before any other step, refuses when the decision fails, and never touches an apply while enabled (root only); switch ON keeps the boot decision; kernel bypass held by the unit condition and the CLI guard; v1.241 row 1313: a restore that differs from the baseline in mode/owner/group (or ACL/SELinux type) or whose copy failed is a rollback-failed D10 hold with the exact difference and repair (record key restore_diff, not conflicts), a retry without the repair still fails and keeps the failed units visible, repair + retry completes and clears them (D33-D33c); the rollback units and the boot unit carry the nftban group (D34); v1.241 row 1316: the candidate projection is staged under the EL type check and the confirm command is printed (D35), a staging failure rolls back at once and fails the rebuild (D35b). v1.241 rollback boundary (owner 2026-12-22): list files (whitelist.d, blacklist.d, ports.d) are undone per entry, only what this apply put in or out of force; host-address, operator and management entries added after the arm stay (D5c, D5d, D5f), removed lines stay removed (D5g), no address is lost (D5h, D5i), the owner timeline (D5j), an entry the apply dropped is put back (D5k)."
# meta:input="None (self-contained sandbox; stubbed system tools)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,awk,grep,sed,tar,sha256sum,flock,join,mktemp,cmp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,awk,grep,sed,tar,sha256sum,flock,join,mktemp,cmp"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_LIB_DIR,CC_TRUST_UID,CC_TRUST_TOP"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="commit_confirm_v1235_test"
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

pass=0; fail=0
ok(){ echo "  [PASS] $1"; pass=$((pass+1)); }
ko(){ echo "  [FAIL] $1"; fail=$((fail+1)); }
has(){ grep -qF -- "$2" "$1" 2>/dev/null; }
has_line(){ grep -qxF -- "$2" "$1" 2>/dev/null; }

echo "==============================================="
echo "v1.235 commit-confirm engine"
echo "==============================================="
if [[ ! -f "$CC" ]]; then
    echo "  [FAIL] D0 commit-confirm engine (FAIL-BY-ABSENCE: cli/lib/nftban/lib/commit_confirm.sh missing)"
    echo "TOTAL: pass=0 fail=1"; exit 1
fi
for t in flock join tar sha256sum; do
    command -v "$t" >/dev/null 2>&1 || { echo "  NOT_EXECUTED: $t not installed"; echo "TOTAL: pass=0 fail=1"; exit 1; }
done

SB=$(mktemp -d); trap 'rm -rf "$SB"' EXIT
# v1.237 trust boundary: the engine applies rollback/confirm inputs only when their directory chain is
# owned by the trusted uid and closed to group/other writes. The sandbox is that boundary: mktemp -d is
# 0700, umask 022 keeps every directory below it closed to group/other writes, and the engine's documented
# test seams make the sandbox the top of the walk (CC_TRUST_TOP) owned by this uid (CC_TRUST_UID).
# The production checks are unchanged (same pattern as state_boundary_v1237_test.sh).
umask 022
STUB="$SB/bin"; mkdir -p "$STUB"
cat > "$STUB/nft" <<'EOF'
#!/usr/bin/env bash
echo "nft $*" >> "$SBX/calls.log"
case "$*" in
    "list tables") printf 'table ip nftban\ntable ip6 nftban\ntable inet labforeign\n' ;;
    "list table ip nftban")  printf 'table ip nftban {\n\tset s { type ipv4_addr; }\n'; for s in whitelist_ipv4 blacklist_ipv4 blacklist_manual_ipv4 tcp_ports_in udp_ports_in; do printf '\tset %s {\n\t}\n' "$s"; done; printf '}\n' ;;
    "list table ip6 nftban") printf 'table ip6 nftban {\n\tset whitelist_ipv6 {\n\t}\n}\n' ;;
    "-c -f "*) exit 0 ;;
    # v1.241: which list entries are in force. No inforce file = all of them.
    "get element "*) [[ -f "$SBX/inforce" ]] || exit 0
        a="$*"; a="${a#*\{ }"; a="${a% \}}"
        while IFS= read -r e; do grep -qxF -- "$e" "$SBX/inforce" || exit 1; done < <(printf '%s\n' "$a" | tr ',' '\n'); exit 0 ;;
    "-f "*) a="$*"; f="${a#-f }"; cp "$f" "$SBX/last_tx.nft"; exit "$(cat "$SBX/nft_f_rc" 2>/dev/null || echo 0)" ;;
esac
exit 0
EOF
cat > "$STUB/systemd-run" <<'EOF'
#!/usr/bin/env bash
echo "systemd-run $*" >> "$SBX/calls.log"
exit "$(cat "$SBX/sdrun_rc" 2>/dev/null || echo 0)"
EOF
cat > "$STUB/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$SBX/calls.log"
exit 0
EOF
cat > "$STUB/systemd-detect-virt" <<'EOF'
#!/usr/bin/env bash
[[ -e "$SBX/container" ]]
EOF
cat > "$STUB/logger" <<'EOF'
#!/usr/bin/env bash
echo "logger $*" >> "$SBX/calls.log"
EOF
chmod +x "$STUB"/*

fresh(){
    rm -rf "${SB:?}/etc" "${SB:?}/data" "${SB:?}"/calls.log "${SB:?}"/nft_f_rc "${SB:?}"/sdrun_rc "${SB:?}"/last_tx.nft "${SB:?}"/inforce
    mkdir -p "$SB/etc/conf.d" "$SB/etc/ports.d" "$SB/etc/generated" "$SB/data/state"
    : > "$SB/calls.log"
    echo 'A=1' > "$SB/etc/conf.d/a.conf"
    echo '22/T/I' > "$SB/etc/ports.d/00-ssh.conf"
    echo 'KEEP=1' > "$SB/etc/conf.d/untouched.conf"
    echo 'old-projection' > "$SB/etc/generated/nftban-boot.nft"
    echo 'baseline-ruleset' > "$SB/loaded.nft"
    # Metadata the rollback must restore faithfully (owner 2026-10-07).
    chmod 0640 "$SB/etc/conf.d/a.conf"; chmod 0600 "$SB/etc/ports.d/00-ssh.conf"
    # v1.237: a baseline entry not owned by the trusted uid is refused (rule 3), so the fixture keeps the
    # owner and varies the GROUP, as on a real host (/etc/nftban files are root:nftban).
    if [[ $(id -u) -eq 0 ]]; then chown 0:65534 "$SB/etc/conf.d/a.conf"; fi
}
cc(){  # snippet with the REAL engine loaded
    local rc=0
    env -i PATH="$STUB:/usr/bin:/bin" SBX="$SB" HOME="$SB" \
        NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_RUN_DIR="$SB/run" NFTBAN_WRITERS_DIR="$SB/run" NFTBAN_LIB_DIR="$LIBDIR" \
        CC_TRUST_UID="$(id -u)" CC_TRUST_TOP="$SB" \
        bash -c 'set -Eeuo pipefail; source "$1"; shift
            # The publication authority (cmd_firewall.sh _firewall_publish_conf) is loaded wherever
            # the engine runs in the product; here it is a recording stand-in (audit K1, D31).
            _firewall_publish_conf(){ echo "publish $2" >> "$SBX/calls.log"; mv -f "$1" "$2"; }
            eval "$1"' _ "$CC" "$1" > "$SB/cc.out" 2>&1 || rc=$?
    return "$rc"
}
REC="$SB/data/state/commit-confirm.state"
get(){ sed -n "s/^$1=//p" "$REC" 2>/dev/null; }
# v1.242: seconds from now to the --on-boot time of a unit, on the clock of the engine (_cc_timer_in).
due_in(){  # unit
    local b now
    b=$(sed -n "s/^systemd-run .*--unit=$1 .*--on-boot=\([0-9]*\)s .*/\1/p" "$SB/calls.log" | tail -n 1)
    now=$(awk '/^now at [0-9]+ nsecs/ { printf "%d", $3 / 1000000000; exit }' /proc/timer_list 2>/dev/null) || now=""
    [[ -n "$now" ]] || now=$(awk '{ printf "%d", $1; exit }' /proc/uptime)
    [[ -n "$b" ]] && echo $(( b - now )) || echo none
}
about(){ [[ "$1" =~ ^[0-9]+$ ]] && (( $1 <= $2 + 1 && $1 >= $2 - 15 )); }  # value expected (the test is read some seconds later)
order_ok(){  # systemd-run logged before any "nft -f"
    awk '/^systemd-run /{if(!s) s=NR} /^nft -f /{if(!f) f=NR} END{exit !(s && (!f || s<f))}' "$SB/calls.log"
}
# Stage a pending apply exactly as the engine leaves it after `rebuild --confirm` loaded.
stage_pending(){  # deadline_offset_seconds
    cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || return 1
    echo 'A=2' > "$SB/etc/conf.d/a.conf"            # modified
    echo 'NEW=1' > "$SB/etc/conf.d/new.conf"        # added
    rm -f "$SB/etc/ports.d/00-ssh.conf"             # removed
    cc 'cc_apply_begin 120' || return 1
    echo 'candidate-projection' > "$SB/data/state/commit-confirm/candidate-projection.nft"
    echo 'candidate-ruleset' > "$SB/data/state/commit-confirm/candidate-ruleset.nft"
    local sha; sha=$(sha256sum "$SB/data/state/commit-confirm/candidate-projection.nft" | awk '{print $1}')
    sed -i "s/^candidate_projection_sha=.*/candidate_projection_sha=$sha/" "$REC"
    if [[ -n "${1:-}" ]]; then sed -i "s/^deadline_epoch=.*/deadline_epoch=$(( $(date -u +%s) + $1 ))/" "$REC"; fi
}

# ---- baseline + apply refusals
fresh
cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || true
if [[ -f "$SB/data/state/applied/manifest" && -f "$SB/data/state/applied/config/conf.d/a.conf" ]] \
   && has "$SB/data/state/applied/ruleset.nft" "baseline-ruleset" && has "$SB/data/state/applied/meta" "at="; then
    ok "D1 applied baseline recorded (config copy + manifest + ruleset + time)"
else ko "D1 applied baseline"; fi

fresh
rc=0; cc 'cc_apply_begin 120' || rc=$?
if [[ $rc -ne 0 ]] && has "$SB/cc.out" "no applied baseline" && [[ ! -e "$REC" ]] && ! has "$SB/calls.log" "systemd-run"; then
    ok "D2 apply refuses without an applied baseline (nothing armed, no record)"
else ko "D2 no-baseline refusal (rc=$rc)"; fi

fresh; stage_pending 120
if [[ "$(get status)" == "pending" && -n "$(get apply_id)" ]] && order_ok; then ok "D3 apply arms the rollback (systemd-run) and records pending"
else ko "D3 pending apply"; fi
_due=$(due_in "nftban-commit-rollback-$(get apply_id)")
if about "$_due" 120 && has "$SB/calls.log" "firewall rollback $(get apply_id) --auto"; then ok "D4 rollback armed with the exact grace and the apply ID"
else ko "D4 rollback arming arguments (due in $_due s, want 120)"; fi
# v1.242: 'systemctl daemon-reload' starts an --on-active countdown again from zero (systemd 252, 255, 257).
if ! has "$SB/calls.log" "--on-active"; then ok "D4b no unit of the rollback counts from its own start: a daemon-reload does not move the deadline"
else ko "D4b --on-active is used: each daemon-reload moves the deadline"; fi
fresh; touch "$SB/container"; stage_pending 120; rm -f "$SB/container"
_cal=$(sed -n "s/.*--unit=nftban-commit-rollback-$(get apply_id) .*--on-calendar=\([^ ]* [^ ]* UTC\) .*/\1/p" "$SB/calls.log"); _cal=$(date -u -d "${_cal:-1970-01-01}" +%s)
if (( _cal >= $(date -u +%s) + 100 && _cal <= $(date -u +%s) + 122 )) && ! grep -q -e "--on-boot" -e "--on-active" "$SB/calls.log"; then ok "D4c in a container the wall clock holds the deadline: systemd counts the boot from its own start there"
else ko "D4c container deadline (${_cal})"; fi
fresh; stage_pending 120
CS="$SB/data/state/commit-confirm/changeset"
if has "$CS" "./conf.d/a.conf" && has "$CS" "./conf.d/new.conf" && has "$CS" "./ports.d/00-ssh.conf" && ! has "$CS" "untouched.conf"; then
    ok "D5 change set = modified + added + removed files only"
else ko "D5 change set: $(cut -f1 "$CS" 2>/dev/null | tr '\n' ' ')"; fi
rc=0; cc 'cc_apply_begin 120' || rc=$?
if [[ $rc -ne 0 ]] && has "$SB/cc.out" "still pending"; then ok "D6 a second apply is refused while one is pending"
else ko "D6 pending refusal (rc=$rc)"; fi

# v1.236: a rules.d fragment RENDERED by nftban is regenerated (new timestamp) by every apply,
# so it is not configuration and is not in the change set; a hand-written rules.d file is.
fresh; mkdir -p "$SB/etc/rules.d"
printf '#!/usr/sbin/nft -f\n# NFTBan X\n# Generated: T1\n# Managed by nftband - DO NOT EDIT MANUALLY\nadd chain ip nftban x\n' > "$SB/etc/rules.d/15-rendered.nft"
echo 'add chain ip nftban custom' > "$SB/etc/rules.d/50-custom.nft"
cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || true
sed -i 's/T1/T2/' "$SB/etc/rules.d/15-rendered.nft"; echo '# edited' >> "$SB/etc/rules.d/50-custom.nft"
cc 'cc_apply_begin 120' || true
if ! has "$CS" "rules.d/15-rendered.nft" && has "$CS" "./rules.d/50-custom.nft"; then
    ok "D5b rendered rules.d fragment not in the change set; a hand-written rules.d file is"
else ko "D5b rendered fragment filter: $(cut -f1 "$CS" 2>/dev/null | tr '\n' ' ')"; fi

# v1.241 BUG-COMMIT-CONFIRM-ROLLBACK-FAILED-DOCKER-HOST-SYSTEM-WHITELIST-SYNC-CONFLICT (owner criteria
# 1-5): the rebuild's whitelist sync appends OWNERSHIP-ONLY host-address lines to whitelist.d/00-system.conf
# after the arm (a container start on a Docker host). Only that difference is not a conflict: the rollback
# restores the baseline plus every ownership-only line whose address the baseline lacks (also one kept by an
# earlier rollback or synced before the arm: no loss), each address once (no duplicate). A trust line (admin session, whitelistme), a removed line, or an
# operator file (99-manual.conf) stays a conflict (D10 hold). The real classifier (nft_ipc.sh) decides.
# In-memory unit test, reserved documentation addresses, no traffic, no firewall change.
SYSWL="$SB/etc/whitelist.d/00-system.conf"; MANWL="$SB/etc/whitelist.d/99-manual.conf"
OWN1='2001:db8:5::11  # Server interface (auto-detected) (added: 2026-12-21 17:47:39 UTC)'
OWN2='192.0.2.77  # Server interface (auto-detected) (added: 2026-12-21 17:47:39 UTC)'
PRE='2001:db8:5::10  # Server interface (auto-detected) (added: 2026-12-21 17:40:00 UTC)'
wl_pending(){  # both files changed before the arm (so both are in the change set), then the apply is pending
    fresh; mkdir -p "$SB/etc/whitelist.d"
    printf '%s\n' '# NFTBan system whitelist' '127.0.0.1  # Localhost (critical)' \
        '203.0.113.9  # Admin session (--protect-session) (added: 2026-12-20 10:00:00 UTC)' \
        '192.0.2.10  # Server interface (auto-detected) (added: 2026-12-20 10:00:00 UTC)' > "$SYSWL"
    echo '198.51.100.20  # admin' > "$MANWL"
    cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || return 1
    cp "$SYSWL" "$SB/sys.base"
    # In force before the apply: everything but 198.51.100.21 ("admin 2"), which only the rebuild loads.
    printf '%s\n' 22 127.0.0.1 203.0.113.9 198.51.100.20 > "$SB/inforce"
    echo 'A=2' > "$SB/etc/conf.d/a.conf"
    echo "$PRE" >> "$SYSWL"
    echo '198.51.100.21  # admin 2' >> "$MANWL"
    arm
}
arm(){  # a pending apply as the engine leaves it after `rebuild --confirm` loaded
    cc 'cc_apply_begin 120' || return 1
    echo 'candidate-projection' > "$SB/data/state/commit-confirm/candidate-projection.nft"
    echo 'candidate-ruleset' > "$SB/data/state/commit-confirm/candidate-ruleset.nft"
    sed -i "s/^candidate_projection_sha=.*/candidate_projection_sha=$(sha256sum "$SB/data/state/commit-confirm/candidate-projection.nft" | awk '{print $1}')/" "$REC"
    ID=$(get apply_id)
}
held(){ [[ -e "$SB/data/state/commit-confirm.rollback-failed" ]]; }

# v1.241 ROLLBACK BOUNDARY (owner 2026-12-22) replaces the conflict rule for the list files: every change
# made to a list after the arm is independent and stays; only entries this apply put in force are undone.
rolled(){ [[ $rc -eq 0 && "$(get status)" == "rolled-back" && -z "$(get conflicts)" ]] && ! held; }

# (1) ownership-only lines appended after the arm stay; "admin 2" (only this apply loads it) is undone
wl_pending; printf '%s\n' "$OWN1" "$OWN2" >> "$SYSWL"; cp "$SYSWL" "$SB/sys.want"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if rolled && cmp -s "$SB/sys.want" "$SYSWL" && has_line "$SB/etc/conf.d/a.conf" "A=1" && has_line "$MANWL" "198.51.100.20  # admin" \
   && ! has "$MANWL" "admin 2" && has "$SB/cc.out" "198.51.100.21  [whitelist.d/99-manual.conf]"; then
    ok "D5c (1) host-address lines added after the arm stay; an entry only this apply loads is undone and named"
else ko "D5c (1) (rc=$rc status=$(get status) conflicts=$(get conflicts) out=$(tr '\n' ' ' < "$SB/cc.out" | cut -c1-400))"; fi

# (2) an operator entry added after the arm stays, in the file and in the kernel transaction
wl_pending; echo '198.51.100.22  # admin 3' >> "$MANWL"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if rolled && has "$MANWL" "admin 3" && ! has "$MANWL" "admin 2" && has "$SB/last_tx.nft" "add element ip nftban whitelist_ipv4 { 198.51.100.22 }"; then
    ok "D5d (2) whitelist entry added during the confirmation window stays (file and kernel transaction)"
else ko "D5d (2) (rc=$rc status=$(get status) conflicts=$(get conflicts))"; fi

# (3) a repeated or re-stamped line is not touched and no address is lost
wl_pending
printf '%s\n' '192.0.2.10  # Server interface (auto-detected) (added: 2026-12-21 18:00:00 UTC)' "$OWN1" "$OWN1" >> "$SYSWL"
cp "$SYSWL" "$SB/sys.want"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if rolled && cmp -s "$SB/sys.want" "$SYSWL"; then ok "D5h (3) system whitelist left exactly as it is, no address lost"
else ko "D5h (3) (rc=$rc status=$(get status))"; fi

# D5i no loss ACROSS rollbacks (VM finding 2026-12-21: the second rollback dropped the lines the first one
# kept, which are in the candidate but not in the baseline), and a bare maintenance line keeps its header so
# the appended copy stays ownership-only (never a trust line of unknown origin).
OWN3='2001:db8:5::12  # Server interface (auto-detected) (added: 2026-12-21 18:30:00 UTC)'
wl_pending; printf '%s\n' "$OWN1" >> "$SYSWL"
rc1=0; cc "cc_rollback $ID --auto" || rc1=$?
printf '%s\n' '# Auto-added by maintenance: 2026-12-21' '192.0.2.99' >> "$SYSWL"   # maintenance, before the next arm
echo 'A=3' > "$SB/etc/conf.d/a.conf"; arm || true   # refused on the old engine (held): the arm below reports it
printf '%s\n' "$OWN3" >> "$SYSWL"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
{ cat "$SB/sys.base"; printf '%s\n' "$PRE" "$OWN1" '# Auto-added by maintenance: 2026-12-21' '192.0.2.99' "$OWN3"; } > "$SB/sys.want"
_dups=$(sed 's/#.*//; s/[[:space:]]//g; /^$/d' "$SYSWL" | sort | uniq -d | tr '\n' ' ')
if [[ $rc1 -eq 0 && $rc -eq 0 && "$(get status)" == "rolled-back" && -z "$(get conflicts)" ]] && ! held \
   && cmp -s "$SB/sys.want" "$SYSWL" && [[ -z "$_dups" ]] && has_line "$SB/etc/conf.d/a.conf" "A=1"; then
    ok "D5i second rollback keeps the lines the first kept (no loss across rollbacks); a bare maintenance line is appended right after its header"
else ko "D5i across rollbacks (rc1=$rc1 rc=$rc status=$(get status) conflicts=$(get conflicts) dups=[$_dups] diff=$(diff "$SB/sys.want" "$SYSWL" | tr '\n' ' ' | cut -c1-200))"; fi

# (4) a management line (whitelistme / admin session) added after the arm stays
for _t in '203.0.113.50  # Current user (whitelistme on 2026-12-21)' \
          '203.0.113.51  # Admin session (enable lockout prevention) (added: 2026-12-21 18:00:00 UTC)' \
          '203.0.113.52'; do
    wl_pending; printf '%s\n' "$OWN1" "$_t" >> "$SYSWL"; cp "$SYSWL" "$SB/sys.cur"
    rc=0; cc "cc_rollback $ID --auto" || rc=$?
    if rolled && cmp -s "$SB/sys.cur" "$SYSWL" && has "$SB/last_tx.nft" "whitelist_ipv4 { ${_t%% *} }"; then
        ok "D5f (4) management line added after the arm stays: [${_t}]"
    else ko "D5f (4) [$_t] (rc=$rc status=$(get status) conflicts=$(get conflicts))"; fi
done

# (5) a line removed after the arm stays removed
wl_pending; grep -v 'Admin session' "$SYSWL" > "$SB/sys.tmp"; cat "$SB/sys.tmp" > "$SYSWL"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if rolled && cmp -s "$SB/sys.tmp" "$SYSWL"; then ok "D5g (5) a whitelist line removed after the arm stays removed"
else ko "D5g (5) (rc=$rc status=$(get status) conflicts=$(get conflicts))"; fi

# (6) the owner's timeline: ban A removed and whitelist B added BEFORE rebuild --confirm, ban C made by a
# detector AFTER it, then the automatic rollback. A stays removed, B and C stay, the setting is undone.
BL="$SB/etc/blacklist.d/99-manual.conf"
fresh; mkdir -p "$SB/etc/blacklist.d" "$SB/etc/whitelist.d"
printf '%s\n' '198.51.100.1  # A' '198.51.100.9  # other' > "$BL"; echo '198.51.100.20  # admin' > "$MANWL"
cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || true
sed -i '/# A$/d' "$BL"; echo '203.0.113.2  # B' >> "$MANWL"; echo 'A=2' > "$SB/etc/conf.d/a.conf"
printf '%s\n' 22 198.51.100.9 198.51.100.20 203.0.113.2 > "$SB/inforce"
arm; echo '198.51.100.3  # C' >> "$BL"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if rolled && ! has "$BL" "198.51.100.1 " && has "$BL" "198.51.100.3  # C" && has "$BL" "198.51.100.9" \
   && has "$MANWL" "203.0.113.2  # B" && has_line "$SB/etc/conf.d/a.conf" "A=1"; then
    ok "D5j owner timeline: removed ban stays removed, earlier whitelist entry and later ban stay, setting undone"
else ko "D5j owner timeline (rc=$rc status=$(get status) bl=$(tr '\n' ' ' < "$BL") wl=$(tr '\n' ' ' < "$MANWL"))"; fi

# (7) the apply itself drops a whitelist entry that is still in force: the rollback puts it back
fresh; mkdir -p "$SB/etc/whitelist.d"; printf '%s\n' '198.51.100.20  # admin' '198.51.100.30  # office' > "$MANWL"
cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || true
sed -i '/office/d' "$MANWL"; arm
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if rolled && has_line "$MANWL" "198.51.100.30  # office" && has "$SB/cc.out" "put back (this apply had dropped it): 198.51.100.30"; then
    ok "D5k an entry this apply dropped is put back and named"
else ko "D5k put back (rc=$rc status=$(get status) wl=$(tr '\n' ' ' < "$MANWL"))"; fi

fresh; cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || true; echo 1 > "$SB/sdrun_rc"; : > "$SB/calls.log"
rc=0; cc 'cc_apply_begin 120' || rc=$?
if [[ $rc -ne 0 && ! -e "$REC" ]] && has "$SB/cc.out" "could not be armed" && ! has "$SB/calls.log" "nft -f"; then
    ok "D7 arm failure aborts with nothing changed and no record"
else ko "D7 arm failure (rc=$rc)"; fi

fresh; cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || true; : > "$SB/data/state/commit-confirm.rollback-failed"
printf 'apply_id=X1\nstatus=rollback-failed\n' > "$REC"   # v1.242: a hold without a record has its own text
rc=0; cc 'cc_apply_begin 120' || rc=$?
if [[ $rc -ne 0 ]] && has "$SB/cc.out" "ROLLBACK FAILED"; then ok "D8 apply refused while a rollback has failed"
else ko "D8 rollback-failed refusal (rc=$rc)"; fi

# ---- confirm
fresh; stage_pending 120; ID=$(get apply_id)
rc=0; cc "cc_confirm WRONG-ID" || rc=$?
if [[ $rc -ne 0 && "$(get status)" == "pending" ]] && has "$SB/etc/generated/nftban-boot.nft" "old-projection"; then ok "D9 confirm with a wrong apply ID refused, nothing published"
else ko "D9 wrong ID (rc=$rc)"; fi
rc=0; cc "cc_confirm $ID" || rc=$?
if [[ $rc -eq 0 && "$(get status)" == "confirmed" ]] && has "$SB/etc/generated/nftban-boot.nft" "candidate-projection" \
   && has "$SB/data/state/applied/ruleset.nft" "candidate-ruleset" && has "$SB/calls.log" "systemctl stop nftban-commit-rollback-${ID}.timer"; then
    ok "D10 confirm: projection committed, status confirmed, candidate promoted to baseline, rollback unit stopped"
else ko "D10 confirm (rc=$rc status=$(get status))"; fi

fresh; stage_pending -5; ID=$(get apply_id)
rc=0; cc "cc_confirm $ID" || rc=$?
if [[ $rc -ne 0 && "$(get status)" == "pending" ]] && has "$SB/cc.out" "deadline"; then ok "D11 confirm after the deadline refused"
else ko "D11 deadline (rc=$rc)"; fi

fresh; stage_pending 120; ID=$(get apply_id); chmod a-w "$SB/etc/generated"
rc=0; cc "cc_confirm $ID" || rc=$?
chmod u+w "$SB/etc/generated"
if [[ $(id -u) -eq 0 ]]; then
    echo "  [NOT_EXECUTED] D12 publication failure (root ignores the read-only directory)"
elif [[ $rc -ne 0 && "$(get status)" == "pending" && -z "$(get confirm_requested)" ]] && has "$SB/etc/generated/nftban-boot.nft" "old-projection"; then
    ok "D12 publication failure -> confirm FAILS, apply stays pending, recorded confirm withdrawn, rollback stays armed"
else ko "D12 publication failure (rc=$rc status=$(get status))"; fi

# ---- crash after commit point (confirm recorded for this apply ID, then the rename)
fresh; stage_pending 120; ID=$(get apply_id)
sed -i "s/^confirm_requested=.*/confirm_requested=$ID/" "$REC"
cp "$SB/data/state/commit-confirm/candidate-projection.nft" "$SB/etc/generated/nftban-boot.nft"
: > "$SB/calls.log"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if [[ "$(get status)" == "confirmed" ]] && ! has "$SB/calls.log" "nft -f" && has_line "$SB/etc/conf.d/a.conf" "A=2"; then
    ok "D13 crash after the commit point: rollback COMPLETES the confirm, no rollback"
else ko "D13 crash completion (status=$(get status))"; fi

# ---- owner 2026-10-07: an identical projection is NOT proof of a confirm.
# The candidate's boot projection is byte-identical to the baseline's while the
# config differs, and nobody confirmed: the deadline rollback must roll back.
fresh; stage_pending 120; ID=$(get apply_id)
cp "$SB/etc/generated/nftban-boot.nft" "$SB/data/state/commit-confirm/candidate-projection.nft"
sed -i "s/^candidate_projection_sha=.*/candidate_projection_sha=$(sha256sum "$SB/etc/generated/nftban-boot.nft" | awk '{print $1}')/" "$REC"
: > "$SB/calls.log"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if [[ "$(get status)" == "rolled-back" ]] && has "$SB/calls.log" "nft -f" && has_line "$SB/etc/conf.d/a.conf" "A=1"; then
    ok "D13b identical projection, no confirm recorded -> ROLLED BACK (not completed as confirmed)"
else ko "D13b identical projection (status=$(get status))"; fi

# ---- confirm recorded, crash BEFORE the rename (projection still the old one)
fresh; stage_pending 120; ID=$(get apply_id)
sed -i "s/^confirm_requested=.*/confirm_requested=$ID/" "$REC"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if [[ "$(get status)" == "rolled-back" ]] && has_line "$SB/etc/conf.d/a.conf" "A=1"; then
    ok "D13c confirm recorded, commit point not reached -> ROLLED BACK"
else ko "D13c pre-commit crash (status=$(get status))"; fi

# ---- rollback
fresh; stage_pending 120; ID=$(get apply_id)
echo 'NEW=edited-after-apply' > "$SB/etc/conf.d/new.conf"       # independent later edit
: > "$SB/calls.log"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
# Owner 2026-10-07: an unresolved conflict is an INCOMPLETE rollback -> D10 hold: kernel
# at the baseline, writers held (marker), no daemon restart, reason recorded, alarm.
if [[ $rc -ne 0 && "$(get status)" == "rollback-failed" && -e "$SB/data/state/commit-confirm.rollback-failed" ]] \
   && [[ "$(get error)" == *"unresolved conflicts"*"conf.d/new.conf"* ]] && has "$SB/calls.log" "auth.crit" \
   && ! has "$SB/calls.log" "restart nftband"; then
    ok "D14 unresolved conflict -> rollback INCOMPLETE: D10 hold (marker, reason, alarm), no daemon restart"
else ko "D14 conflict hold (rc=$rc status=$(get status) error=$(get error))"; fi
if has_line "$SB/etc/conf.d/a.conf" "A=1" && [[ -f "$SB/etc/ports.d/00-ssh.conf" ]]; then ok "D15 change set restored (modified file reverted, removed file restored)"
else ko "D15 change set restore"; fi
if has_line "$SB/etc/conf.d/new.conf" "NEW=edited-after-apply" && [[ "$(get conflicts)" == *"conf.d/new.conf"* ]]; then
    ok "D16 a file edited after the apply is left untouched and listed as a conflict"
else ko "D16 conflict handling (conflicts=$(get conflicts))"; fi
if has_line "$SB/etc/conf.d/untouched.conf" "KEEP=1"; then ok "D17 files outside the change set untouched"
else ko "D17 outside file changed"; fi
T="$SB/last_tx.nft"
if has "$T" "delete table ip nftban" && has "$T" "delete table ip6 nftban" && ! grep -E 'delete table (inet|ip|ip6|arp|bridge|netdev) [^n]|labforeign|flush ruleset' "$T" >/dev/null; then
    ok "D18 one kernel transaction, deleting ONLY ip/ip6 nftban (foreign tables never in it)"
else ko "D18 transaction scope: $(tr '\n' ';' < "$T" 2>/dev/null)"; fi
if has "$T" "set s"; then ok "D19 transaction reloads the exact pre-apply NFTBan tables"
else ko "D19 snapshot not reloaded"; fi

# ---- the operator resolves the conflict (new.conf did not exist in the baseline) and retries
rm -f "$SB/etc/conf.d/new.conf"; : > "$SB/calls.log"
rc=0; cc "cc_rollback $ID" || rc=$?
if [[ $rc -eq 0 && "$(get status)" == "rolled-back" && ! -e "$SB/data/state/commit-confirm.rollback-failed" && -z "$(get conflicts)" ]] \
   && has "$SB/calls.log" "restart nftband"; then
    ok "D16b resolved file + retry -> rolled back, hold released, daemon restarted"
else ko "D16b resolve + retry (rc=$rc status=$(get status) conflicts=$(get conflicts))"; fi

# ---- no conflict: the rollback completes and the daemon re-reads the restored config
fresh; stage_pending 120; ID=$(get apply_id); : > "$SB/calls.log"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if [[ $rc -eq 0 && "$(get status)" == "rolled-back" && ! -e "$SB/data/state/commit-confirm.rollback-failed" ]] && has "$SB/calls.log" "restart nftband"; then
    ok "D14b no conflict -> rolled back, daemon restarted"
else ko "D14b plain rollback (rc=$rc status=$(get status))"; fi
# v1.241: the stored whitelist is written exactly once, after the accepted transaction and before the daemon
# restarts; a failure is logged only. Not at --boot, and not while a whitelist.d file is in conflict.
printf '#!/usr/bin/env bash\necho "timeout $*" >> "$SBX/calls.log"; echo "no netlink"; exit 1\n' > "$STUB/timeout"; chmod +x "$STUB/timeout"
WX='ruleset whitelist-exact --stored'
fresh; stage_pending 120; ID=$(get apply_id); : > "$SB/calls.log"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if [[ $rc -eq 0 && "$(get status)" == "rolled-back" && $(grep -c -- "^timeout .*$WX" "$SB/calls.log") -eq 1 ]] \
   && awk '/^nft -f /{f=NR} /^timeout .*whitelist-exact/{w=NR} /restart nftband/{r=NR} END{exit !(f<w && w<r)}' "$SB/calls.log" \
   && has "$SB/calls.log" "whitelist not written exactly (no netlink)" && ! has "$SB/cc.out" "whitelist not written"; then
    ok "D14x exact whitelist write: once, after the transaction, before the daemon; its failure is logged only"
else ko "D14x exact whitelist write (rc=$rc status=$(get status)): $(tr '\n' ' ' < "$SB/calls.log" | cut -c1-400)"; fi
fresh; stage_pending 120; ID=$(get apply_id); echo 1 > "$SB/nft_f_rc"; : > "$SB/calls.log"
cc "cc_rollback $ID --auto" || true; a=$(grep -c -- "$WX" "$SB/calls.log" || true)
fresh; stage_pending 120; ID=$(get apply_id); : > "$SB/calls.log"
cc "cc_rollback $ID --boot" || true; b=$(grep -c -- "$WX" "$SB/calls.log" || true)
cc '_cc_whitelist_exact "conf.d/a.conf,whitelist.d/99-manual.conf"' || true; c=$(grep -c -- "$WX" "$SB/calls.log" || true)
cc '_cc_whitelist_exact "conf.d/a.conf"' || true; d=$(grep -c -- "$WX" "$SB/calls.log" || true)
if [[ "$a $b $c $d" == "0 0 0 1" ]]; then ok "D14y no exact write after a refused transaction, at --boot, or with a whitelist.d conflict"
else ko "D14y exact write calls: refused=$a boot=$b conflict=$c control=$d (want 0 0 0 1)"; fi
rm -f "$STUB/timeout"
fresh; stage_pending 120; ID=$(get apply_id); : > "$SB/calls.log"; rc=0; cc "cc_rollback $ID --auto" || rc=$?
# Faithful restore = content AND metadata (owner 2026-10-07)
m_a=$(stat -c %a "$SB/etc/conf.d/a.conf" 2>/dev/null); m_p=$(stat -c %a "$SB/etc/ports.d/00-ssh.conf" 2>/dev/null)
if [[ "$m_a" == 640 && "$m_p" == 600 ]]; then ok "D14m restored files keep their original mode (modified 0640, removed-then-restored 0600)"
else ko "D14m restored modes (a.conf=$m_a ports=$m_p, expected 640/600)"; fi
if [[ $(id -u) -eq 0 ]]; then
    o_a=$(stat -c %u:%g "$SB/etc/conf.d/a.conf" 2>/dev/null)
    [[ "$o_a" == 0:65534 ]] && ok "D14o restored file keeps its original owner/group (0:65534)" || ko "D14o restored ownership ($o_a, expected 0:65534)"
else
    echo "  [NOT_EXECUTED] D14o ownership preservation (needs root; run the suite as root on a lab host)"
fi
d_b=$(stat -c %a "$SB/data/state/applied" 2>/dev/null); d_w=$(stat -c %a "$SB/data/state/commit-confirm" 2>/dev/null)
if [[ "$d_b" == 700 && "$d_w" == 700 ]]; then ok "D14d backup dirs root-only: applied/ and commit-confirm/ are 0700"
else ko "D14d backup dir modes (applied=$d_b commit-confirm=$d_w, expected 700/700)"; fi

# ---- D10: failed transaction
fresh; stage_pending 120; ID=$(get apply_id); echo 1 > "$SB/nft_f_rc"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if [[ $rc -ne 0 && "$(get status)" == "rollback-failed" && -e "$SB/data/state/commit-confirm.rollback-failed" ]] \
   && [[ -n "$(get kernel)" ]] && [[ -d "$SB/data/state/applied" && -f "$SB/data/state/commit-confirm/kernel-before.nft" ]]; then
    ok "D20 failed rollback: KEEP + ALARM (status, marker, kernel fact recorded, artifacts kept)"
else ko "D20 failed rollback (rc=$rc status=$(get status))"; fi
if [[ "$(get kernel)" == *"candidate still active"* ]]; then ok "D21 kernel state VERIFIED and reported (candidate still active)"
else ko "D21 kernel fact: $(get kernel)"; fi
if [[ $(grep -c '^nft delete' "$SB/calls.log") -eq 0 ]]; then ok "D22 no NFTBan table deleted outside the (failed) transaction"
else ko "D22 extra delete issued"; fi
: > "$SB/calls.log"
rc=0; cc "cc_abandon $ID" || rc=$?
if [[ $rc -eq 0 && ! -e "$SB/data/state/commit-confirm.rollback-failed" && "$(get status)" == "abandoned" ]]; then ok "D23 abandon clears the marker"
else ko "D23 abandon (rc=$rc)"; fi
# v1.241 (RC1 pre-staging O4/O2): an abandoned apply is resolved: its retry timers are stopped and the
# failed state of its rollback units cleared (both used to stay until a manual systemctl call).
if has "$SB/calls.log" "systemctl stop nftban-commit-rollback-${ID}.timer" && has "$SB/calls.log" "nftban-commit-rollback-${ID}-retry5.timer" \
   && has "$SB/calls.log" "systemctl reset-failed nftban-commit-rollback-${ID}.service" \
   && has "$SB/calls.log" "systemctl reset-failed nftban-commit-rollback-${ID}-retry5.service"; then
    ok "D23b abandon stops the apply's remaining retry timers and clears its failed rollback units"
else ko "D23b abandon timers/units: $(grep -c '^systemctl' "$SB/calls.log") systemctl calls"; fi

# ---- boot mode
fresh; stage_pending 120; : > "$SB/calls.log"
rc=0; cc 'cc_boot' || rc=$?
if [[ "$(get status)" == "rolled-back" ]] && ! has "$SB/calls.log" "nft -f" && has_line "$SB/etc/conf.d/a.conf" "A=1"; then
    ok "D24 boot mode: config rolled back, no nft call (old projection already loaded)"
else ko "D24 boot mode (status=$(get status))"; fi

# ---- D10 after a reboot: the alarm is raised again, nothing is changed
fresh; stage_pending 120; ID=$(get apply_id); echo 1 > "$SB/nft_f_rc"
cc "cc_rollback $ID --auto" >/dev/null 2>&1 || true
: > "$SB/calls.log"; cp -p "$REC" "$SB/rec.before"
rc=0; cc 'cc_boot' || rc=$?
if [[ $rc -eq 0 ]] && has "$SB/calls.log" "auth.crit" && has "$SB/cc.out" "ROLLBACK FAILED" \
   && ! has "$SB/calls.log" "nft -f" && cmp -s "$REC" "$SB/rec.before" \
   && [[ -e "$SB/data/state/commit-confirm.rollback-failed" ]]; then
    ok "D25 boot after a failed rollback: alarm raised again (auth.crit), no nft call, record and marker unchanged"
else
    ko "D25 boot after a failed rollback (rc=$rc crit=$(has "$SB/calls.log" auth.crit && echo y || echo n) out=$(has "$SB/cc.out" "ROLLBACK FAILED" && echo y || echo n) nft=$(has "$SB/calls.log" "nft -f" && echo y || echo n) rec_same=$(cmp -s "$REC" "$SB/rec.before" && echo y || echo n) marker=$([[ -e "$SB/data/state/commit-confirm.rollback-failed" ]] && echo y || echo n))"
    sed 's/^/      cc.out| /' "$SB/cc.out"
fi

# D30 (audit H2, 2026-10-08): the SAME reboot, through the command the boot unit really runs
# (install/systemd/nftban-commit-confirm-boot.service ExecStart), not cc_boot called directly.
UNIT="$REPO_ROOT/install/systemd/nftban-commit-confirm-boot.service"
fresh; stage_pending 120; ID=$(get apply_id); echo 1 > "$SB/nft_f_rc"
cc "cc_rollback $ID --auto" >/dev/null 2>&1 || true
: > "$SB/calls.log"; cp -p "$REC" "$SB/rec.before"; rc=0
env -i PATH="$STUB:/usr/bin:/bin" SBX="$SB" HOME="$SB" \
    NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_RUN_DIR="$SB/run" NFTBAN_WRITERS_DIR="$SB/run" NFTBAN_LIB_DIR="$LIBDIR" \
    CC_TRUST_UID="$(id -u)" CC_TRUST_TOP="$SB" \
    bash -c 'source "$1/cli/cmd_firewall.sh" >/dev/null 2>&1; nftban_cmd_firewall rollback --boot' _ "$LIBDIR" > "$SB/cc.out" 2>&1 || rc=$?
if grep -qxF 'ExecStart=/usr/sbin/nftban firewall rollback --boot' "$UNIT" \
   && [[ -e "$SB/data/state/commit-confirm.rollback-failed" && "$(get status)" == "rollback-failed" ]] \
   && has "$SB/cc.out" "ROLLBACK FAILED" && ! has "$SB/calls.log" "nft -f"; then
    ok "D30 boot unit command (firewall rollback --boot) after a failed rollback: D10 KEPT (marker + status), alarm raised, no nft call"
else ko "D30 boot unit path (rc=$rc status=$(get status) marker=$([[ -e "$SB/data/state/commit-confirm.rollback-failed" ]] && echo y || echo n) alarm=$(has "$SB/cc.out" "ROLLBACK FAILED" && echo y || echo n))"; fi

# ---- recovery.conf SSH probe (pre-v1.235 nftban-apply behaviour, restored 2026-10-07)
probe() { env -i PATH="/usr/bin:/bin" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_LIB_DIR="$LIBDIR" "$@" \
    bash -c 'source "$1" >/dev/null 2>&1; cc_ssh_probe' _ "$CC" >/dev/null 2>&1; }
fresh
# a free local port: bind to 0, read it, release it (nothing listens there afterwards)
_free=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()' 2>/dev/null || echo 1)
rc=0; probe NFTBAN_SSH_TEST_PORT="$_free" || rc=$?
[[ $rc -ne 0 ]] && ok "D26 SSH probe FAILS when nothing accepts on 127.0.0.1:<port>" || ko "D26 probe passed on a closed port ($_free)"
rc=0; probe NFTBAN_SSH_TEST_BEFORE_APPLY=false NFTBAN_SSH_TEST_PORT="$_free" || rc=$?
[[ $rc -eq 0 ]] && ok "D27 SSH probe disabled (NFTBAN_SSH_TEST_BEFORE_APPLY=false) -> no rollback trigger" || ko "D27 disabled probe returned $rc"
if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import socket,time;s=socket.socket();s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);s.bind(("127.0.0.1",0));s.listen(5);open("'"$SB"'/lport","w").write(str(s.getsockname()[1]));time.sleep(20)' &
    _lp=$!; for _i in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$SB/lport" ]] && break; sleep 0.2; done
    rc=0; probe NFTBAN_SSH_TEST_PORT="$(cat "$SB/lport" 2>/dev/null)" || rc=$?
    kill "$_lp" 2>/dev/null || true; wait "$_lp" 2>/dev/null || true
    [[ $rc -eq 0 ]] && ok "D28 SSH probe PASSES when a listener accepts on 127.0.0.1:<port>" || ko "D28 probe failed on a listening port"
else
    echo "  [NOT_EXECUTED] D28 listening-port arm (python3 not available)"
fi

# D31 (audit K1, 2026-10-08): confirm and rollback publish the boot projection through the ONE
# publication authority (owner of mode, owner and SELinux type), never a bare cp+mv.
fresh; stage_pending 120; ID=$(get apply_id); : > "$SB/calls.log"
cc "cc_confirm $ID" >/dev/null 2>&1 || true
_d31a=$(grep -c "^publish $SB/etc/generated/nftban-boot.nft$" "$SB/calls.log" || true)
fresh; stage_pending 120; ID=$(get apply_id); echo 'drifted-projection' > "$SB/etc/generated/nftban-boot.nft"; : > "$SB/calls.log"
cc "cc_rollback $ID --auto" >/dev/null 2>&1 || true
_d31b=$(grep -c "^publish $SB/etc/generated/nftban-boot.nft$" "$SB/calls.log" || true)
if [[ "$_d31a" -ge 1 && "$_d31b" -ge 1 ]]; then ok "D31 confirm and rollback publish the boot projection through the publication authority"
else ko "D31 publication authority (confirm=$_d31a rollback=$_d31b)"; fi

# D32 (audit K1-a, 2026-10-08): a baseline projection that cannot be republished during the rollback
# is an INCOMPLETE rollback: D10 hold (status rollback-failed, marker), rc != 0 — never "rolled-back".
fresh; stage_pending 120; ID=$(get apply_id); echo 'drifted-projection' > "$SB/etc/generated/nftban-boot.nft"; : > "$SB/calls.log"
rc=0; cc "_firewall_publish_conf(){ echo \"publish-FAILED \$2\" >> \"\$SBX/calls.log\"; return 1; }; cc_rollback $ID --auto" || rc=$?
if [[ $rc -ne 0 && "$(get status)" == "rollback-failed" && -e "$SB/data/state/commit-confirm.rollback-failed" ]] \
   && has "$SB/calls.log" "publish-FAILED" && has "$SB/cc.out" "NOT republished"; then
    ok "D32 projection republish fails during rollback -> D10 hold (rollback-failed, marker), rc != 0"
else ko "D32 projection republish failure (rc=$rc status=$(get status) marker=$([[ -e "$SB/data/state/commit-confirm.rollback-failed" ]] && echo y || echo n))"; fi

# v1.241 row 1313 (owner 2026-12-20): a restore that does not reproduce the baseline metadata is
# NOT a successful rollback. A `cp` that loses the mode (what a confined unit without the group did
# to the group) -> D10 hold, the exact difference and the repair; repair + retry re-verifies and
# completes. The rollback units and the boot unit carry the nftban group.
fresh; stage_pending 120; ID=$(get apply_id); : > "$SB/calls.log"
cat > "$STUB/cp" <<'EOF'
#!/usr/bin/env bash
# row 1313 stand-in: copies the content but not the metadata, and fails like cp -p without CAP_CHOWN
a=(); for x in "$@"; do [[ "$x" == -pf ]] && x=-f; a+=("$x"); done
/bin/cp "${a[@]}" || exit $?
chmod 0666 "${a[-1]}"; echo "cp: failed to preserve ownership for '${a[-1]}': Operation not permitted" >&2; exit 1
EOF
chmod +x "$STUB/cp"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
rm -f "$STUB/cp"
if [[ $rc -ne 0 && "$(get status)" == "rollback-failed" && -e "$SB/data/state/commit-confirm.rollback-failed" ]] \
   && [[ "$(get error)" == *"restored with a difference from the baseline"*"ports.d/00-ssh.conf: copy reported: cp: failed to preserve ownership"* ]] \
   && [[ "$(get error)" == *"mode/owner 666 "*"(baseline 600 "* ]] && has "$SB/calls.log" "auth.crit" && ! has "$SB/calls.log" "restart nftband" \
   && [[ "$(get restore_diff)" == *"ports.d/00-ssh.conf"* && -z "$(get conflicts)" ]] \
   && has "$SB/cc.out" "chmod 600 '$SB/etc/ports.d/00-ssh.conf'" && has "$SB/cc.out" "then: nftban firewall rollback $ID"; then
    ok "D33 restore with a metadata difference -> rollback INCOMPLETE (D10 hold, alarm), exact difference + repair command"
else ko "D33 metadata difference (rc=$rc status=$(get status) error=$(get error))"; fi
rc=0; cc "cc_rollback $ID" || rc=$?
if [[ $rc -ne 0 && "$(get status)" == "rollback-failed" && "$(get error)" == *"mode/owner 666"* ]] && ! has "$SB/calls.log" "reset-failed"; then
    ok "D33b retry WITHOUT the repair still fails: a file at the baseline content is re-verified (never silently clean)"
else ko "D33b retry without repair (rc=$rc status=$(get status) error=$(get error))"; fi
chmod 0600 "$SB/etc/ports.d/00-ssh.conf"; chmod 0640 "$SB/etc/conf.d/a.conf"; : > "$SB/calls.log"
rc=0; cc "cc_rollback $ID" || rc=$?
if [[ $rc -eq 0 && "$(get status)" == "rolled-back" && ! -e "$SB/data/state/commit-confirm.rollback-failed" ]] && has "$SB/calls.log" "restart nftband" \
   && [[ -z "$(get error)" && -z "$(get restore_diff)" ]] && has "$SB/calls.log" "systemctl reset-failed nftban-commit-rollback-${ID}.service"; then
    ok "D33c the repair + retry -> rolled back, hold released, no stale error or difference left in the record, failed rollback units cleared"
else ko "D33c repair + retry (rc=$rc status=$(get status) error=$(get error))"; fi
fresh; stage_pending 120
if [[ $(grep -c '^systemd-run --quiet --property=SupplementaryGroups=nftban --unit=nftban-commit-rollback-' "$SB/calls.log") -eq 6 ]] \
   && grep -qx 'SupplementaryGroups=nftban' "$REPO_ROOT/install/systemd/nftban-commit-confirm-boot.service"; then
    ok "D34 the deadline rollback, its 5 retries and the boot unit run with the nftban group (re-created files keep root:nftban)"
else ko "D34 rollback units group ($(grep -c 'SupplementaryGroups=nftban' "$SB/calls.log") of 6 arm calls)"; fi

# D35 (v1.241 row 1316): staging the candidate under EL's publication authority. The REAL
# _firewall_publish_conf verifies the type nftban_nftables_conf_t, which only the boot path is
# labelled with; any other path is refused. The stand-in refuses exactly that way. The REAL
# boot_projection.sh renders and validates (nft -c stubbed).
fresh; stage_pending 120
rm -f "$SB/data/state/commit-confirm/candidate-projection.nft"
# A minimal candidate the emergency ruleset (E1, v1.241) can be rendered from: both families with
# ssh_ports and the whitelist set.
printf '%s\n' '#!/usr/sbin/nft -f' \
    'table ip nftban {' '    set ssh_ports {' '        type inet_service' '    }' '    set whitelist_ipv4 {' '        type ipv4_addr' '        flags interval' '    }' '}' \
    'table ip6 nftban {' '    set ssh_ports {' '        type inet_service' '    }' '    set whitelist_ipv6 {' '        type ipv6_addr' '        flags interval' '    }' '}' > "$SB/cand.nft"
rc=0; cc '_firewall_publish_conf(){ case "$2" in */generated/nftban-boot.nft) mv -f "$1" "$2" ;; *) echo "ERROR: $2 has SELinux type nftban_var_lib_t, expected nftban_nftables_conf_t" >&2; return 1 ;; esac; }
    CC_APPLY_ID="'"$(get apply_id)"'"; cc_apply_loaded "'"$SB"'/cand.nft"' || rc=$?
_stg="$SB/data/state/commit-confirm/candidate-projection.nft"
if [[ $rc -eq 0 ]] && has "$_stg" "table ip nftban" && [[ "$(get candidate_projection_sha)" == "$(sha256sum "$_stg" 2>/dev/null | awk '{print $1}')" ]] \
   && has "$SB/cc.out" "nftban firewall confirm $(get apply_id)" && [[ "$(cat "$SB/etc/generated/nftban-boot.nft")" == old-projection ]] \
   && [[ ! -e "$SB/etc/generated/nftban-emergency.nft" ]] && ! compgen -G "$SB/data/state/commit-confirm/nftban-emergency.nft*" >/dev/null; then
    ok "D35 the candidate is staged under EL's type check (the boot type is asserted at confirm), the apply ID and confirm command are printed, the boot projection and E1 are untouched (no E1 staged)"
else ko "D35 staging under the EL publication authority (rc=$rc; $(tail -2 "$SB/cc.out" | tr '\n' '|'))"; fi
FW="$LIBDIR/cli/cmd_firewall.sh"
_blk=$(grep -n -A6 'if ! cc_apply_loaded "\$load_conf"; then' "$FW" || true)
if [[ "$_blk" == *'cc_rollback "${CC_APPLY_ID}" --auto'* && "$_blk" == *'return 3'* ]] && ! grep -q 'could not be staged; confirm will fail' "$FW"; then
    ok "D35b a candidate that cannot be staged is rolled back at once and the rebuild fails (never PENDING without an apply ID)"
else ko "D35b staging failure handling in cmd_firewall.sh"; fi

# D29 (audit H1, 2026-10-08): a PLAIN rebuild during a pending window (also enable, installer,
# autoheal: they all reach this call) must not re-record the applied baseline, or the timed
# rollback would "restore" the unconfirmed change. Runs the REAL cmd_firewall.sh baseline step.
fwbase(){  # loaded_file
    local rc=0
    env -i PATH="$STUB:/usr/bin:/bin" SBX="$SB" HOME="$SB" \
        NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_RUN_DIR="$SB/run" NFTBAN_WRITERS_DIR="$SB/run" NFTBAN_LIB_DIR="$LIBDIR" \
        CC_TRUST_UID="$(id -u)" CC_TRUST_TOP="$SB" \
        bash -c 'source "$1/cli/cmd_firewall.sh" >/dev/null 2>&1; _firewall_rebuild_record_baseline "$2"' _ "$LIBDIR" "$1" > "$SB/fw.out" 2>&1 || rc=$?
    return "$rc"
}
fresh; stage_pending 600
echo 'plain-rebuild-ruleset' > "$SB/plain.nft"
rc=0; fwbase "$SB/plain.nft" || rc=$?
if [[ $rc -eq 0 && "$(get status)" == "pending" && "$(cat "$SB/data/state/applied/ruleset.nft" 2>/dev/null)" == "baseline-ruleset" ]] && has "$SB/fw.out" "pending confirmation"; then
    ok "D29 plain rebuild during a pending apply KEEPS the applied baseline (the rollback still returns to it)"
else ko "D29 baseline during pending (rc=$rc status=$(get status) baseline=$(cat "$SB/data/state/applied/ruleset.nft" 2>/dev/null))"; fi
fresh; cc 'cc_record_applied_baseline "'"$SB"'/loaded.nft"' || true
rc=0; fwbase "$SB/plain.nft" || rc=$?
if [[ $rc -eq 0 && "$(cat "$SB/data/state/applied/ruleset.nft" 2>/dev/null)" == "plain-rebuild-ruleset" ]]; then
    ok "D29b control: with nothing pending, a plain rebuild records its ruleset as the applied baseline"
else ko "D29b baseline without pending (rc=$rc baseline=$(cat "$SB/data/state/applied/ruleset.nft" 2>/dev/null))"; fi

# ---- v1.241 GAP-1 (owner 2026-12-15): the stored choice overrides every automatic decision.
# A pending apply while NFTBan is DISABLED (or the choice is invalid): the boot unit, the deadline
# timer and a manual retry change NOTHING (no nft call, no projection published, config as applied,
# status pending, evidence kept) and record the deferral; `nftban enable` decides it first.
switch(){ mkdir -p "$SB/etc/conf.d"; printf 'NFTBAN_ENABLED=%s\n' "$1" > "$SB/etc/conf.d/services.conf"; }
unchanged(){  # nothing loaded, nothing published, the change set still applied, evidence kept
    [[ "$(get status)" == "pending" ]] && ! has "$SB/calls.log" "nft -f" && ! has "$SB/calls.log" "publish " \
        && has_line "$SB/etc/conf.d/a.conf" "A=2" && [[ -f "$SB/etc/conf.d/new.conf" ]] \
        && has_line "$SB/etc/generated/nftban-boot.nft" "inert-projection" \
        && [[ -d "$SB/data/state/applied" && -f "$SB/data/state/commit-confirm/changeset" ]] \
        && [[ ! -e "$SB/data/state/commit-confirm.rollback-failed" ]]
}
fresh; stage_pending 120; ID=$(get apply_id); switch '"false"'
echo 'inert-projection' > "$SB/etc/generated/nftban-boot.nft"; : > "$SB/calls.log"; rc=0
env -i PATH="$STUB:/usr/bin:/bin" SBX="$SB" HOME="$SB" \
    NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_RUN_DIR="$SB/run" NFTBAN_WRITERS_DIR="$SB/run" NFTBAN_LIB_DIR="$LIBDIR" \
    CC_TRUST_UID="$(id -u)" CC_TRUST_TOP="$SB" \
    bash -c 'source "$1/cli/cmd_firewall.sh" >/dev/null 2>&1; nftban_cmd_firewall rollback --boot' _ "$LIBDIR" > "$SB/cc.out" 2>&1 || rc=$?
if [[ $rc -eq 0 ]] && unchanged && [[ "$(get deferred)" == *"NFTBan off"* && -n "$(get deferred_at)" ]] \
   && has "$SB/calls.log" "auth.warning" && has "$SB/cc.out" "NOT decided"; then
    ok "D40 boot unit command, NFTBan DISABLED, apply pending: nothing loaded/published/restored, pending + evidence kept, deferral recorded"
else ko "D40 boot while disabled (rc=$rc status=$(get status) deferred=$(get deferred) nft=$(has "$SB/calls.log" "nft -f" && echo y || echo n) publish=$(has "$SB/calls.log" "publish " && echo y || echo n))"; fi

fresh; stage_pending 120; ID=$(get apply_id); switch '"false"'
echo 'inert-projection' > "$SB/etc/generated/nftban-boot.nft"; : > "$SB/calls.log"
rc=0; cc "cc_rollback $ID --auto" || rc=$?
if [[ $rc -eq 0 ]] && unchanged && ! has "$SB/calls.log" "restart nftband"; then
    ok "D41 deadline timer (--auto) while DISABLED: no kernel transaction, no projection, no daemon restart, rc 0"
else ko "D41 auto while disabled (rc=$rc status=$(get status))"; fi
rc=0; cc "cc_rollback $ID" || rc=$?
if [[ $rc -ne 0 ]] && unchanged && has "$SB/cc.out" "'nftban enable' decides it first"; then
    ok "D42 manual rollback while DISABLED: refused (rc != 0), nothing changed, the next step named"
else ko "D42 manual while disabled (rc=$rc status=$(get status))"; fi

fresh; stage_pending 120; ID=$(get apply_id); switch 'maybe'
echo 'inert-projection' > "$SB/etc/generated/nftban-boot.nft"; : > "$SB/calls.log"
rc=0; cc 'cc_boot' || rc=$?
if [[ $rc -eq 0 ]] && unchanged && [[ "$(get deferred)" == *"NFTBan invalid"* ]]; then
    ok "D43 INVALID stored choice is never read as on: boot decision deferred, nothing changed"
else ko "D43 invalid switch (rc=$rc status=$(get status) deferred=$(get deferred))"; fi

# Enable decides it: --enable = configuration change set only (enable renders/loads afterwards).
rc=0; cc "cc_rollback $ID --enable" || rc=$?
if [[ $rc -eq 0 && "$(get status)" == "rolled-back" ]] && has_line "$SB/etc/conf.d/a.conf" "A=1" && [[ ! -f "$SB/etc/conf.d/new.conf" ]] \
   && ! has "$SB/calls.log" "nft -f" && ! has "$SB/calls.log" "publish " && ! has "$SB/calls.log" "restart nftband" \
   && [[ "$(get deferred)" == *"decided by enable"* ]]; then
    ok "D44 --enable decides the deferred apply: change set rolled back, no kernel transaction, no projection, no daemon restart"
else ko "D44 enable decision (rc=$rc status=$(get status) deferred=$(get deferred))"; fi

# The real enable entry (lib/service_control.sh nftban_enable_all) decides it BEFORE anything else:
# the step after the decision (conflict resolution) is replaced by a marker that stops enable there.
en(){  # run nftban_enable_all up to the firewall-conflict step
    local rc=0
    env -i PATH="$STUB:/usr/bin:/bin" SBX="$SB" HOME="$SB" \
        NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_RUN_DIR="$SB/run" NFTBAN_WRITERS_DIR="$SB/run" NFTBAN_LIB_DIR="$LIBDIR" \
        CC_TRUST_UID="$(id -u)" CC_TRUST_TOP="$SB" \
        bash -c 'source "$1/lib/service_control.sh" >/dev/null 2>&1; set +e
            _firewall_publish_conf(){ echo "publish $2" >> "$SBX/calls.log"; mv -f "$1" "$2"; }
            _nftban_enable_refuse_beside_firewall(){ return 0; }; _nftban_enable_refuse_foreign_rules(){ return 0; }; nftban(){ :; }
            _nftban_auto_whitelist_system_ip(){ echo "REACHED-NEXT-STEP"; exit 1; }
            nftban_enable_all' _ "$LIBDIR" > "$SB/en.out" 2>&1 || rc=$?
    return "$rc"
}
if [[ $(id -u) -eq 0 ]] && ! grep -qw 'nftban=disabled' /proc/cmdline 2>/dev/null; then
    fresh; stage_pending 120; ID=$(get apply_id); switch '"false"'; : > "$SB/calls.log"
    en || true
    if [[ "$(get status)" == "rolled-back" ]] && has_line "$SB/etc/conf.d/a.conf" "A=1" && has "$SB/en.out" "left pending while NFTBan was disabled" \
       && has "$SB/en.out" "REACHED-NEXT-STEP" && ! has "$SB/calls.log" "nft -f"; then
        ok "D45 nftban enable (stored choice off): the pending apply is decided FIRST, then enable continues"
    else ko "D45 enable reconciliation (status=$(get status)): $(tr '\n' ' ' < "$SB/en.out" | cut -c1-300)"; fi
    fresh; stage_pending 120; ID=$(get apply_id); switch '"false"'
    echo 'NEW=edited-after-apply' > "$SB/etc/conf.d/new.conf"; : > "$SB/calls.log"
    rc=0; en || rc=$?
    if [[ $rc -ne 0 && "$(get status)" == "rollback-failed" ]] && has "$SB/en.out" "could not be decided; nothing was enabled" \
       && ! has "$SB/en.out" "REACHED-NEXT-STEP"; then
        ok "D46 enable whose decision fails (conflict): REFUSED before any other step, D10 hold"
    else ko "D46 enable with a failing decision (rc=$rc status=$(get status)): $(tr '\n' ' ' < "$SB/en.out" | cut -c1-300)"; fi
    fresh; stage_pending 120; ID=$(get apply_id); switch '"true"'; : > "$SB/calls.log"
    en || true
    if [[ "$(get status)" == "pending" ]] && has_line "$SB/etc/conf.d/a.conf" "A=2" && has "$SB/en.out" "REACHED-NEXT-STEP" \
       && ! has "$SB/en.out" "left pending while NFTBan was disabled"; then
        ok "D47 control: enable re-run while ENABLED never touches an apply inside its grace window"
    else ko "D47 enable while enabled (status=$(get status))"; fi
else
    echo "  [NOT_EXECUTED] D45-D47 nftban enable entry (needs root and no kernel bypass; run as root on a lab host)"
fi

# Control: switch ON, the boot decision is unchanged (D24 behaviour).
fresh; stage_pending 120; switch '"true"'; : > "$SB/calls.log"
rc=0; cc 'cc_boot' || rc=$?
if [[ "$(get status)" == "rolled-back" && -z "$(get deferred)" ]] && ! has "$SB/calls.log" "nft -f"; then
    ok "D48 control: stored choice ON -> the boot decision runs as before (rolled back, nothing deferred)"
else ko "D48 boot with switch on (status=$(get status) deferred=$(get deferred))"; fi
# Kernel bypass: the boot unit never starts under nftban=disabled, and the CLI refuses it again.
_rb_arm="$(grep -A6 '^        rollback)' "$LIBDIR/cli/cmd_firewall.sh" || true)"   # no pipe into grep -q (EPIPE gate)
if grep -qxF 'ConditionKernelCommandLine=!nftban=disabled' "$UNIT" \
   && grep -qF '_fw_bypass_guard "firewall rollback"' <<<"$_rb_arm"; then
    ok "D49 kernel bypass: boot unit held by ConditionKernelCommandLine, and 'firewall rollback' refuses under the bypass"
else ko "D49 bypass guards"; fi

# D50 (lead 2026-12-15, GAP-1 documented behaviour): an operator `firewall confirm` while DISABLED is a
# manual action and is not deferred: it publishes the candidate projection. The NEXT BOOT while
# disabled still loads nothing: the early-boot helper (normal mode, before nftables.service) makes the
# projection inert, and boot-content skips. Real helper, sandbox paths, no nft call.
fresh; stage_pending 120; ID=$(get apply_id); switch '"false"'; : > "$SB/calls.log"
rc=0; cc "cc_confirm $ID" || rc=$?
_d50_pub="$(cat "$SB/etc/generated/nftban-boot.nft" 2>/dev/null)"
HELPER="$REPO_ROOT/install/helpers/nftban-boot-early.sh"
for _m in normal content; do
    env -i PATH="$STUB:/usr/bin:/bin" SBX="$SB" HOME="$SB" \
        NFTBAN_BOOT_PROJECTION="$SB/etc/generated/nftban-boot.nft" NFTBAN_BOOT_STATE_DIR="$SB/run" \
        NFTBAN_SERVICES_CONF="$SB/etc/conf.d/services.conf" NFTBAN_BOOT_INERT="$LIBDIR/data/nftban-boot-inert.nft" \
        NFTBAN_DATA_DIR="$SB/data" NFTBAN_WRITERS_DIR="$SB/run" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_PROC_CMDLINE="$SB/cmdline.none" \
        NFTBAN_VALIDATE="$SB/no-validator" NFTBAN_RECOVERY_MARKER="$SB/data/state/rebuild_recovery.json" \
        bash "$HELPER" "$_m" > "$SB/boot.$_m.out" 2>&1 || true
done
if [[ $rc -eq 0 && "$(get status)" == "confirmed" && "$_d50_pub" == "candidate-projection" ]] \
   && grep -qxF '# NFTBAN-PROJECTION-STATE: inert' "$SB/etc/generated/nftban-boot.nft" \
   && grep -q '^outcome=content-skipped' "$SB/run/boot-content.state" 2>/dev/null \
   && ! has "$SB/calls.log" "nft -f" && [[ ! -e "$SB/data/state/rebuild_recovery.json" ]]; then
    ok "D50 confirm while DISABLED publishes the candidate (manual action), and the next boot loads nothing: projection made inert, content skipped"
else ko "D50 confirm while disabled (rc=$rc status=$(get status) published=${_d50_pub:0:30} proj=$(head -c 60 "$SB/etc/generated/nftban-boot.nft" | tr '\n' ' ') content=$(grep '^outcome=' "$SB/run/boot-content.state" 2>/dev/null))"; fi

echo ""
echo "TOTAL: pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
