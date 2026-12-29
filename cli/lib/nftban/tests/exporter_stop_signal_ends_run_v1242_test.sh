#!/usr/bin/env bash
# =============================================================================
# NFTBan - a stop signal ends the exporter run and leaves no temp files (v1.242)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="exporter_stop_signal_ends_run_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="UPDATE-12, exporter part: the INT/TERM/HUP handler of nftban_unified_exporter.sh was the cleanup function, which returns, so the run went on after a stop signal. Starts the REAL entrypoint in its own process group and signals the group in the middle of the run, as systemd does: S1 TERM/INT/HUP during the collection, S2 TERM during a command whose failure is tolerated (there the old run went on), S3 TERM during a connector export while its credential file exists. Asserts: ends in under 5 seconds, rc 128+signal, one 'interrupted by signal' line, no 'aborted', no 'Completed', no temp or scratch file left. S4: a run that is not stopped still completes and leaves no temp file. S5: a run that times out on the lock does not delete the temp files of the lock holder. Temp dirs, fake nft/ip/hostname/curl, no network, no firewall change."
# meta:input="cli/lib/nftban/exporters/*.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,flock,python3,jq,awk"
# meta:inventory.files="cli/lib/nftban/exporters/nftban_unified_exporter.sh,cli/lib/nftban/exporters/nftban_unified_exporter_helpers.sh,cli/lib/nftban/exporters/nftban_unified_exporter_export.sh"
# meta:inventory.binaries="bash,flock,python3,jq,awk"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="exporter_stop_signal_ends_run_v1242_test"
# meta:ta.owner="metrics"
# meta:ta.module="unified-exporter"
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
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIBDIR="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }
W="$(mktemp -d)"; trap 'rm -rf "${W:?}"' EXIT
EXP="$LIBDIR/exporters/nftban_unified_exporter.sh"
for t in flock python3 jq awk; do command -v "$t" >/dev/null 2>&1 || { echo "FATAL: $t needed" >&2; exit 2; }; done
C="$W/cache"; mkdir -p "$W/etc/conf.d" "$W/etc/connectors" "$W/bin" "$W/log" "$W/run"; : > "$W/log/bans.log"
cat > "$W/bin/nft" <<'EOF'
#!/bin/bash
if [[ "${BLOCK:-}" == nft ]]; then : > "$READY"; exec sleep 20; fi
echo '{"nftables":[]}'
EOF
cat > "$W/bin/curl" <<'EOF'
#!/bin/bash
# one curl of the collection (public address; its failure is tolerated), or the connector's
case "${BLOCK:-} $*" in "collect "*ipify*|"connector "*application/json*) : > "$READY"; exec sleep 20 ;; esac
exit 0
EOF
printf '%s\n' CONNECTOR_NAME=t CONNECTOR_TYPE=elasticsearch CONNECTOR_ENABLED=true CONNECTOR_ES_URL=https://es.invalid \
    CONNECTOR_ES_USER=u CONNECTOR_ES_PASS=test-secret > "$W/etc/connectors/t.conf"
