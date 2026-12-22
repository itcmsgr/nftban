#!/usr/bin/env bash
# =============================================================================
# NFTBan - boot set contents before the network (v1.236 RC-7)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="boot_content_v1236_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-04"
# meta:description="Hermetic test of nftban-boot-early.sh content (nftban-boot-content.service): loads the renderer's durable set contents with nft -f only when NFTBan is enabled and the validator reports the base infrastructure READY; a disabled switch, an inert projection, a refused render or a refused load loads nothing, is recorded in boot-content.state and exits 0. v1.241 BOOT-RULESET-LOAD-FAILURE: infrastructure MISSING (absent/hookless) loads the emergency ruleset E1 + only the whitelist statements, records emergency-loaded when the validator verifies EMERGENCY (else emergency-failed) and writes the BOOT_LOAD_FAILED marker (max_retries=1, once per boot, a previous boot's marker replaced); E1 missing = emergency-failed 'NO NFTBan filtering'; E1 already loaded = emergency-active; UNINSPECTABLE or no validator = content-failed, nothing loaded, no E1, no marker. The private work directory is removed; the bypass state file is untouched. The unit orders after nftables.service and before network-pre.target and carries the bypass and failed-rollback conditions. nft, nftban-core and nftban-validate are stubs."
#
# meta:inventory.files="boot_content_v1236_test.sh"
# meta:inventory.binaries="bash"
# meta:inventory.env_vars="NFTBAN_BOOT_STATE_DIR,NFTBAN_SERVICES_CONF,NFTBAN_CORE,NFTBAN_DATA_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units="nftban-boot-content.service"
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="boot_content_v1236_test"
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
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
HELPER="$REPO_ROOT/install/helpers/nftban-boot-early.sh"
UNIT="$REPO_ROOT/install/systemd/nftban-boot-content.service"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

mkdir -p "$tmp/bin" "$tmp/run" "$tmp/data"
mkdir -p "$tmp/writers"
export NFTBAN_BOOT_STATE_DIR="$tmp/run" NFTBAN_SERVICES_CONF="$tmp/services.conf" \
       NFTBAN_CORE="$tmp/bin/nftban-core" NFTBAN_DATA_DIR="$tmp/data" NFTBAN_WRITERS_DIR="$tmp/writers" STUB="$tmp" \
       NFTBAN_LIB_DIR="$REPO_ROOT/cli/lib/nftban" NFTBAN_VALIDATE="$tmp/bin/nftban-validate" \
       NFTBAN_BOOT_PROJECTION="$tmp/proj.nft" NFTBAN_BOOT_EMERGENCY="$tmp/e1.nft" NFTBAN_RECOVERY_MARKER="$tmp/marker.json" \
       NFTBAN_PROC_CMDLINE="$tmp/cmdline.none"
cat > "$tmp/bin/nft" <<'S'
#!/usr/bin/env bash
echo "$*" >> "$STUB/nft.calls"
case "$1 $2" in
    "list tables") [[ -f "$STUB/unreadable" ]] && { echo "Error: Operation not permitted" >&2; exit 1; }
                   echo "table inet filter"; [[ -f "$STUB/table_present" ]] && printf 'table ip nftban\ntable ip6 nftban\n'; exit 0 ;;
    "-f -")        cat >> "$STUB/loaded.nft"; [[ -f "$STUB/load_fails" ]] && { echo "Error: Could not process rule: No such file or directory" >&2; exit 1; }; exit 0 ;;
    "-f "*)        echo "Error: Could not open file \"$2\": Permission denied" >&2; exit 1 ;;  # a path is never passed (SELinux, EL)
esac
exit 0
S
cat > "$tmp/bin/nftban-core" <<'S'
#!/usr/bin/env bash
if [[ "$1 $2 $3" == "ruleset whitelist-exact --rendered-at" && "$4" =~ ^[0-9]+$ ]]; then
    cat > "$STUB/exact.in"; echo "exact after=$(grep -c '^-f -' "$STUB/nft.calls")" >> "$STUB/exact.calls"
    [[ -f "$STUB/exact_fails" ]] && { echo "Error: ip: commit: operation not permitted" >&2; exit 1; }
    echo "WHITELIST_EXACT ip/whitelist_ipv4=1 changed=0"; exit 0
