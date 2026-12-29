#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: a host where NFTBan may not write rules is DEGRADED on every screen
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="status_health_no_authority_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="status_health_no_authority_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="status"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="600"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="M134, QA3-083 and QA3-080. The validator says protected, and the install record says that NFTBan may not write (a refused or interrupted update): the start screen, nftban status, --brief and --json and nftban health, health --json, brief, summary and nagios do not say PROTECTED, Operational YES or OK, end with 1 (health never with 2 for this reason) and say that new bans are not applied. The way out is the recorded RECOVERY_CLASS on every screen. Controls: COMMITTED, a running installation (lock held), a record that cannot be read (not known, not DEGRADED), and a more exact cause stays in the headline. The real CLI with a stub validator; no root, no firewall change."
# meta:inventory.files="cli/sbin/nftban,cli/lib/nftban/cli/cmd_status.sh,cli/lib/nftban/cli/cmd_health.sh,cli/lib/nftban/cli/cmd_health_core.sh,cli/lib/nftban/core/nftban_output.sh,cli/lib/nftban/lib/service_control.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
R="${NFTBAN_TEST_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
L="$R/cli/lib/nftban"
command -v jq >/dev/null || { echo "NOT_EXECUTED: jq missing (precondition, not a verdict)"; exit 2; }
P=0; F=0
ok(){ P=$((P+1)); echo "  [PASS] $1"; }
no(){ F=$((F+1)); echo "  [FAIL] $1"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (got '${2:0:300}', want '$3')"; fi; }
has(){ if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (no '$3' in: ${2:0:500})"; fi; }
hasno(){ if [[ "$2" != *"$3"* ]]; then ok "$1"; else no "$1 ('$3' in: $(grep -F -m2 -- "$3" <<<"$2"))"; fi; }
W="$(mktemp -d)" || exit 1; trap 'chmod -R u+rwx "$W"; rm -rf -- "$W"' EXIT
mkdir -p "$W"/{lib/bin,stubs,etc/conf.d,data/state,log,cache,run/v}
for f in "$L"/*; do [[ "${f##*/}" == bin ]] || ln -s "$f" "$W/lib/"; done
cat > "$W/lib/bin/nftban-validate" <<EOF
#!/bin/sh
cat "$W/doc"; exit "\$(cat "$W/vrc")"
EOF
echo 1.242.0 > "$W/lib/VERSION"
printf '#!/bin/sh\nexit 1\n' > "$W/stubs/nft"
printf '#!/bin/sh\n[ "$1" = is-active ] && { echo active; exit 0; }\n[ "$1" = cat ] && exit 1\nexit 0\n' > "$W/stubs/systemctl"
for c in dpkg-query rpm; do printf '#!/bin/sh\nexit 1\n' > "$W/stubs/$c"; done
chmod +x "$W/lib/bin/nftban-validate" "$W/stubs/"*
doc(){ printf '{"schema_version":"1.84.0","status":"%s","service_state":{"nftband":"active"},"modules":{},"consistency":{"kernel_vs_validator":"consistent"},"findings":%s}\n' "$1" "${3:-[]}" > "$W/doc"; echo "${2:-0}" > "$W/vrc"; }
rec(){ rm -rf "$W/data/state/install_state" "$W/data/state/installer.lock"; : > "$W/locks"; printf 'INSTALL_STATE=%s\nAUTHORITY=UPDATE\n%s' "$1" "${2:+RECOVERY_CLASS=$2
}" > "$W/data/state/install_state"; }
n(){ # the real CLI: text in $out, status in $rc
    rc=0; out="$(env -i HOME="$W" PATH="$W/stubs:$PATH" LC_ALL=C.UTF-8 NFTBAN_LIB_DIR="$W/lib" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/data/state" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_RUN_DIR="$W/run" NFTBAN_VALIDATE_DIR="$W/run/v" NFTBAN_PROC_LOCKS="$W/locks" NFTBAN_NO_BANNER=1 \
        timeout 120 bash "$R/cli/sbin/nftban" "$@" 2>"$W/err" </dev/null)" || rc=$?; }
NEW="NEW BANS ARE NOT APPLIED"; REP="nftban-installer --repair"

screens(){ # <name of the case>
    n;                 hasno "$1, start screen: not PROTECTED" "$(grep Protection: <<<"$out")" "PROTECTED"; has "$1, start screen: says it" "$out" "$NEW"
    n status;          is "$1, status: exit" "$rc" 1; has "$1, status: headline" "$(grep 'System Status' <<<"$out")" "DEGRADED"
                       has "$1, status: the Firewall row" "$(grep 'Firewall\.\.\.\.' <<<"$out")" "$NEW"; way "$1, status"
    n status --brief;  is "$1, brief: exit" "$rc" 1; has "$1, brief: word" "${out%% *}" "DEGRADED"
    n status --json;   is "$1, json: exit" "$rc" 1; is "$1, json: status and measured state" "$(jq -r '.status + " " + .firewall_runtime_status' <<<"$out" 2>&1)" "DEGRADED DEGRADED"
                       is "$1, json: no PROTECTED as enforcement" "$(jq -r '[.. | objects | .enforcement? // empty | strings] | index("PROTECTED")' <<<"$out" 2>&1)" null
    n health;          is "$1, health: exit" "$rc" 1; has "$1, health: says it" "$(grep Operational: <<<"$out")" "$NEW"; hasno "$1, health: not YES" "$(grep Operational: <<<"$out")" "YES"; way "$1, health"
    n health --json;   is "$1, health json: exit" "$rc" 1; is "$1, health json: status and finding" "$(jq -r '.status + " " + .findings[0].code' <<<"$out" 2>&1)" "degraded FW-NO-AUTHORITY"
}
way(){ case "$WAY" in retry) has "$1: the way out is the package step" "$out" "re-run the full NFTBan package transaction"; hasno "$1: no advice to use the repair" "$(sed 's/Do NOT use --repair//g' <<<"$out")" "--repair" ;;
       repair) has "$1: the way out is the repair" "$out" "$REP"; hasno "$1: not the package step" "$out" "package transaction" ;;
       *) has "$1: the way out is not known, the log is named" "$out" "RECOVERY_CLASS line in /var/log/nftban/installer.log"; hasno "$1: no repair is advised" "$out" "$REP" ;; esac; }