printf '#!/bin/bash\n[[ "${0##*/}" == hostname ]] && echo testhost\nexit 0\n' > "$W/bin/ip"; cp "$W/bin/ip" "$W/bin/hostname"
chmod 0755 "$W/bin"/*

fresh() { rm -rf "$C" "$W/scratch" "$W/ready" "$W/run/softnet_state.dat.tmp"; mkdir -p "$C/metrics" "$W/scratch"; }
# start <where to block>: sets PID (= process group). python3: a background job of a script has
# SIGINT ignored, and bash cannot undo that.
start() {
    env -i PATH="$W/bin:/usr/sbin:/usr/bin:/bin" HOME="$W" TMPDIR="$W/scratch" BLOCK="$1" READY="$W/ready" \
        NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIBDIR" _NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_RUN_DIR="$W/run" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$C" NFTBAN_DATA_DIR="$W/data" NFTBAN_JSON_CACHE_DIR="$C/metrics" \
        NFTBAN_EXPORT_PROMETHEUS=false NFTBAN_PROMETHEUS_TEXTFILE_DIR="$W/prom" NFTBAN_COLLECT_JITTER_ENABLED=false \
        NFTBAN_COLLECT_LOCK_TIMEOUT=1 NFTBAN_EXPORT_CONNECTORS=true \
        python3 -c 'import os,signal,sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.setsid(); os.execvp("bash", ["bash", sys.argv[1]])' "$EXP" > "$W/out" 2>&1 &
    PID=$!
}
wait_ready() { local i; for (( i = 0; i < 300; i++ )); do [[ -e "$W/ready" ]] && return 0; sleep 0.1; done; return 1; }
# scratch files go to the run directory when only its owner can write there, else to TMPDIR
left() { find "$C" "$W/scratch" "$W/run" -type f \( -name '*.tmp' -o -name '*.raw' -o -path "$W/scratch/*" -o -name 'nftban*.??????????' \) -printf '%f ' ; }
# stop <signal>: signals the group; sets RC and SECS (10 = still running after 10 s, then killed)
stop() {
    local t0=$SECONDS i
    kill -"$1" -- "-$PID"
    for (( i = 0; i < 100; i++ )); do kill -0 -- "-$PID" 2>/dev/null || break; sleep 0.1; done
    SECS=$(( SECONDS - t0 )); kill -KILL -- "-$PID" 2>/dev/null
    RC=0; wait "$PID" 2>/dev/null || RC=$?
}
verdict() { # <name> <rc>
    if (( SECS < 5 && RC == $2 )); then ok "$1: ended in ${SECS}s, rc $RC"; else no "$1: end of the run" "${SECS}s rc=$RC want $2"; fi
    if [[ "$(grep -c "interrupted by signal (rc=$2)" "$W/out")" == 1 ]] && ! grep -qE 'aborted|Completed' "$W/out"; then
        ok "$1: one 'interrupted' line, no 'aborted', no 'Completed'"; else no "$1: messages" "$(tr '\n' '|' < "$W/out")"; fi
    if [[ -z "$(left)" ]]; then ok "$1: no temp file left"; else no "$1: temp files left" "$(left)"; fi
}

echo "--- S1. stop during the collection ---"
for s in TERM:143 INT:130 HUP:129; do
    fresh; start nft; wait_ready || no "S1 ${s%:*}: the run did not reach nft" "$(tail -2 "$W/out")"
    # what a run has open in the middle of a write
    for f in metrics.cache bandwidth_state.dat bandwidth_peaks.dat collection.run_count metrics/combined.json metrics/dynamic.json; do : > "$C/$f.tmp"; done
    : > "$W/run/softnet_state.dat.tmp"
    stop "${s%:*}"; verdict "S1 ${s%:*}" "${s#*:}"
done

echo "--- S2. stop during a command whose failure is tolerated ---"
fresh; start collect; wait_ready || no "S2 the run did not reach curl" "$(tail -2 "$W/out")"
stop TERM; verdict "S2 TERM" 143

echo "--- S3. stop during a connector export ---"
fresh; start connector
# v1.242: curl gets the password on a pipe, so no file holds it at any time
if wait_ready && ! grep -rq 'test-secret' "$W/scratch" "$W/run"; then ok "S3 curl runs and no scratch file holds the password"; else no "S3 precondition" "$(tail -3 "$W/out")"; fi
stop TERM; verdict "S3 TERM" 143

echo "--- S4. a run that is not stopped ---"
fresh; start none; RC=0; wait "$PID" || RC=$?
if (( RC == 0 )) && grep -q 'Completed: 2 export targets' "$W/out" && [[ -z "$(left)" ]]; then ok "S4 completes, both targets, no temp file left"
else no "S4" "rc=$RC left=[$(left)] $(tail -2 "$W/out")"; fi

echo "--- S5. lock timeout ---"
fresh; ( exec 9>"$C/exporter.lock"; flock 9; : > "$W/ready"; sleep 6 ) & H=$!
wait_ready; : > "$C/metrics.cache.tmp"
start none; RC=0; wait "$PID" || RC=$?; kill "$H" 2>/dev/null
if (( RC == 1 )) && [[ -e "$C/metrics.cache.tmp" ]]; then ok "S5 rc 1, the temp file of the lock holder is kept"; else no "S5" "rc=$RC left=[$(left)]"; fi

echo "=== PASS=$PASS FAIL=$FAIL ==="
(( FAIL == 0 ))