fi
[[ "$*" == "ruleset content" ]] || { echo "unexpected args: $*" >&2; exit 1; }
rc=$(cat "$STUB/render_rc" 2>/dev/null || echo 0)
if [[ "$rc" != 0 ]]; then echo "refused before any change: oversized" >&2; exit "$rc"; fi
echo 'add element ip nftban blacklist_manual_ipv4 { 192.0.2.10 }'
echo 'add element ip nftban whitelist_ipv4 { 198.51.100.7 }'
echo 'add element ip6 nftban whitelist_ipv6 { 2001:db8::7 }'
echo "RULESET_CONTENT elements=1 carried=0 expired=0 exempt=0 omitted=0 sets=[blacklist_manual_ipv4=1]" >&2
S
# nftban-validate stub: --infrastructure exits $STUB/infra_rc (0 READY, 10 MISSING, 11 EMERGENCY,
# 12 UNINSPECTABLE); --json prints the status in $STUB/vstatus.
cat > "$tmp/bin/nftban-validate" <<'S'
#!/usr/bin/env bash
case "${1:-}" in
    --infrastructure) rc=$(cat "$STUB/infra_rc" 2>/dev/null || echo 0)
                      case "$rc" in 0) echo READY;; 10) printf 'INFRASTRUCTURE_MISSING\tip nftban table absent\n';; 11) echo EMERGENCY_RULESET_ACTIVE;; *) printf 'INFRASTRUCTURE_UNINSPECTABLE\tnft: Operation not permitted\n';; esac
                      exit "$rc" ;;
    --json)           printf '{\n  "status": "%s",\n  "findings": []\n}\n' "$(cat "$STUB/vstatus" 2>/dev/null || echo down)"; exit 1 ;;
esac
exit 3
S
printf '#!/usr/sbin/nft -f\n# E1 BODY\ntable ip nftban { }\n' > "$tmp/e1.nft"
printf '#!/usr/sbin/nft -f\ntable ip nftban { }\n' > "$tmp/proj.nft"
chmod 755 "$tmp/bin/nft" "$tmp/bin/nftban-core" "$tmp/bin/nftban-validate"
export PATH="$tmp/bin:$PATH"
echo 'NFTBAN_ENABLED="true"' > "$tmp/services.conf"
echo "outcome=primary" > "$tmp/run/boot-bypass.state"

run() { : > "$tmp/nft.calls"; rm -f "$tmp/loaded.nft" "$tmp/exact.in" "$tmp/exact.calls" "$tmp/run/boot-content.state"; bash "$HELPER" content > "$tmp/out" 2>&1; }
state() { sed -n 's/^outcome=//p' "$tmp/run/boot-content.state"; }

# 1. enabled + table present -> the renderer's contents are loaded with nft -f
touch "$tmp/table_present"; run || fail "success path exit $?"
[[ "$(state)" == content-loaded ]] || fail "success: outcome=$(state)"
grep -q 'blacklist_manual_ipv4 { 192.0.2.10 }' "$tmp/loaded.nft" || fail "success: renderer output not loaded"
grep -q 'RULESET_CONTENT elements=1' "$tmp/run/boot-content.state" || fail "success: summary not recorded"
[[ -z "$(ls -A "$tmp/data")" ]] || fail "success: work directory left behind: $(ls -A "$tmp/data")"
pass "enabled + table present: contents loaded, summary recorded, work dir removed"

# 1b. v1.241: the SAME content goes to the exact whitelist writer once, after the nft load. When
#     that write fails the loaded content stays, the outcome is still content-loaded, and it is said.
[[ "$(cat "$tmp/exact.calls")" == "exact after=1" ]] || fail "exact write: calls '$(cat "$tmp/exact.calls" 2>/dev/null)'"
cmp -s "$tmp/exact.in" "$tmp/loaded.nft" || fail "exact write: not the content that was loaded"
! grep -q 'not written exactly' "$tmp/run/boot-content.state" || fail "exact write: success recorded as a failure"
touch "$tmp/exact_fails"; run || fail "exact write failed: exit $?"
[[ "$(state)" == content-loaded ]] && grep -q 'whitelist not written exactly (Error: ip: commit: operation not permitted)' "$tmp/run/boot-content.state" \
    || fail "exact write failed: $(cat "$tmp/run/boot-content.state")"
rm -f "$tmp/exact_fails"
pass "exact whitelist write: same content, once, after the load; a failure keeps the load and is recorded"

# 2. disabled stored choice -> nothing rendered or loaded
echo 'NFTBAN_ENABLED="false"' > "$tmp/services.conf"; run || fail "disabled exit $?"
[[ "$(state)" == content-skipped ]] && ! grep -q '^-f' "$tmp/nft.calls" || fail "disabled: outcome=$(state) calls=$(cat "$tmp/nft.calls")"
echo 'NFTBAN_ENABLED="true"' > "$tmp/services.conf"
pass "disabled: skipped, nothing loaded"

