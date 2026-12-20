#!/usr/bin/env bash
# =============================================================================
# NFTBan - bounded recovery of a missing ruleset (v1.241 boot stage d)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="rebuild_recovery_infra_v1241_test"
# meta:type="test"
# meta:version="1.1.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-15"
# meta:description="Hermetic test of core/nftban_rebuild_recovery.sh for the v1.241 classes BOOT_LOAD_FAILED and SYNC_INFRA_MISSING (max_retries=1). The attempt is recorded in the marker BEFORE the rebuild (the stub rebuild sees retry_count=1). Rebuild OK + validator protected/degraded -> marker cleared. Rebuild OK + validator emergency/down/unreadable -> class kept, exhausted, exit 1 (T7). Rebuild failed (it writes its own APPLY_FAILED marker with max 3) -> the infra class and its bound are restored, exhausted. Exhausted or no retry left -> no rebuild. Marker not writable -> no rebuild. A legacy class (APPLY_FAILED) keeps its old flow (no pre-count, no validator call). v1.241 owner Option 2 (path unit): (8) the marker must be root-controlled: owner not trusted, group-writable marker or directory, or a symlink -> refused, no rebuild; (9) a run while another holds the run lock does nothing; (10) SERIALIZATION: the same marker seen by two triggers (path then timer, and two concurrent starts with a slow rebuild) -> exactly ONE rebuild; (11) policy by the class in the marker, never by TRIGGER_UNIT: BOOT_LOAD_FAILED / SYNC_INFRA_MISSING always; other classes only when nftban-rebuild-recovery.timer is enabled (opt-in), untouched otherwise even with a stale TRIGGER_UNIT; (12) NO PATH LOOP: a run on an exhausted, not-pending or absent marker writes nothing (sha, inode and mtime unchanged), so PathChanged= gets no new event; (13) authority denied (NFTBan disabled) -> no rebuild, marker kept unchanged; (14) the rebuild child does not inherit the run-lock fd. nftban, nftban-validate, systemctl, logger and the authority library are stubs."
# meta:inventory.files="rebuild_recovery_infra_v1241_test.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_RECOVERY_MARKER,NFTBAN_CLI_PATH,NFTBAN_VALIDATE,NFTBAN_LIB_DIR,NFTBAN_RECOVERY_LOCK,NFTBAN_RECOVERY_TRUST_UID"
# meta:inventory.config_files=""
# meta:inventory.systemd_units="nftban-rebuild-recovery.service"
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="rebuild_recovery_infra_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="boot"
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

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
SCRIPT="$REPO_ROOT/cli/lib/nftban/core/nftban_rebuild_recovery.sh"
FAILS=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAILS=$((FAILS+1)); }

command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/lib/lib"
M="$tmp/rebuild_recovery.json"

# Authority granted (the recovery never grants itself authority; tested elsewhere).
printf 'nftban_firewall_authority() { echo "GRANTED authorized test"; }\n' > "$tmp/lib/lib/service_control.sh"
# systemctl stub: the deferred-retry timer counts as opted in unless $T/timer_disabled exists.
printf '#!/usr/bin/env bash\n[[ -e "$T/timer_disabled" && "$*" == *is-enabled* ]] && exit 1\nexit 0\n' > "$tmp/bin/systemctl"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/logger"
# nftban stub: records the marker's retry_count AT rebuild time; exit from $tmp/rebuild_rc;
# on failure it writes its own marker like _rebuild_marker_write (APPLY_FAILED, max 3).
cat > "$tmp/bin/nftban" <<'S'
#!/usr/bin/env bash
echo "$*" >> "$T/rebuild.calls"
[[ -e /proc/self/fd/8 ]] && echo open > "$T/rebuild_fd8" || echo closed > "$T/rebuild_fd8"
[[ -e "$T/rebuild_sleep" ]] && sleep "$(cat "$T/rebuild_sleep")"
jq -r '.retry_count' "$M" > "$T/count_at_rebuild" 2>/dev/null
rc=$(cat "$T/rebuild_rc" 2>/dev/null || echo 0)
if [[ "$rc" != 0 ]]; then
    printf '{"failure_class":"APPLY_FAILED","retry_count":2,"max_retries":3,"deferred_retry_pending":true,"exhausted":false}\n' > "$M"
    echo "nft: Could not process rule" >&2