echo "== 1. a refused update, nftband runs, the validator says protected"
doc protected; rec FAILED_REBUILD RETRY_FULL_TRANSACTION; WAY=retry; screens "FAILED_REBUILD"
echo "== 2. an interrupted update; the recorded way out is the repair"
rec PREPARE_COMPLETE REPAIR; WAY=repair; screens "PREPARE_COMPLETE"
echo "== 3. a failed record without a way out"
rec FAILED_REBUILD; WAY=none; doc idle; screens "no RECOVERY_CLASS"
echo "== 4. converging and degraded"
rec FAILED_REBUILD RETRY_FULL_TRANSACTION; doc converging; n status --brief; is "converging: exit" "$rc" 1; n health; is "converging, health: exit" "$rc" 1
doc degraded 1 '[{"code":"VAL-CHAIN-001","severity":"error","component":"chain","message":"x"}]'; n status --brief; has "degraded: the validator's reason stays" "$out" "DEGRADED:D-CHAIN"; n health; is "degraded, health: 1, not 2" "$rc" 1
doc down 2; n health; is "down stays 2" "$rc" 2; n status --brief; is "down stays 2 in status" "$rc" 2
echo "== 5. controls: nothing changes"
doc protected
good(){ n status --brief; is "$1: brief" "$rc ${out%% *}" "0 PROTECTED"; n; has "$1: start screen" "$out" "Protection:  PROTECTED"; n health; is "$1: health" "$rc" 0; has "$1: Operational" "$(grep Operational: <<<"$out")" YES; hasno "$1: no such sentence" "$out" "$NEW"; }
rec COMMITTED NONE; good COMMITTED
rec PREPARE_COMPLETE; echo 4242 > "$W/data/state/installer.lock"; echo "1: FLOCK  ADVISORY  WRITE 4242 fd:00:$(stat -c %i "$W/data/state/installer.lock") 0 EOF" > "$W/locks"; good "a running installation"
rm -rf "$W/data/state/install_state"; rec COMMITTED; rm "$W/data/state/install_state"; mkdir "$W/data/state/install_state"; good "a record that cannot be read"
echo "== 5b. a choice of the administrator: its own way back, not the repair"
next(){ doc protected; n health --json; is "$1: health exit" "$rc" 1; m="$(jq -r '.findings[0].message' <<<"$out" 2>&1)"; has "$1: health names the way" "$m" "Next: $2"
    n status; has "$1: status names the same" "$(grep -E 'To resume:' <<<"$out")" "$3"; }