# 3. v1.241: infrastructure MISSING (absent / hookless) -> E1 + whitelist only, verified, marker
echo 10 > "$tmp/infra_rc"; echo emergency > "$tmp/vstatus"; rm -f "$tmp/marker.json"
run || fail "missing exit $?"
[[ "$(state)" == emergency-loaded ]] || fail "missing: outcome=$(state) $(cat "$tmp/run/boot-content.state")"
grep -q '^# E1 BODY' "$tmp/loaded.nft" || fail "missing: E1 not loaded"
grep -q 'whitelist_ipv4 { 198.51.100.7 }' "$tmp/loaded.nft" && grep -q 'whitelist_ipv6 { 2001:db8::7 }' "$tmp/loaded.nft" || fail "missing: whitelist not loaded into E1"
[[ "$(cat "$tmp/exact.calls")" == "exact after=1" ]] || fail "missing: the emergency whitelist was not written exactly"
! grep -q blacklist_manual_ipv4 "$tmp/loaded.nft" || fail "missing: ban statements loaded into E1"
grep -q 'ip nftban table absent' "$tmp/run/boot-content.state" || fail "missing: cause not recorded"
grep -q '"failure_class":"BOOT_LOAD_FAILED"' "$tmp/marker.json" && grep -q '"max_retries":1' "$tmp/marker.json" \
    && grep -q '"deferred_retry_pending":true' "$tmp/marker.json" && grep -q '"last_health_state":"emergency"' "$tmp/marker.json" || fail "missing: marker $(cat "$tmp/marker.json" 2>/dev/null)"
[[ -z "$(ls -A "$tmp/data")" ]] || fail "missing: work directory left behind"
pass "infrastructure missing: E1 + whitelist loaded (no bans), verified EMERGENCY, marker BOOT_LOAD_FAILED max_retries=1"

# 3a. once per boot: a marker written in this boot is kept (no reset of its bounds)
sed -i 's/"retry_count":0/"retry_count":1/' "$tmp/marker.json"
run; grep -q '"retry_count":1' "$tmp/marker.json" || fail "same boot: marker rewritten"
# a marker from a PREVIOUS boot is replaced (one attempt per boot)
btime=$(awk '/^btime/ {print $2}' /proc/stat); touch -d "@$((btime - 100))" "$tmp/marker.json"
run; grep -q '"retry_count":0' "$tmp/marker.json" || fail "previous boot: marker not replaced"
pass "marker: kept within the boot, replaced across boots"

# 3b. E1 loaded but the validator does not verify it -> emergency-failed, never EMERGENCY
echo down > "$tmp/vstatus"; run
[[ "$(state)" == emergency-failed ]] && grep -q 'NOT verified' "$tmp/run/boot-content.state" || fail "unverified: outcome=$(state)"
echo emergency > "$tmp/vstatus"
pass "E1 not verified: emergency-failed"

# 3c. E1 missing -> emergency-failed, NO NFTBan filtering, nothing loaded
mv "$tmp/e1.nft" "$tmp/e1.away"; rm -f "$tmp/marker.json"; run
[[ "$(state)" == emergency-failed ]] && grep -q 'NO NFTBan filtering' "$tmp/run/boot-content.state" && ! grep -q '^-f' "$tmp/nft.calls" || fail "E1 missing: outcome=$(state)"
grep -q '"last_health_state":"down"' "$tmp/marker.json" || fail "E1 missing: marker $(cat "$tmp/marker.json" 2>/dev/null)"
mv "$tmp/e1.away" "$tmp/e1.nft"
pass "E1 missing: emergency-failed (no NFTBan filtering), marker written"

# 3d. E1 refused by nft -> emergency-failed with nft's message
touch "$tmp/load_fails"; run
[[ "$(state)" == emergency-failed ]] && grep -q 'Could not process rule' "$tmp/run/boot-content.state" || fail "E1 refused: outcome=$(state)"
rm -f "$tmp/load_fails"
pass "E1 refused: emergency-failed, nft's message recorded"

# 3e. E1 already loaded -> nothing replaced
echo 11 > "$tmp/infra_rc"; run
[[ "$(state)" == emergency-active ]] && ! grep -q '^-f' "$tmp/nft.calls" || fail "emergency active: outcome=$(state)"
pass "E1 already loaded: emergency-active, nothing loaded"

# 3f. UNINSPECTABLE -> nothing loaded, E1 NOT loaded, no marker (unknown is not absent)
echo 12 > "$tmp/infra_rc"; rm -f "$tmp/marker.json"; run
[[ "$(state)" == content-failed ]] && ! grep -q '^-f' "$tmp/nft.calls" && [[ ! -e "$tmp/marker.json" ]] || fail "uninspectable: outcome=$(state)"
grep -q 'could not be inspected' "$tmp/run/boot-content.state" || fail "uninspectable: reason not recorded"
pass "ruleset uninspectable: content-failed, no E1, no marker"