fi
exit "$rc"
S
cat > "$tmp/bin/nftban-validate" <<'S'
#!/usr/bin/env bash
echo "--json" >> "$T/validate.calls"
[[ -e "$T/validate_garbage" ]] && { echo "not json"; exit 2; }
printf '{"status":"%s"}\n' "$(cat "$T/vstatus")"; exit 1
S
chmod 755 "$tmp/bin/"*
export T="$tmp" M PATH="$tmp/bin:$PATH" NFTBAN_LIB_DIR="$tmp/lib" NFTBAN_RECOVERY_MARKER="$M" \
       NFTBAN_CLI_PATH="$tmp/bin/nftban" NFTBAN_VALIDATE="$tmp/bin/nftban-validate" \
       NFTBAN_RECOVERY_LOCK="$tmp/run/rebuild-recovery.lock"
NFTBAN_RECOVERY_TRUST_UID="$(id -u)"; export NFTBAN_RECOVERY_TRUST_UID
unset TRIGGER_UNIT

marker() {  # class [retry_count] [exhausted] [pending]
    printf '{"failure_class":"%s","operation_result":"FAILED_DEGRADED","retry_count":%s,"max_retries":1,"deferred_retry_pending":%s,"exhausted":%s,"last_health_state":"emergency"}\n' \
        "$1" "${2:-0}" "${4:-true}" "${3:-false}" > "$M"
}
run() { rm -f "$tmp/rebuild.calls" "$tmp/validate.calls" "$tmp/count_at_rebuild"; bash "$SCRIPT" > "$tmp/out" 2>&1; echo $? > "$tmp/rc"; }
j() { jq -r "$1" "$M" 2>/dev/null; }

echo "=== rebuild_recovery infra classes (v1.241 stage d) ==="
for class in BOOT_LOAD_FAILED SYNC_INFRA_MISSING; do
    # 1. rebuild OK + validator protected -> cleared; attempt counted before the rebuild
    marker "$class"; echo 0 > "$tmp/rebuild_rc"; echo protected > "$tmp/vstatus"; run
    [[ "$(cat "$tmp/rc")" == 0 && ! -e "$M" && "$(cat "$tmp/count_at_rebuild")" == 1 && -s "$tmp/validate.calls" ]] \
        && pass "$class: counted before the rebuild (retry_count=1 at rebuild), validator protected -> marker cleared" \
        || fail "$class ok: rc=$(cat "$tmp/rc") marker=$(cat "$M" 2>/dev/null) count=$(cat "$tmp/count_at_rebuild" 2>/dev/null)"

    # 2. rebuild OK but the validator still reports emergency -> T7: exhausted, class kept, exit 1
    for vs in emergency down; do
        marker "$class"; echo "$vs" > "$tmp/vstatus"; run
        [[ "$(cat "$tmp/rc")" == 1 && "$(j .failure_class)" == "$class" && "$(j .exhausted)" == true && "$(j .deferred_retry_pending)" == false \
           && "$(j .retry_count)" == 1 && "$(j .last_health_state)" == "$vs" ]] && grep -q 'RECOVERY FAILED' "$tmp/out" \
            && pass "$class: rebuild 0 + validator $vs -> exhausted, class kept, exit 1" || fail "$class $vs: $(cat "$M")"
    done
    marker "$class"; touch "$tmp/validate_garbage"; run; rm -f "$tmp/validate_garbage"
    [[ "$(j .exhausted)" == true && "$(j .last_health_state)" == unreadable ]] && pass "$class: validator unreadable -> exhausted (never assumed protected)" || fail "$class unreadable: $(cat "$M")"

    # 3. rebuild fails and writes APPLY_FAILED (max 3) -> the infra class and its bound are restored
    marker "$class"; echo 1 > "$tmp/rebuild_rc"; echo emergency > "$tmp/vstatus"; run
    [[ "$(cat "$tmp/rc")" == 1 && "$(j .failure_class)" == "$class" && "$(j .max_retries)" == 1 && "$(j .exhausted)" == true \
       && "$(j .deferred_retry_pending)" == false ]] && grep -q 'rebuild failed (exit 1)' <<<"$(j .recovery_result)" \
        && pass "$class: rebuild failed -> class + max_retries=1 restored, exhausted" || fail "$class rebuild fail: $(cat "$M")"

    # 4. the next trigger (timer, daemon restart) does nothing
    run
    [[ ! -e "$tmp/rebuild.calls" && "$(cat "$tmp/rc")" == 0 ]] && pass "$class: exhausted -> no second rebuild" || fail "$class rerun rebuilt"
done

# 5. no retry left (a crash after the count) -> no rebuild, marked exhausted
marker BOOT_LOAD_FAILED 1; echo 0 > "$tmp/rebuild_rc"; run
[[ ! -e "$tmp/rebuild.calls" && "$(j .exhausted)" == true ]] && pass "retry already counted (crash mid-run) -> no rebuild, exhausted" || fail "no-retry-left: $(cat "$M")"