rec COMMITTED NONE; echo NFTBAN_ENABLED=false > "$W/etc/conf.d/services.conf"
next "switched off" "nftban enable" "nftban enable"; hasno "switched off: no repair" "$m" "--repair"
echo NFTBAN_ENABLED=maybe > "$W/etc/conf.d/services.conf"
next "switch not valid" "correct NFTBAN_ENABLED" "correct NFTBAN_ENABLED"; hasno "switch not valid: no repair" "$m" "--repair"
rm "$W/etc/conf.d/services.conf"; rec FAILED_AUTHORITY_ABORT; next "beside another firewall" "solve the conflict (see: nftban health conflicts), then as root: nftban enable" "then as root: nftban enable"; hasno "no takeover named" "$out$m" "TAKEOVER"; hasno "beside another firewall: no repair" "$out$m" "--repair"
o="$(NFTBAN_LIB_DIR="$W/lib" bash -c 'source "$1/core/nftban_output.sh" >/dev/null 2>&1; nftban_authority_way_out emergency-bypass' _ "$W/lib" 2>/dev/null)"
is "bypass at boot" "$o" "reboot without the kernel parameter nftban=disabled"
echo "== 6. the more exact cause stays in the headline"
rec FAILED_REBUILD RETRY_FULL_TRANSACTION
o="$(NFTBAN_LIB_DIR="$W/lib" NFTBAN_DATA_DIR="$W/data" bash -c 'source "$1/cli/cmd_status.sh" >/dev/null 2>&1; trap - ERR; set +eEu; _status_overall_state DEGRADED:D-NO-AUTHORITY "INCOMPLETE|x|y"; echo; _status_overall_state DEGRADED:D-NO-AUTHORITY "CONSISTENT|x|-"' _ "$W/lib" 2>/dev/null)"
is "incomplete package, then none" "${o//$'\n'/ }" "DEGRADED:D-PACKAGE DEGRADED:D-NO-AUTHORITY"
echo "== 7. the one-line forms of health"
c(){ rc=0; out="$(NFTBAN_LIB_DIR="$W/lib" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/data/state" NFTBAN_PROC_LOCKS="$W/locks" NFTBAN_NO_BANNER=1 E="$2" WN="$3" bash -c 'source "$NFTBAN_LIB_DIR/core/nftban_output.sh"; source "$NFTBAN_LIB_DIR/cli/cmd_health.sh"; source "$NFTBAN_LIB_DIR/core/nftban_health.sh"; trap - ERR; set +eEu
    nftban_health_check_all() { NFTBAN_HEALTH_TOTAL_CHECKS=9 NFTBAN_HEALTH_ERROR_COUNT=$E NFTBAN_HEALTH_WARNING_COUNT=$WN; }; "nftban_health_cmd_$1"' _ "$1" 2>/dev/null)" || rc=$?; }
for m in brief summary nagios; do
    c $m 0 0; is "$m: exit" "$rc" 1; has "$m: says it" "$out" "$NEW"; hasno "$m: not OK" "$out" "OK"
    c $m 2 0; is "$m: with errors 2 stays" "$rc" 2
done
rec COMMITTED NONE; for m in brief summary nagios; do c $m 0 0; is "$m, COMMITTED: 0" "$rc" 0; has "$m, COMMITTED: OK" "$out" OK; done

echo "RESULT: $P passed, $F failed"
[[ $F -eq 0 ]]