# 3g. validator not installed -> content-failed, nothing loaded
mv "$tmp/bin/nftban-validate" "$tmp/bin/v.away"; run
[[ "$(state)" == content-failed ]] && ! grep -q '^-f' "$tmp/nft.calls" && [[ ! -e "$tmp/marker.json" ]] || fail "no validator: outcome=$(state)"
mv "$tmp/bin/v.away" "$tmp/bin/nftban-validate"
pass "validator absent: content-failed, nothing loaded"

# 3i. kernel bypass nftban=disabled -> skipped, NO emergency ruleset, no marker (even with the
#     tables missing and a start path that ignored the unit condition)
echo 10 > "$tmp/infra_rc"; rm -f "$tmp/marker.json"; echo "ro quiet nftban=disabled" > "$tmp/cmdline"
NFTBAN_PROC_CMDLINE="$tmp/cmdline" run
[[ "$(state)" == content-skipped ]] && grep -q 'emergency ruleset NOT loaded' "$tmp/run/boot-content.state" \
    && ! grep -q '^-f' "$tmp/nft.calls" && [[ ! -e "$tmp/marker.json" ]] || fail "bypass: outcome=$(state)"
# negative control: a different token is not the bypass
echo "ro quiet nftban=disabledx" > "$tmp/cmdline"
NFTBAN_PROC_CMDLINE="$tmp/cmdline" run
[[ "$(state)" == emergency-loaded ]] || fail "bypass control: outcome=$(state)"
echo 0 > "$tmp/infra_rc"; rm -f "$tmp/cmdline" "$tmp/marker.json"
pass "kernel bypass: E1 never loaded (control token nftban=disabledx does load it)"

# 3h. inert projection (switch on) -> skipped, nothing loaded
cp "$tmp/proj.nft" "$tmp/proj.keep"; printf '#!/usr/sbin/nft -f\n# NFTBAN-PROJECTION-STATE: inert\n' > "$tmp/proj.nft"; echo 10 > "$tmp/infra_rc"; run
[[ "$(state)" == content-skipped ]] && ! grep -q '^-f' "$tmp/nft.calls" || fail "inert: outcome=$(state)"
mv "$tmp/proj.keep" "$tmp/proj.nft"; echo 0 > "$tmp/infra_rc"
pass "inert projection: skipped, nothing loaded"

# 4. renderer refused -> nothing loaded, recorded, exit 0
echo 3 > "$tmp/render_rc"; run || fail "refused exit $?"
[[ "$(state)" == content-refused ]] && ! grep -q '^-f' "$tmp/nft.calls" || fail "refused: outcome=$(state)"
grep -q 'oversized' "$tmp/run/boot-content.state" || fail "refused: reason not recorded"
rm -f "$tmp/render_rc"
pass "renderer refused: nothing loaded, reason recorded, exit 0"

# 5. nft -f refused -> recorded, exit 0 (boot never blocked)
touch "$tmp/load_fails"; run || fail "load-failed exit $?"
[[ "$(state)" == content-failed ]] || fail "load failed: outcome=$(state)"
grep -q 'Could not process rule' "$tmp/run/boot-content.state" || fail "load failed: nft's message not recorded: $(cat "$tmp/run/boot-content.state")"
rm -f "$tmp/load_fails"
pass "load refused: nft's message recorded, exit 0"

# 6. the bypass record is never overwritten by this mode
[[ "$(cat "$tmp/run/boot-bypass.state")" == "outcome=primary" ]] || fail "boot-bypass.state was modified"
pass "boot-bypass.state untouched"

# 7. unit: ordering and hold conditions
grep -qx 'After=local-fs.target systemd-tmpfiles-setup.service nftables.service nftban-boot-normal.service nftban-commit-confirm-boot.service' "$UNIT" || fail "unit: After="
# Before= is network-pre.target ONLY: ordering before nftband.socket/.service made a cycle on EL
# (nftables.service orders after basic.target -> sockets.target -> nftband.socket), and systemd
# broke it by dropping nftables.service (el9-clean) or sockets.target (lab4) from the boot.
grep -qx 'Before=network-pre.target' "$UNIT" || fail "unit: Before= must be network-pre.target only: $(grep '^Before=' "$UNIT")"
[[ "$(grep -c '^Before=' "$UNIT")" == 1 ]] || fail "unit: more than one Before= line"
grep -qx 'Wants=network-pre.target' "$UNIT" || fail "unit: Wants=network-pre.target"
grep -qx 'ConditionKernelCommandLine=!nftban=disabled' "$UNIT" || fail "unit: bypass condition"
grep -qx 'ConditionPathExists=!/var/lib/nftban/state/commit-confirm.rollback-failed' "$UNIT" || fail "unit: D10 condition"
grep -qx 'ExecStart=/usr/lib/nftban/helpers/nftban-boot-early.sh content' "$UNIT" || fail "unit: ExecStart"
pass "unit: after nftables.service, before network-pre.target, held by bypass and D10"
echo "ALL PASS"