# 6. marker not writable -> no uncounted rebuild
marker BOOT_LOAD_FAILED; chmod 555 "$tmp"; run; chmod 755 "$tmp"
if [[ -w "$tmp" ]] && [[ $(id -u) == 0 ]]; then
    echo "INFO: running as root, directory permissions do not bind: arm 6 not decidable here"
else
    [[ ! -e "$tmp/rebuild.calls" && "$(cat "$tmp/rc")" == 1 ]] && grep -q 'could not record the attempt' "$tmp/out" \
        && pass "marker not writable -> no rebuild (an uncounted attempt could repeat)" || fail "unwritable: rc=$(cat "$tmp/rc") $(cat "$tmp/out")"
fi

# 7. legacy class keeps its flow: no pre-count, no validator, cleared on rebuild 0
printf '{"failure_class":"APPLY_FAILED","retry_count":0,"max_retries":3,"deferred_retry_pending":true,"exhausted":false}\n' > "$M"
echo 0 > "$tmp/rebuild_rc"; run
[[ ! -e "$M" && "$(cat "$tmp/count_at_rebuild")" == 0 && ! -e "$tmp/validate.calls" ]] && pass "APPLY_FAILED: unchanged flow (no pre-count, no validator)" || fail "legacy: count=$(cat "$tmp/count_at_rebuild" 2>/dev/null)"

# ---- v1.241 owner Option 2: path unit trigger ------------------------------------------------
calls() { [[ -s "$tmp/rebuild.calls" ]] && wc -l < "$tmp/rebuild.calls" || echo 0; }
stamp() { [[ -e "$M" ]] && stat -c '%i %Y %s' "$M" && sha256sum "$M" | cut -c1-16 || echo absent; }

# 8. root-controlled marker
marker BOOT_LOAD_FAILED; echo 0 > "$tmp/rebuild_rc"; echo protected > "$tmp/vstatus"
NFTBAN_RECOVERY_TRUST_UID=54321 run
[[ "$(cat "$tmp/rc")" == 1 && "$(calls)" == 0 && "$(j .retry_count)" == 0 ]] && grep -q 'not root-controlled' "$tmp/out" \
    && pass "8a marker owned by an untrusted uid -> refused, no rebuild, marker unchanged" || fail "8a owner: rc=$(cat "$tmp/rc") calls=$(calls)"
chmod 664 "$M"; run; chmod 644 "$M"
[[ "$(cat "$tmp/rc")" == 1 && "$(calls)" == 0 ]] && pass "8b group-writable marker -> refused" || fail "8b mode: rc=$(cat "$tmp/rc") calls=$(calls)"
chmod 775 "$tmp"; run; chmod 700 "$tmp"
[[ "$(cat "$tmp/rc")" == 1 && "$(calls)" == 0 ]] && pass "8c group-writable marker directory -> refused" || fail "8c dir: rc=$(cat "$tmp/rc") calls=$(calls)"
mv "$M" "$tmp/real.json"; ln -s "$tmp/real.json" "$M"; run; rm -f "$M"; mv "$tmp/real.json" "$M"
[[ "$(cat "$tmp/rc")" == 1 && "$(calls)" == 0 ]] && pass "8d symlinked marker -> refused" || fail "8d symlink: rc=$(cat "$tmp/rc") calls=$(calls)"

# 9. run lock held by another run -> nothing
marker BOOT_LOAD_FAILED; mkdir -p "$tmp/run"; before="$(stamp)"
( exec 9>>"$tmp/run/rebuild-recovery.lock"; flock -n 9 && sleep 3 ) & hold=$!; sleep 0.5
run; wait "$hold"
[[ "$(cat "$tmp/rc")" == 0 && "$(calls)" == 0 && "$(stamp)" == "$before" ]] && grep -q 'holds' "$tmp/out" \
    && pass "9 lock held -> this run does nothing (marker untouched)" || fail "9 lock: rc=$(cat "$tmp/rc") calls=$(calls)"

# 10. serialization: the same marker seen by two triggers -> exactly one rebuild
for class in BOOT_LOAD_FAILED SYNC_INFRA_MISSING; do
    marker "$class"; echo 0 > "$tmp/rebuild_rc"; echo protected > "$tmp/vstatus"; rm -f "$tmp/rebuild.calls"
    bash "$SCRIPT" > "$tmp/out1" 2>&1
    bash "$SCRIPT" > "$tmp/out2" 2>&1
    [[ "$(calls)" == 1 && ! -e "$M" ]] && pass "10a $class: path run then timer run -> exactly one rebuild" || fail "10a $class sequential: calls=$(calls)"
    marker "$class"; echo emergency > "$tmp/vstatus"; rm -f "$tmp/rebuild.calls"
    bash "$SCRIPT" > "$tmp/out1" 2>&1
    bash "$SCRIPT" > "$tmp/out2" 2>&1
    [[ "$(calls)" == 1 && "$(j .exhausted)" == true ]] && pass "10b $class: failed recovery then a second trigger -> exactly one rebuild (exhausted)" || fail "10b $class: calls=$(calls)"
    marker "$class"; echo protected > "$tmp/vstatus"; echo 2 > "$tmp/rebuild_sleep"; rm -f "$tmp/rebuild.calls"
    bash "$SCRIPT" > "$tmp/out1" 2>&1 & p1=$!
    bash "$SCRIPT" > "$tmp/out2" 2>&1 & p2=$!
    wait "$p1" "$p2"; rm -f "$tmp/rebuild_sleep"
    [[ "$(calls)" == 1 && ! -e "$M" ]] && pass "10c $class: two concurrent triggers -> exactly one rebuild" || fail "10c $class concurrent: calls=$(calls)"
done

# 11. policy by the CLASS in the marker (never by TRIGGER_UNIT, unreliable on systemd 252):
#     other classes only when the operator opted in to the deferred-retry timer
printf '{"failure_class":"APPLY_FAILED","retry_count":0,"max_retries":3,"deferred_retry_pending":true,"exhausted":false}\n' > "$M"
touch "$tmp/timer_disabled"; before="$(stamp)"; TRIGGER_UNIT=nftban-rebuild-recovery.timer run
[[ "$(cat "$tmp/rc")" == 0 && "$(calls)" == 0 && "$(stamp)" == "$before" ]] && grep -q 'deferred retry not opted in' "$tmp/out" \
    && pass "11a APPLY_FAILED, timer not opted in -> untouched, even with a stale TRIGGER_UNIT=…timer in the environment" || fail "11a: rc=$(cat "$tmp/rc") calls=$(calls)"
marker SYNC_INFRA_MISSING; echo protected > "$tmp/vstatus"; run
[[ "$(calls)" == 1 && ! -e "$M" ]] && pass "11b infrastructure class, timer not opted in -> acted on (default-on)" || fail "11b: calls=$(calls)"
rm -f "$tmp/timer_disabled"
printf '{"failure_class":"APPLY_FAILED","retry_count":0,"max_retries":3,"deferred_retry_pending":true,"exhausted":false}\n' > "$M"
run
[[ "$(calls)" == 1 ]] && pass "11c APPLY_FAILED, timer opted in -> the previous flow (one rebuild)" || fail "11c: calls=$(calls)"

# 14. the run lock is not inherited by the rebuild (nft runs as iptables_t: denied append, EL9)
marker BOOT_LOAD_FAILED; echo 0 > "$tmp/rebuild_rc"; echo protected > "$tmp/vstatus"; rm -f "$tmp/rebuild_fd8"; run
[[ "$(calls)" == 1 && "$(cat "$tmp/rebuild_fd8" 2>/dev/null)" == closed ]] && pass "14 rebuild child runs without the recovery lock fd" || fail "14 fd8 in rebuild child: $(cat "$tmp/rebuild_fd8" 2>/dev/null)"

# 12. no path loop: a no-op run writes nothing
for st in exhausted notpending; do
    if [[ $st == exhausted ]]; then marker BOOT_LOAD_FAILED 1 true false; else marker SYNC_INFRA_MISSING 0 false false; fi
    before="$(stamp)"; sleep 1.1; run
    [[ "$(calls)" == 0 && "$(stamp)" == "$before" ]] && pass "12 $st marker: no rebuild and no write (no PathChanged event, no loop)" || fail "12 $st: calls=$(calls) $before -> $(stamp)"
done
rm -f "$M"; run
[[ "$(calls)" == 0 && ! -e "$M" ]] && pass "12 absent marker: nothing written" || fail "12 absent: marker created"

# 13. NFTBan disabled (authority denied) -> no rebuild, marker kept unchanged
cp "$tmp/lib/lib/service_control.sh" "$tmp/sc.granted"
printf 'nftban_firewall_authority() { echo "DENIED disabled NFTBAN_ENABLED=false"; }\n' > "$tmp/lib/lib/service_control.sh"
marker BOOT_LOAD_FAILED; before="$(stamp)"; run
cp "$tmp/sc.granted" "$tmp/lib/lib/service_control.sh"
[[ "$(cat "$tmp/rc")" == 0 && "$(calls)" == 0 && "$(stamp)" == "$before" ]] && grep -q 'SKIPPED' "$tmp/out" \
    && pass "13 disabled -> skipped, no rebuild, marker kept for 'nftban enable'" || fail "13: rc=$(cat "$tmp/rc") calls=$(calls)"

echo "=== rebuild_recovery_infra: FAILS=$FAILS ==="
[[ $FAILS -eq 0 ]]
