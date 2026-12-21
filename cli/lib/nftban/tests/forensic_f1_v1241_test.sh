#!/usr/bin/env bash
# =============================================================================
# NFTBan - nftban forensic (F1): truth contract, coverage classes, exemption, budget, read-only
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="forensic_f1_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="v1.241 F1 (FEAT-FORENSIC-INDEPENDENT-READ-ONLY-MODULE): drives the real nftban_cmd_forensic against PATH stubs (nft, journalctl, systemctl, uptime, id, flock) and a sandbox tree whose log timestamps are generated relative to the test clock. Rows: TC (truth contract, rc, forbidden words, JSON schema JS-01), WL-01 (whitelisted address investigated, SUPPRESSION_POSSIBLE), CV (INACTIVITY via K3/K2, UNKNOWN_COVERAGE without proof, K2 spacing above tau, missing rotation member PROVEN_GAP, writer restart POTENTIAL_INTERRUPTION, mtime never proof), EX-05 (package change in window), historical exemption from a daemon refusal line, SU-03 (IPC down, jq missing), WN (inclusive window bounds, rc 4), RG-01 (no planned verb), RL-09 (aggregate budget fair share, scaled with the lower-only seam), P2 (EACCES stub on _forensic_open_stream), P1 (setpriv 65534, root only, validity guard), P1b (unsearchable data/log dir -> UNAVAILABLE, never ABSENT), RO-H1 (sandbox byte identity), RO-H2 (nft verbs, IPC methods, traps), RO-S1 (static audit). In-memory/sandbox test, reserved documentation IPs only, no traffic or firewall change."
#
# meta:inventory.files="forensic_f1_v1241_test.sh"
# meta:inventory.binaries="bash,jq,awk,gzip,sha256sum,setpriv"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_LOG_DIR,NFTBAN_DATA_DIR,NFTBAN_FORENSIC_MAX_READ_BYTES"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (the P1 row needs root to set up and is SKIPPED otherwise)"
# meta:ta.id="forensic_f1_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="forensic"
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
LIBROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }
skip() { SKIP=$((SKIP + 1)); echo "SKIP: $*"; }
chk()  { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

TOP="$(mktemp -d "${TMPDIR:-/tmp}/forensic_f1.XXXXXX")"
chmod 0755 "$TOP"
trap 'rm -rf -- "$TOP"' EXIT
NOW=$(date +%s)
U=$((NOW - 120))                     # --until of every run (fixed window end)
UISO=$(date -u -d "@$U" +%Y-%m-%dT%H:%M:%SZ)
S=$((U - 86400))                     # default since
SUBJ=203.0.113.7                     # documentation address (RFC 5737)
OTHER=198.51.100.20
WLIP=192.0.2.10

lt()  { date -u -d "@$1" '+%Y-%m-%d %H:%M:%S'; }
bl()  { date -u -d "@$1" '+%Y-%m-%d|%H:%M:%S'; }

# ---------------------------------------------------------------------------
# stubs
# ---------------------------------------------------------------------------
mk_stubs() { # <sb>
    local sb="$1" b="$1/bin"
    mkdir -p "$b"
    cat > "$b/nft" <<'EOF'
#!/bin/bash
SB="${FX_SB:?}"; printf '%s\n' "$*" >> "$SB/nft.argv"
[[ "${NFT_MODE:-ok}" == eperm ]] && { echo "Error: Operation not permitted (you must be root)" >&2; exit 1; }
j=0; [[ "$1" == -j ]] && { j=1; shift; }
case "$1 $2" in
  "list sets")
    fam="$3"; printf '{"nftables":[{"metainfo":{}}'
    while read -r f n t; do [[ "$f" == "$fam" ]] && printf ',{"set":{"family":"%s","name":"%s","table":"nftban","type":"%s"}}' "$f" "$n" "$t"; done < "$SB/nft.sets"
    printf ']}\n' ;;
  "get element")
    set_name="$5"; ip="${6#\{ }"; ip="${ip% \}}"
    grep -q "^$set_name $ip\( \|$\)" "$SB/nft.members" 2>/dev/null && { echo "ok"; exit 0; }
    echo "Error: Could not process rule: No such file or directory" >&2; exit 1 ;;
  "list set")
    set_name="$5"
    if (( j )); then
      printf '{"nftables":[{"set":{"name":"%s","elem":[' "$set_name"; f=1
      while read -r s ip tmo exp; do [[ "$s" == "$set_name" ]] || continue; (( f )) || printf ','; f=0
        printf '{"elem":{"val":"%s","timeout":%s,"expires":%s}}' "$ip" "${tmo:-0}" "${exp:-0}"; done < "$SB/nft.members"
      printf ']}}]}\n'
    else
      printf 'table %s nftban {\n set %s {\n elements = { ' "$4" "$set_name"
      awk -v s="$set_name" '$1 == s { printf "%s, ", $2 }' "$SB/nft.members"; printf '}\n }\n}\n'
    fi ;;
  *) exit 1 ;;
esac
EOF
    cat > "$b/journalctl" <<'EOF'
#!/bin/bash
SB="${FX_SB:?}"; printf '%s\n' "$*" >> "$SB/journalctl.argv"
unit="" a="" z="" n=""
while [[ $# -gt 0 ]]; do case "$1" in -u) unit="$2"; shift 2 ;; -S) a="${2#@}"; shift 2 ;; -U) z="${2#@}"; shift 2 ;; -n) n="$2"; shift 2 ;; *) shift ;; esac; done
f="$SB/j/$unit"; [[ -f "$f" ]] || exit 0
[[ -n "${JOURNAL_SLEEP:-}" ]] && sleep "$JOURNAL_SLEEP"
if [[ -n "$n" ]]; then awk -v a="${a:-0}" -v z="${z:-9999999999}" '{ t = $1; sub(/\..*/, "", t); if (t >= a && t <= z) l = $0 } END { if (l != "") print l }' "$f"
else awk -v a="${a:-0}" -v z="${z:-9999999999}" '{ t = $1; sub(/\..*/, "", t); if (t >= a && t <= z) print }' "$f"; fi
EOF
    cat > "$b/systemctl" <<'EOF'
#!/bin/bash
SB="${FX_SB:?}"; printf '%s\n' "$*" >> "$SB/systemctl.argv"
case "$1" in
  show) [[ -f "$SB/st/start" ]] && date -u -d "@$(cat "$SB/st/start")" '+%a %Y-%m-%d %H:%M:%S UTC'; exit 0 ;;
  is-active) cat "$SB/st/active" 2>/dev/null || echo active; exit 0 ;;
  *) exit 1 ;;
esac
EOF
    cat > "$b/uptime" <<'EOF'
#!/bin/bash
[[ "$1" == -s ]] && date -u -d "@$(cat "${FX_SB:?}/st/boot")" '+%Y-%m-%d %H:%M:%S'
EOF
    cat > "$b/id" <<'EOF'
#!/bin/bash
case "$1" in -u) echo 65534 ;; -un) echo nobody ;; -nG) echo "nogroup ${FAKE_GROUPS:-}" ;; *) /usr/bin/id "$@" ;; esac
EOF
    cat > "$b/flock" <<'EOF'
#!/bin/bash
echo "flock $*" >> "${FX_SB:?}/trap.log"; exit 1
EOF
    chmod 0755 "$b"/*
    # PATH without jq (SU-03)
    mkdir -p "$sb/nojq"
    local x
    for x in /usr/bin/* /bin/*; do
        [[ "${x##*/}" == jq ]] && continue
        [[ -e "$sb/nojq/${x##*/}" ]] || ln -s "$x" "$sb/nojq/${x##*/}" 2>/dev/null || true
    done
    cat > "$sb/driver.sh" <<'EOF'
#!/bin/bash
source "$NFTBAN_LIB_DIR/lib/nftban_botguard_explain.sh"
nft_ipc_request() {
    printf '%s\n' "$1" >> "$FX_SB/ipc.log"
    [[ "${BG_MODE:-up}" == down ]] && return 1
    printf '{"success":true,"data":{"cache_available":true,"present":false,"state":"none"}}'
}
nftban_http_read_incremental()      { echo "nftban_http_read_incremental" >> "$FX_SB/trap.log"; return 1; }
nftban_botscan_reap_consumed_spool() { echo "nftban_botscan_reap_consumed_spool" >> "$FX_SB/trap.log"; return 1; }
nftban_botscan_reclaim_spool()       { echo "nftban_botscan_reclaim_spool" >> "$FX_SB/trap.log"; return 1; }
source "$NFTBAN_LIB_DIR/cli/cmd_forensic.sh"
if [[ -n "${P2_TARGET:-}" ]]; then
    eval "$(declare -f _forensic_open_stream | sed '1s/_forensic_open_stream/_fx_orig_open_stream/')"
    _forensic_open_stream() {
        if [[ "$1" == "$P2_TARGET" ]]; then echo "$1" >> "$FX_SB/p2.log"; echo "Permission denied: $1" >&2; return 13; fi
        _fx_orig_open_stream "$@"
    }
fi
rc=0; nftban_cmd_forensic "$@" || rc=$?
exit "$rc"
EOF
    chmod 0755 "$sb/driver.sh"
}

# ---------------------------------------------------------------------------
# sandbox with a quiet, demonstrably covered history (no record of SUBJ)
# ---------------------------------------------------------------------------
mk_base() { # <name> -> sandbox path in $SB
    SB="$TOP/$1"; mkdir -p "$SB"/{etc/whitelist.d,lib/botscan,lib/state,lib/feeds,log/update-runs,j,st}
    mk_stubs "$SB"
    : > "$SB/nft.argv"; : > "$SB/ipc.log"; : > "$SB/trap.log"; : > "$SB/journalctl.argv"; : > "$SB/systemctl.argv"
    printf 'ip whitelist_ipv4 ipv4_addr\nip blacklist_ipv4 ipv4_addr\nip blacklist_manual_ipv4 ipv4_addr\nip6 whitelist_ipv6 ipv6_addr\nip6 blacklist_ipv6 ipv6_addr\n' > "$SB/nft.sets"
    : > "$SB/nft.members"
    echo $((S - 5 * 86400)) > "$SB/st/start"; echo active > "$SB/st/active"; echo $((S - 9 * 86400)) > "$SB/st/boot"
    printf '# NFTBan never-ban exemption list\n' > "$SB/lib/botscan/exempt.list"
    printf '# whitelist\n' > "$SB/etc/whitelist.d/99-manual.conf"
    # bans.log: anchor in .1 (2 days before since), other addresses inside the window
    printf '%s|login|%s|ZZ|BANNED|ssh_invalid_user|a1|900|temp\n' "$(bl $((S - 2 * 86400)))" "$OTHER" > "$SB/log/bans.log.1"
    { printf '%s|login|%s|ZZ|BANNED|ssh_invalid_user|a2|900|temp\n' "$(bl $((S + 3600)))" "$OTHER"
      printf '%s|login|%s|ZZ|BANNED|ssh_invalid_user|a3|900|temp\n' "$(bl $((S + 40000)))" "$OTHER"; } > "$SB/log/bans.log"
    # nftband journal: anchor + LoginMon heartbeat every 5 min
    awk -v a=$((S - 3600)) -v z="$U" 'BEGIN { print a ".000001 lab nftband[1]: x [EVENT] module_start: nftband"
        for (t = a + 600; t <= z; t += 300) print t ".000001 lab nftband[1]: x [LOGINMON] loginmon_source_binding_heartbeat resolved_by=heartbeat sources=4 state=running" }' > "$SB/j/nftband"
    # botscan.log anchor + processor run lines every 10 min (K2)
    printf '%s|botscan|%s|3600|SIGNAL|Matched patterns: X\n' "$(date -u -d "@$((S - 2 * 86400))" +%Y-%m-%dT%H:%M:%S+00:00)" "$OTHER" > "$SB/log/botscan.log"
    awk -v a=$((S - 1800)) -v z="$U" -v gap="${K2_GAP_AT:-0}" 'BEGIN {
        for (t = a; t <= z; t += 600) { if (gap > 0 && t > gap && t < gap + 3000) continue
            print t ".000001 lab nftban-botscan[2]: [botscan-processor] Clock 3 batch scan started (soft budget=180s)" } }' > "$SB/j/nftban-botscan"
    # portscan-classic.log: K1 lines every 15 min + anchor
    awk -v a=$((S - 2700)) -v z="$U" 'function lt(t) { return strftime("%Y-%m-%d %H:%M:%S", t, 1) }
        BEGIN { print "[" lt(a - 86400) "] [CLASSIC] [INFO] PORTSCAN_SHADOW src_ip=198.51.100.20 action=allow"
        for (t = a; t <= z; t += 900) print "[" lt(t) "] [CLASSIC] [INFO] Starting stealth aggregation (since=15m, ban=true)" }' > "$SB/log/portscan-classic.log"
    printf '[%s] [CLASSIC] [INFO] PENALTY promote 198.51.100.20\n' "$(lt $((S - 3 * 86400)))" > "$SB/log/ddos-classic.log"
    awk -v a=$((S - 2700)) -v z="$U" 'function lt(t) { return strftime("%Y-%m-%d %H:%M:%S", t, 1) }
        BEGIN { for (t = a; t <= z; t += 900) { print "[" lt(t) "] [INFO] [9/10] DDoS penalty ladder scan..."; print "[" lt(t) "] [INFO] DDoS penalty scan: OK" } }' > "$SB/log/maintenance.log"
    printf '[%s] [INFO] Login monitor initialized successfully\n' "$(lt $((S - 4 * 86400)))" > "$SB/log/login-monitor.log"
    printf '[%s] [INFO] Starting journal monitor for ssh\n' "$(lt $((S + 7200)))" >> "$SB/log/login-monitor.log"
    printf '{}\n' > "$SB/lib/state/permanent_bans.json"
    # Explicit paths (no recursive chmod): the fixture dirs created above and their files.
    # nojq holds only symlinks to system binaries; chmod follows symlinks, so they are skipped.
    local _p; for _p in "$SB" "$SB"/* "$SB"/{etc,lib,log}/* "$SB"/{etc,lib,log}/*/* "$SB"/{j,st,bin}/*; do
        [[ -e "$_p" && ! -L "$_p" ]] && chmod a+rX "$_p"; done
}

# run <outfile-base> [args...]: JSON run (stdout), stderr and rc kept
run() {
    local o="$1"; shift
    local path="$SB/bin:/usr/local/bin:/usr/bin:/bin"
    [[ "${PATHMODE:-}" == nojq ]] && path="$SB/bin:$SB/nojq"
    local rc=0
    env -i HOME=/nonexistent LC_ALL=C.UTF-8 TZ=UTC PATH="$path" FX_SB="$SB" NFTBAN_NO_BANNER=1 \
        NFTBAN_LIB_DIR="$LIBROOT" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/lib" NFTBAN_LOG_DIR="$SB/log" \
        NFTBAN_FEEDS_DIR="$SB/lib/feeds" NFTBAN_DAEMON_SOCKET="$SB/none.sock" FAKE_GROUPS="${FAKE_GROUPS-systemd-journal}" \
        BG_MODE="${BG_MODE:-up}" NFT_MODE="${NFT_MODE:-ok}" P2_TARGET="${P2_TARGET:-}" \
        NFTBAN_FORENSIC_MAX_READ_BYTES="${MAXB:-}" \
        bash "$SB/driver.sh" "$@" > "$o.out" 2> "$o.err" || rc=$?
    echo "$rc" > "$o.rc"
}
J() { jq -e "$2" "$1.out" >/dev/null 2>&1; }
src() { jq -r --arg i "$2" ".sources[] | select(.id == \$i) | $3" "$1.out" 2>/dev/null; }
rcis() { [[ "$(cat "$1.rc")" == "$2" ]]; }

FORBID='clean|safe|not malicious|no threat|benign|no activity'
FOOTER='ABSENT means no recorded event in a demonstrably covered window; it does not mean no activity, no threat or no exemption.'
no_forbidden() { ! grep -vF "$FOOTER" "$1" | grep -qiE "$FORBID"; }

JS01='.schema == "nftban.forensic.ip/1" and (.execution_status | IN("SUCCESS","PARTIAL"))
 and ((.execution_reason == null) == (.execution_status == "SUCCESS"))
 and (.evidence_coverage | IN("FULL","PARTIAL","NONE"))
 and (.investigation_completeness.state | IN("INCOMPLETE","COMPLETE_WITHIN_SCOPE"))
 and .threat_assessment == "NOT AVAILABLE" and .detection_summary.actual_activity == "NOT ESTABLISHED"
 and (.detection_summary | has("recorded_detections") and has("historical_exemption"))
 and has("current_enforcement") and has("historical_enforcement_evidence") and has("predicted_enforcement")
 and (.exemption | has("configured_now") and has("effective_now") and has("historical"))
 and ([.sources[].evidence_presence] | all(IN("PRESENT","ABSENT","SUPPRESSION_POSSIBLE","UNAVAILABLE","NOT_COLLECTED","INDETERMINATE")))
 and ([.sources[] | select(.temporal_coverage.status? | IN("FULL","PARTIAL","NONE")) | .temporal_coverage
       | (.classes | all(IN("INACTIVITY","PROVEN_GAP","POTENTIAL_INTERRUPTION","UNKNOWN_COVERAGE")))
         and has("intervals") and (.evidence | has("anchor") and has("chain") and has("continuity") and has("proven_gaps")
         and has("interruptions") and has("read_failures") and has("clock_anomalies") and has("budget"))] | all)
 and ([.. | objects | has("threshold_s")] | any | not)
 and (.limits | has("read_bytes_total") and has("allocation") and has("caps_hit"))'
# T0 / TC-10: no ABSENT without FULL; no number for an unread source
T0='([.sources[] | select(.evidence_presence == "ABSENT" and (.temporal_coverage.status | IN("FULL","POINT_IN_TIME") | not))] | length == 0)
 and ([.sources[] | select(.evidence_presence | IN("UNAVAILABLE","NOT_COLLECTED")) | select(.records_in_window != null)] | length == 0)'

ALL_OUTS=()
std_checks() { # <o> <label>
    ALL_OUTS+=("$1")
    chk "$2 JS-01 schema" J "$1" "$JS01"
    chk "$2 T0 (no ABSENT without FULL, no number for an unread source)" J "$1" "$T0"
}

echo "=== nftban forensic F1 (sandbox $TOP, window end $UISO) ==="
echo "In-memory/sandbox test, documentation IPs only (RFC 5737 / RFC 3849), no traffic or firewall change."

# --- CV-10 / TC base: quiet, covered window --------------------------------------------------
mk_base base
SHA_BEFORE=$(cd "$SB" && find etc lib log -printf '%p %m %s\n' | sort; cd "$SB" && find etc lib log -type f -exec sha256sum {} + | sort)
run "$SB/r1" ip "$SUBJ" --until "$UISO" --json
std_checks "$SB/r1" "BASE"
chk "BASE rc 0 SUCCESS" rcis "$SB/r1" 0
chk "BASE WN-01 default width 86400" J "$SB/r1" '.window.width_s == 86400 and .window.until == "'"$UISO"'"'
chk "CV-10 banlog ABSENT FULL INACTIVITY (K3)" J "$SB/r1" '.sources[] | select(.id=="banlog") | .evidence_presence=="ABSENT" and .temporal_coverage.status=="FULL" and .temporal_coverage.classes==["INACTIVITY"] and (.temporal_coverage.evidence.continuity.signals|index("K3")) and (.temporal_coverage.intervals[0].proof|test("^no records; writer continuity proved by"))'
chk "CV-10 botscan ABSENT FULL via K2" J "$SB/r1" '.sources[] | select(.id=="detector.botscan") | .evidence_presence=="ABSENT" and .temporal_coverage.status=="FULL" and .temporal_coverage.evidence.continuity.tolerance_s==1800'
chk "CV-12 loginmon INDETERMINATE UNKNOWN_COVERAGE, no signal" J "$SB/r1" '.sources[] | select(.id=="detector.loginmon") | .evidence_presence=="INDETERMINATE" and .temporal_coverage.classes==["UNKNOWN_COVERAGE"] and .temporal_coverage.evidence.continuity.signals==[]'
chk "TC-10 recorded detections not ABSENT while a source is INDETERMINATE" J "$SB/r1" '.detection_summary.recorded_detections=="INDETERMINATE" and .detection_summary.historical_exemption=="INDETERMINATE"'
chk "TC raw HTTP NOT_COLLECTED (phase F2), app layer out of scope" J "$SB/r1" '[.sources[]|select(.id=="http.raw_access_logs" or .id=="app.layer")|.evidence_presence]==["NOT_COLLECTED","NOT_COLLECTED"] and (.investigation_completeness.reasons|index("raw_http NOT_COLLECTED (F2)"))'
chk "TC predicted enforcement labelled a prediction" J "$SB/r1" '.predicted_enforcement.label=="prediction of current policy, not evidence"'
run "$SB/r1t" ip "$SUBJ" --until "$UISO"
ALL_OUTS+=("$SB/r1t")
order=$(grep -E '^(Execution status|Reason|Evidence coverage|Investigation|Threat assessment)[.][.]' "$SB/r1t.out" | sed 's/\..*//' | paste -sd, -)
chk "TC human: status block order" test "$order" = "Execution status,Evidence coverage,Investigation,Threat assessment"
chk "TC human: Investigation INCOMPLETE, Threat NOT AVAILABLE, Actual activity NOT ESTABLISHED" bash -c "grep -qx 'Investigation........ INCOMPLETE' $SB/r1t.out && grep -qx 'Threat assessment.... NOT AVAILABLE' $SB/r1t.out && grep -qx '  Actual activity: NOT ESTABLISHED' $SB/r1t.out"
chk "TC human: footer and rc sentence" bash -c "grep -qxF '$FOOTER' $SB/r1t.out && grep -qxF 'rc 0 means the command ran; read the report for the evidence.' $SB/r1t.out"
chk "TC human: raw HTTP NOT_COLLECTED (phase F2)" grep -qE '^  raw HTTP log analysis +NOT_COLLECTED +\(phase F2\)$' "$SB/r1t.out"
chk "CV-10 human: 'no records; writer continuity proved by' on the bans.log row" grep -qE '^  bans.log \+ rotated +ABSENT +FULL \(no records; writer continuity proved by K3\)' "$SB/r1t.out"

# --- CV-16: mtimes moved to --until: classes/status/presence unchanged ------------------------
cp -a "$SB" "$TOP/mtime"; SB0="$SB"; SB="$TOP/mtime"
sed -i "s#$SB0#$SB#g" "$SB/driver.sh"
find "$SB/log" -type f -exec touch -d "@$U" {} +
run "$SB/r" ip "$SUBJ" --until "$UISO" --json
chk "CV-16 mtime never changes classes/status/presence" bash -c "diff <(jq -c '[.sources[]|{id,evidence_presence,s:.temporal_coverage.status,c:.temporal_coverage.classes}]' $SB0/r1.out) <(jq -c '[.sources[]|{id,evidence_presence,s:.temporal_coverage.status,c:.temporal_coverage.classes}]' $SB/r.out) >/dev/null"
SB="$SB0"

# --- PRESENT + current enforcement (TC-01-like) ------------------------------------------------
mk_base present
printf '%s|login|%s|ZZ|BANNED|ssh_root_attempt|b1|900|temp\n' "$(bl $((U - 600)))" "$SUBJ" >> "$SB/log/bans.log"
echo "$((U - 590)).000001 lab nftband[1]: x [EVENT] ban: loginmon ip=$SUBJ user= msg=Banning $SUBJ: score=50" >> "$SB/j/nftband"
sort -n -o "$SB/j/nftband" "$SB/j/nftband"
echo "blacklist_ipv4 $SUBJ 900 400" >> "$SB/nft.members"
run "$SB/r" ip "$SUBJ" --until "$UISO" --json
std_checks "$SB/r" "PRESENT"
chk "R1 banlog PRESENT, journal PRESENT, 1 event each" J "$SB/r" '([.sources[]|select(.id=="banlog" or .id=="journal.nftband")|[.evidence_presence,.records_in_window]]==[["PRESENT",1],["PRESENT",1]]) and .detection_summary.recorded_detections=="PRESENT"'
chk "current enforcement ENFORCED blacklist_ipv4 with expiry" J "$SB/r" '.current_enforcement.state=="ENFORCED" and (.current_enforcement.sets|map(.name)|index("blacklist_ipv4")) and (.current_enforcement.expiry|test("timed 900s"))'

# --- WL-01: whitelisted address is investigated, not skipped ---------------------------------
mk_base wl
printf '# whitelist\n# office\n192.0.2.0/24  # ADDED_BY=test\n' > "$SB/etc/whitelist.d/99-manual.conf"
echo "whitelist_ipv4 $WLIP" >> "$SB/nft.members"
echo "192.0.2.0/24" >> "$SB/lib/botscan/exempt.list"
run "$SB/r" ip "$WLIP" --until "$UISO" --json
std_checks "$SB/r" "WL-01"
chk "WL-01 rc 0 SUCCESS" bash -c "[[ \$(cat $SB/r.rc) == 0 ]] && jq -e '.execution_status==\"SUCCESS\"' $SB/r.out >/dev/null"
chk "WL-01 configured now whitelist.d/99-manual.conf:3 192.0.2.0/24" J "$SB/r" '.exemption.configured_now.state=="PRESENT" and .exemption.configured_now.matches==[{"file":"whitelist.d/99-manual.conf","line":3,"entry":"192.0.2.0/24"}]'
chk "WL-01 effective now: kernel member + daemon list member, class not exposed" J "$SB/r" '.exemption.effective_now=={"kernel_whitelist":"member","daemon_never_ban_list":"member","class":"not exposed in F1"}'
chk "WL-01 historical INDETERMINATE" J "$SB/r" '.exemption.historical.state=="INDETERMINATE"'
chk "WL-01 BotScan/PortScan/DDoS SUPPRESSION_POSSIBLE with suppression points" J "$SB/r" '[.sources[]|select(.id|IN("detector.botscan","detector.portscan","detector.ddos"))|[.evidence_presence,.suppression_point]]==[["SUPPRESSION_POSSIBLE","nftban_botscan.sh:1710"],["SUPPRESSION_POSSIBLE","nftban_portscan_classic.sh:1192"],["SUPPRESSION_POSSIBLE","nftban_ddos_classic.sh:1640"]] and .detection_summary.recorded_detections=="SUPPRESSION_POSSIBLE"'
run "$SB/rt" ip "$WLIP" --until "$UISO"
ALL_OUTS+=("$SB/rt")
chk "WL-01 human: suppression sentence + config line" bash -c "grep -qx '  Exemption suppresses enforcement, not investigation.' $SB/rt.out && grep -qE '^  Configured now\.+ whitelist.d/99-manual.conf:3  192.0.2.0/24$' $SB/rt.out"

# --- historical exemption from a daemon refusal line -----------------------------------------
mk_base histex
echo "$((U - 3000)).000001 lab nftband[1]: x [BAN] REFUSED (never-ban exempt: whitelist) ip=$SUBJ source=botscan" >> "$SB/j/nftband"
sort -n -o "$SB/j/nftband" "$SB/j/nftband"
run "$SB/r" ip "$SUBJ" --until "$UISO" --json
chk "historical exemption PRESENT from the refusal line; detectors SUPPRESSION_POSSIBLE" J "$SB/r" '.exemption.historical.state=="PRESENT" and (.exemption.historical.points|length==1) and .detection_summary.historical_exemption=="PRESENT" and ([.sources[]|select(.id=="detector.botscan")|.evidence_presence]==["SUPPRESSION_POSSIBLE"])'

# --- CV-11: no continuity proof for bans.log -------------------------------------------------
mk_base cv11
rm -f "$SB/st/start"
run "$SB/r" ip "$SUBJ" --until "$UISO" --json
std_checks "$SB/r" "CV-11"
chk "CV-11 banlog INDETERMINATE UNKNOWN_COVERAGE 'no continuity proof'" J "$SB/r" '.sources[]|select(.id=="banlog")|.evidence_presence=="INDETERMINATE" and .temporal_coverage.classes==["UNKNOWN_COVERAGE"] and (.temporal_coverage.reasons[0]|test("^no continuity proof"))'

# --- CV-14: one 50-min stretch without K2 points (tau 30 min) ---------------------------------
K2_GAP_AT=$((S + 20000)) mk_base cv14
run "$SB/r" ip "$SUBJ" --until "$UISO" --json
std_checks "$SB/r" "CV-14"
chk "CV-14 botscan INDETERMINATE [INACTIVITY,UNKNOWN_COVERAGE], one uncovered stretch > tau" J "$SB/r" '.sources[]|select(.id=="detector.botscan")|.evidence_presence=="INDETERMINATE" and .temporal_coverage.classes==["INACTIVITY","UNKNOWN_COVERAGE"] and (.temporal_coverage.evidence.continuity.uncovered|length==1) and .temporal_coverage.evidence.continuity.tolerance_s==1800'

# --- C2: missing numbered member -> PROVEN_GAP -----------------------------------------------
mk_base gap
mv "$SB/log/bans.log.1" "$SB/log/bans.log.3"; printf '%s|login|%s|ZZ|BANNED|x|c1|900|temp\n' "$(bl $((S + 100)))" "$OTHER" > "$SB/log/bans.log.1"
gzip "$SB/log/bans.log.3"
run "$SB/r" ip "$SUBJ" --until "$UISO" --json
chk "C2 member .2 missing -> PROVEN_GAP, INDETERMINATE" J "$SB/r" '.sources[]|select(.id=="banlog")|.evidence_presence=="INDETERMINATE" and (.temporal_coverage.classes|index("PROVEN_GAP")) and .temporal_coverage.evidence.chain.missing==[".2"]'

# --- C4: writer restart in the window -> POTENTIAL_INTERRUPTION ------------------------------
mk_base restart
echo $((S + 3600)) > "$SB/st/start"
run "$SB/r" ip "$SUBJ" --until "$UISO" --json
chk "C4 writer restart -> POTENTIAL_INTERRUPTION, never 'lost'" bash -c "jq -e '.sources[]|select(.id==\"banlog\")|.evidence_presence==\"INDETERMINATE\" and (.temporal_coverage.classes|index(\"POTENTIAL_INTERRUPTION\")) and (.temporal_coverage.classes|index(\"PROVEN_GAP\")|not)' $SB/r.out >/dev/null && ! grep -qi 'lost' $SB/r.out"

# --- EX-05: package change in the window -----------------------------------------------------
mk_base ex05
mkdir -p "$SB/log/update-runs/$(date -u -d "@$((S + 5000))" +%Y%m%dT%H%M%SZ)-4242"
run "$SB/r" ip "$SUBJ" --until "$UISO" --json
chk "EX-05 package change inside the window shown" J "$SB/r" '.host_changes_in_window.presence=="PRESENT" and (.host_changes_in_window.events|length==1)'
run "$SB/rt" ip "$SUBJ" --until "$UISO"
chk "EX-05 human: 'exemption and policy inputs may have changed at'" grep -q 'exemption and policy inputs may have changed at' "$SB/rt.out"
run "$SB/r2" ip "$SUBJ" --until "$(date -u -d "@$((S + 4000))" +%Y-%m-%dT%H:%M:%SZ)" --json
chk "EX-05 --until before the change: not shown" J "$SB/r2" '.host_changes_in_window.presence=="ABSENT"'

# --- SU-03: IPC down; jq missing ----------------------------------------------------------------
mk_base su03
BG_MODE=down run "$SB/r" ip "$SUBJ" --until "$UISO" --json
chk "SU-03 IPC down: BotGuard UNAVAILABLE, rc 3, other sources still reported" bash -c "[[ \$(cat $SB/r.rc) == 3 ]] && jq -e '(.sources[]|select(.id==\"botguard.cache\")|.evidence_presence==\"UNAVAILABLE\") and .execution_reason==\"Collector unavailable\" and ([.sources[]|select(.id==\"banlog\")|.evidence_presence]==[\"ABSENT\"])' $SB/r.out >/dev/null"
PATHMODE=nojq run "$SB/rn" ip "$SUBJ" --until "$UISO"
ALL_OUTS+=("$SB/rn")
chk "SU-03 jq missing: jq-dependent sources UNAVAILABLE(jq missing), rc 3" bash -c "[[ \$(cat $SB/rn.rc) == 3 ]] && grep -qE '^  kernel sets +UNAVAILABLE\(jq missing\)' $SB/rn.out && grep -qE '^  permanent record +UNAVAILABLE\(jq missing\)' $SB/rn.out"

# --- WN: inclusive bounds, rc 4 ---------------------------------------------------------------
mk_base wn
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
run "$SB/a" ip "$SUBJ" --since "$(iso $((U - 604800)))" --until "$UISO" --json
run "$SB/b" ip "$SUBJ" --since "$(iso $((U - 604801)))" --until "$UISO" --json
run "$SB/c" ip "$SUBJ" --since "$(iso $((U - 2592000)))" --until "$UISO" --long-window --json
run "$SB/d" ip "$SUBJ" --since "$(iso $((U - 2592001)))" --until "$UISO" --long-window --json
run "$SB/e" ip "$SUBJ" --since 7d --json
chk "WN 604800 s accepted" bash -c "[[ \$(cat $SB/a.rc) != 4 ]] && jq -e '.window.width_s==604800' $SB/a.out >/dev/null"
chk "WN 604801 s refused rc 4 naming --long-window" bash -c "[[ \$(cat $SB/b.rc) == 4 ]] && jq -e '.execution_status==\"REFUSED\" and (.reason|test(\"--long-window\"))' $SB/b.out >/dev/null"
chk "WN 2592000 s with --long-window accepted" bash -c "[[ \$(cat $SB/c.rc) != 4 ]] && jq -e '.window.width_s==2592000 and .window.long_window==true and .limits.read_bytes_total==268435456 and .limits.wall_time_s==120' $SB/c.out >/dev/null"
chk "WN 2592001 s refused rc 4 even with --long-window" bash -c "[[ \$(cat $SB/d.rc) == 4 ]]"
chk "WN --since 7d without --until = exactly 604800 s" J "$SB/e" '.window.width_s==604800'
run "$SB/f" ip "$SUBJ" --until 2099-01-01T00:00:00Z; run "$SB/g" ip 203.0.113.300; run "$SB/h" ip "$SUBJ" --since "$UISO" --until "$UISO"; run "$SB/i" ip "$SUBJ" --bogus
chk "WN future --until / invalid IP / zero width / unknown flag -> rc 1" bash -c "for x in f g h i; do [[ \$(cat $SB/\$x.rc) == 1 ]] || exit 1; done"

# --- TC-09: IPv6 and IPv4-mapped ---------------------------------------------------------------
mk_base v6
printf '2001:db8::/32\n' >> "$SB/etc/whitelist.d/99-manual.conf"
run "$SB/a" ip 2001:DB8::10 --until "$UISO" --json
run "$SB/b" ip ::ffff:192.0.2.10 --until "$UISO" --json
chk "TC-09 IPv6 resolves (family ipv6, whitelist.d match); mapped form canonicalised" bash -c "jq -e '.subject==({\"ip\":\"2001:db8::10\",\"family\":\"ipv6\"}) and .exemption.configured_now.state==\"PRESENT\"' $SB/a.out >/dev/null && jq -e '.subject.ip==\"192.0.2.10\"' $SB/b.out >/dev/null"

# --- RG-01 / help (CL-01) -----------------------------------------------------------------------
mk_base rg
for v in "domain example.test" "audit coverage" "export x" "verify x"; do
    # shellcheck disable=SC2086
    run "$SB/v" $v
    chk "RG-01 '$v' -> unknown subcommand, non-zero rc" bash -c "[[ \$(cat $SB/v.rc) != 0 ]] && grep -q 'unknown forensic command' $SB/v.err"
done
run "$SB/help" help
chk "RG-01 help: only status and ip + 'further families' line, no planned verb" bash -c "grep -q 'Further families are planned and not available in this version.' $SB/help.out && ! grep -qiE '^ *(domain|audit|export|verify)( |$)' $SB/help.out && grep -qE '^  status ' $SB/help.out && grep -qE '^  ip <IP> ' $SB/help.out"
chk "CL-01 help carries the HLD §10 claims text" bash -c "tr '\n' ' ' < $SB/help.out | tr -s ' ' | grep -qF 'BotScan, PortScan (classic) and the DDoS ladder do not record exempt sources. \`nftban forensic ip\` reports this as SUPPRESSION_POSSIBLE. Raw HTTP log analysis is not part of this version (NOT_COLLECTED, phase F2); the investigation of an exempt source is therefore incomplete.'"
chk "CL-02 help asserts no detection of whitelisted/exempt sources" bash -c "! grep -inE 'detect(s|ion)?[^.]*(whitelist|exempt|trusted)' $SB/help.out"
chk "TC help states the rc sentence" grep -qF 'rc 0 means the command ran; read the report for the evidence.' "$SB/help.out"

# --- RL-09 (scaled): aggregate budget, fair share, pass 2 ---------------------------------------
mk_base budget
# bans.log history much larger than the budget (other addresses), subject line in the live file
awk -v a=$((S + 10)) -v ip="$OTHER" 'BEGIN { for (i = 0; i < 60000; i++) { t = a + i; printf "%s|login|%s|ZZ|BANNED|ssh_invalid_user|%016d|900|temp\n", strftime("%Y-%m-%d|%H:%M:%S", t, 1), ip, i } }' > "$SB/log/bans.log"
printf '%s|login|%s|ZZ|BANNED|ssh_root_attempt|b9|900|temp\n' "$(bl $((U - 60)))" "$SUBJ" >> "$SB/log/bans.log"
MAXB=2097152 run "$SB/r" ip "$SUBJ" --until "$UISO" --json
std_checks "$SB/r" "RL-09"
chk "RL-09 rc 3 PARTIAL 'Resource limit reached', bans.log PRESENT kept" bash -c "[[ \$(cat $SB/r.rc) == 3 ]] && jq -e '.execution_reason==\"Resource limit reached\" and (.sources[]|select(.id==\"banlog\")|.evidence_presence==\"PRESENT\")' $SB/r.out >/dev/null"
chk "RL-09 only banlog in caps_hit (stop share); sum read <= budget" J "$SB/r" '(.limits.caps_hit|map(.reader))==["banlog"] and .limits.caps_hit[0].stop=="share" and ([.limits.allocation[].read]|add) <= 2097152 and .limits.read_bytes_used <= 2097152'
chk "RL-08 small readers read their whole demand, no stop" J "$SB/r" '[.limits.allocation[]|select(.reader|IN("botscan","ddos","loginmon"))|(.stop==null and .read==.demand_est)]|all'
chk "RL-08 reading order: continuity first" J "$SB/r" '.limits.allocation[0].reader=="continuity"'
MAXB=2097152 run "$SB/rt" ip "$SUBJ" --until "$UISO"
ALL_OUTS+=("$SB/rt")
chk "RL-09 human Reason line names bans.log and the budget" grep -qE '^Reason\.+ Resource limit reached \(read budget 2 MiB total; bans.log stopped at its share ' "$SB/rt.out"
chk "RL-09 human bans.log row 'PARTIAL (resource limit: share)'" grep -qE '^  bans.log \+ rotated +PRESENT +PARTIAL \(resource limit: share\)' "$SB/rt.out"

# --- RL-09p: the same budgeted read with SIGPIPE ignored (systemd services, CI runners) ----------
# The range read was `tail | head -c`; with SIGPIPE ignored tail exited 1 (EPIPE) and a complete
# budgeted read was reported as "Read failure" on top of "Resource limit reached".
mk_base budgetp
awk -v a=$((S + 10)) -v ip="$OTHER" 'BEGIN { for (i = 0; i < 60000; i++) { t = a + i; printf "%s|login|%s|ZZ|BANNED|ssh_invalid_user|%016d|900|temp\n", strftime("%Y-%m-%d|%H:%M:%S", t, 1), ip, i } }' > "$SB/log/bans.log"
printf '%s|login|%s|ZZ|BANNED|ssh_root_attempt|b9|900|temp\n' "$(bl $((U - 60)))" "$SUBJ" >> "$SB/log/bans.log"
( trap '' PIPE; MAXB=2097152 run "$SB/r" ip "$SUBJ" --until "$UISO" --json )
chk "RL-09p SIGPIPE ignored: rc 3, only 'Resource limit reached', bans.log PRESENT, no read failure" bash -c "[[ \$(cat $SB/r.rc) == 3 ]] && jq -e '.execution_reason==\"Resource limit reached\" and (.sources[]|select(.id==\"banlog\")|.evidence_presence==\"PRESENT\")' $SB/r.out >/dev/null"

# --- RL-09g: a gz rotated member larger than the share, SIGPIPE normal and ignored ---------------
# `gzip -dc | head -c` stops gzip with SIGPIPE; where SIGPIPE is ignored gzip exits with EPIPE.
for pm in normal ignored; do
    mk_base "budgetgz_$pm"
    rm -f "$SB/log/bans.log.1"
    awk -v a=$((S + 10)) -v ip="$OTHER" 'BEGIN { for (i = 0; i < 60000; i++) { t = a + i; printf "%s|login|%s|ZZ|BANNED|ssh_invalid_user|%016d|900|temp\n", strftime("%Y-%m-%d|%H:%M:%S", t, 1), ip, i } }' | gzip -c > "$SB/log/bans.log.1.gz"
    chmod a+r "$SB/log/bans.log.1.gz"
    printf '%s|login|%s|ZZ|BANNED|ssh_root_attempt|b9|900|temp\n' "$(bl $((U - 60)))" "$SUBJ" > "$SB/log/bans.log"
    if [[ $pm == ignored ]]; then ( trap '' PIPE; MAXB=2097152 run "$SB/r" ip "$SUBJ" --until "$UISO" --json )
    else MAXB=2097152 run "$SB/r" ip "$SUBJ" --until "$UISO" --json; fi
    chk "RL-09g gz member over the share, SIGPIPE $pm: rc 3, only 'Resource limit reached', banlog stop share, PRESENT, no read failure" bash -c "[[ \$(cat $SB/r.rc) == 3 ]] && jq -e '.execution_reason==\"Resource limit reached\" and (.limits.caps_hit|map(.reader))==[\"banlog\"] and .limits.caps_hit[0].stop==\"share\" and (.sources[]|select(.id==\"banlog\")|.evidence_presence==\"PRESENT\")' $SB/r.out >/dev/null"
done

# --- P2: EACCES through the stub reader ------------------------------------------------------
mk_base p2
rm -f "$SB/log/bans.log.1"
P2_TARGET="$SB/log/bans.log" run "$SB/r" ip "$SUBJ" --until "$UISO" --json
chk "P2 stub called for the target" grep -qxF "$SB/log/bans.log" "$SB/p2.log"
chk "P2 whole source unreadable -> UNAVAILABLE(permission denied), rc 3 Collector unavailable, never ABSENT, no number" bash -c "[[ \$(cat $SB/r.rc) == 3 ]] && jq -e '(.sources[]|select(.id==\"banlog\")|.evidence_presence==\"UNAVAILABLE\" and .records_in_window==null) and (.execution_reason|tostring|test(\"Collector unavailable\"))' $SB/r.out >/dev/null"
mk_base p2b
P2_TARGET="$SB/log/bans.log.1" run "$SB/r" ip "$SUBJ" --until "$UISO" --json
chk "P2 one member unreadable -> Read failure rc 3, INDETERMINATE (PROVEN_GAP)" bash -c "[[ \$(cat $SB/r.rc) == 3 ]] && jq -e '.execution_reason==\"Read failure\" and (.sources[]|select(.id==\"banlog\")|.evidence_presence==\"INDETERMINATE\" and (.temporal_coverage.classes|index(\"PROVEN_GAP\")))' $SB/r.out >/dev/null"

# --- P1: real EACCES as uid 65534 (root only; validity guard) --------------------------------
if [[ "$(id -u)" != 0 ]] || ! command -v setpriv >/dev/null 2>&1; then
    skip "P1 setpriv --reuid=65534 (no root or no setpriv): SKIPPED(no root), not a PASS"
else
    mk_base p1
    chown root:root "$SB/log/bans.log.1"; chmod 0600 "$SB/log/bans.log.1"
    chmod 0666 "$SB"/nft.argv "$SB"/ipc.log "$SB"/trap.log "$SB"/journalctl.argv "$SB"/systemctl.argv
    guard=$(setpriv --reuid=65534 --regid=65534 --clear-groups --inh-caps=-all -- bash -c "grep CapEff /proc/self/status | awk '{print \$2}'; id -u; head -c1 '$SB/log/bans.log.1' 2>&1 >/dev/null || true")
    if [[ "$(sed -n 1p <<< "$guard")" == 0000000000000000 && "$(sed -n 2p <<< "$guard")" == 65534 && "$guard" == *"Permission denied"* ]]; then
        rc=0
        setpriv --reuid=65534 --regid=65534 --clear-groups --inh-caps=-all -- env -i HOME=/nonexistent LC_ALL=C.UTF-8 TZ=UTC \
            PATH="$SB/bin:/usr/local/bin:/usr/bin:/bin" FX_SB="$SB" NFTBAN_LIB_DIR="$LIBROOT" NFTBAN_CONFIG_DIR="$SB/etc" \
            NFTBAN_DATA_DIR="$SB/lib" NFTBAN_LOG_DIR="$SB/log" NFTBAN_FEEDS_DIR="$SB/lib/feeds" NFTBAN_DAEMON_SOCKET="$SB/none.sock" \
            FAKE_GROUPS=systemd-journal bash "$SB/driver.sh" ip "$SUBJ" --until "$UISO" --json > "$SB/r.out" 2> "$SB/r.err" || rc=$?
        chk "P1 unreadable member as 65534 -> Read failure rc 3, INDETERMINATE, never ABSENT" bash -c "[[ $rc == 3 ]] && jq -e '(.execution_reason|tostring|test(\"Read failure\")) and (.sources[]|select(.id==\"banlog\")|.evidence_presence==\"INDETERMINATE\" and (.temporal_coverage.evidence.read_failures[0].error==\"permission denied\"))' $SB/r.out >/dev/null"
    else
        bad "P1 validity guard failed: row INVALID (CapEff/uid/EACCES not as required)"
    fi
    # P1b: the data directory itself is not searchable (as /var/lib/nftban 0750 root:nftban for a
    # non-member). A file under it cannot be tested: permanent record, never-ban list, feeds and
    # update-runs must read UNAVAILABLE(permission denied), never ABSENT / "no list published".
    mk_base p1b
    : > "$SB/lib/state/permanent_bans.json"
    chown root:root "$SB/lib" "$SB/log"; chmod 0700 "$SB/lib" "$SB/log"
    chmod 0666 "$SB"/nft.argv "$SB"/ipc.log "$SB"/trap.log "$SB"/journalctl.argv "$SB"/systemctl.argv
    rc=0
    setpriv --reuid=65534 --regid=65534 --clear-groups --inh-caps=-all -- env -i HOME=/nonexistent LC_ALL=C.UTF-8 TZ=UTC \
        PATH="$SB/bin:/usr/local/bin:/usr/bin:/bin" FX_SB="$SB" NFTBAN_LIB_DIR="$LIBROOT" NFTBAN_CONFIG_DIR="$SB/etc" \
        NFTBAN_DATA_DIR="$SB/lib" NFTBAN_LOG_DIR="$SB/log" NFTBAN_FEEDS_DIR="$SB/lib/feeds" NFTBAN_DAEMON_SOCKET="$SB/none.sock" \
        FAKE_GROUPS=systemd-journal bash "$SB/driver.sh" ip "$SUBJ" --until "$UISO" --json > "$SB/r.out" 2> "$SB/r.err" || rc=$?
    chk "P1b unsearchable data/log dir as 65534 -> permanent, feeds, never-ban list, update-runs UNAVAILABLE (never ABSENT), rc 3" \
        bash -c "[[ $rc == 3 ]] && jq -e '([.sources[]|select(.id==\"permanent.record\" or .id==\"feeds.country\")|.evidence_presence]|all(.==\"UNAVAILABLE\")) and (.exemption.effective_now.daemon_never_ban_list|test(\"^UNAVAILABLE[(]permission denied\")) and (.host_changes_in_window.presence==\"UNAVAILABLE\")' $SB/r.out >/dev/null"
fi

# --- RL-05: --json identical with and without a TTY; R11 line never on stdout ---------------
if command -v script >/dev/null 2>&1; then
    mk_base rl05
    cat > "$SB/bin/date" <<EOF
#!/bin/bash
for a in "\$@"; do case "\$a" in -d|-d*|--date*|-r) exec /bin/date "\$@" ;; esac; done
exec /bin/date -d @$NOW "\$@"
EOF
    chmod 0755 "$SB/bin/date"
    run "$SB/a" ip "$SUBJ" --until "$UISO" --json
    script -qec "env -i HOME=/nonexistent LC_ALL=C.UTF-8 TZ=UTC PATH=$SB/bin:/usr/local/bin:/usr/bin:/bin FX_SB=$SB NFTBAN_LIB_DIR=$LIBROOT NFTBAN_CONFIG_DIR=$SB/etc NFTBAN_DATA_DIR=$SB/lib NFTBAN_LOG_DIR=$SB/log NFTBAN_FEEDS_DIR=$SB/lib/feeds NFTBAN_DAEMON_SOCKET=$SB/none.sock FAKE_GROUPS=systemd-journal bash $SB/driver.sh ip $SUBJ --until $UISO --json" /dev/null 2>/dev/null | tr -d '\r' > "$SB/b.out" || true
    chk "RL-05 --json stdout byte-identical with and without a TTY" cmp -s "$SB/a.out" "$SB/b.out"
    chk "RL-05 no 'Completed in' with --json" bash -c "! grep -q 'Completed in' $SB/b.out $SB/a.err"
else
    skip "RL-05 (script not installed)"
fi

# --- TC-08: forbidden words in every output (text and JSON) -----------------------------------
fw_ok=1
for o in "${ALL_OUTS[@]}"; do no_forbidden "$o.out" || { fw_ok=0; echo "  forbidden word in $o.out"; }; done
chk "TC-08 no forbidden word in ${#ALL_OUTS[@]} outputs (footer excluded)" bash -c "[[ $fw_ok == 1 ]]"

# --- RO-H1: the base sandbox is byte-identical after every run on it -------------------------
SB="$TOP/base"
run "$SB/r3" status; run "$SB/r4" status --json; run "$SB/r5" ip "$SUBJ" --since 7d; run "$SB/r6" ip "$SUBJ" --long-window --since 20d --json
run "$SB/r7" ip "$WLIP" --until "$UISO"; run "$SB/r8" help
SHA_AFTER=$(cd "$SB" && find etc lib log -printf '%p %m %s\n' | sort; cd "$SB" && find etc lib log -type f -exec sha256sum {} + | sort)
chk "RO-H1 sandbox /etc /var/lib /var/log byte-identical, no new path" bash -c '[[ "$1" == "$2" ]]' _ "$SHA_BEFORE" "$SHA_AFTER"
chk "status --json parses, raw HTTP NOT_COLLECTED" bash -c "jq -e '.schema==\"nftban.forensic.status/1\" and (.sources|map(.id)|index(\"http.raw_access_logs\"))' $SB/r4.out >/dev/null"

# --- RO-H2: nft verbs, IPC methods, traps over EVERY sandbox ------------------------------------
nft_bad=$(cat "$TOP"/*/nft.argv 2>/dev/null | grep -vE '^(-[ja] )*(list [a-z]+|get element)( |$)' || true)
nft_mut=$(cat "$TOP"/*/nft.argv 2>/dev/null | grep -wE 'add|delete|flush|insert|replace|create|destroy|reset|-f' || true)
ipc_bad=$(cat "$TOP"/*/ipc.log 2>/dev/null | grep -vxE 'explain_ip|status|modules|ping' || true)
traps=$(cat "$TOP"/*/trap.log 2>/dev/null || true)
sys_bad=$(cat "$TOP"/*/systemctl.argv 2>/dev/null | grep -vE '^(show|is-active) ' || true)
jr_bad=$(cat "$TOP"/*/journalctl.argv 2>/dev/null | grep -E -- '--rotate|--vacuum|--flush' || true)
chk "RO-H2 nft verbs only list / get element" bash -c '[[ -z "$1" && -z "$2" ]]' _ "$nft_bad" "$nft_mut"
chk "RO-H2 IPC methods within {explain_ip,status,modules,ping}" bash -c '[[ -z "$1" ]]' _ "$ipc_bad"
chk "RO-H2 zero trap hits (flock, cursor/reap functions)" bash -c '[[ -z "$1" ]]' _ "$traps"
chk "RO-H2 systemctl only show/is-active; journalctl no rotate/vacuum/flush" bash -c '[[ -z "$1" && -z "$2" ]]' _ "$sys_bad" "$jr_bad"
[[ -n "$nft_bad$nft_mut$ipc_bad$traps$sys_bad$jr_bad" ]] && printf '  nft:%s\n  ipc:%s\n  traps:%s\n  systemctl:%s\n  journalctl:%s\n' "$nft_bad$nft_mut" "$ipc_bad" "$traps" "$sys_bad" "$jr_bad"

# --- RO-S1: static audit of the forensic code paths ---------------------------------------------
F1FILES=("$LIBROOT/cli/cmd_forensic.sh" "$LIBROOT/core/nftban_forensic.sh" "$LIBROOT/lib/nftban_ip_evidence.sh")
code() { grep -hvE '^[[:space:]]*#' "${F1FILES[@]}"; }
s1_ipc=$(code | grep -oE 'nft_ipc_request +[^ ;|)]+' | grep -vE 'nft_ipc_request +"(explain_ip|status|modules|ping)"' | grep -v 'nft_ipc_request >/dev/null' || true)
s1_nft=$(code | grep -E '(^|[ (|;])nft +' | grep -wE 'add|delete|flush|insert|replace|create|destroy|reset' || true)
s1_fn=$(code | grep -E 'nftban_http_read_incremental|nftban_botscan_reap_consumed_spool|nftban_botscan_reclaim_spool|(^|[ ;(])flock( |$)' || true)
s1_sys=$(code | grep -oE 'systemctl +[a-z-]+' | grep -vE 'systemctl +(show|is-active)$' || true)
s1_jr=$(code | grep -E 'journalctl[^|]*--(rotate|vacuum|flush)' || true)
chk "RO-S1 static audit: zero findings" bash -c '[[ -z "$1$2$3$4$5" ]]' _ "$s1_ipc" "$s1_nft" "$s1_fn" "$s1_sys" "$s1_jr"
[[ -n "$s1_ipc$s1_nft$s1_fn$s1_sys$s1_jr" ]] && printf '  %s\n' "$s1_ipc" "$s1_nft" "$s1_fn" "$s1_sys" "$s1_jr"

echo
echo "RESULT: PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
(( FAIL == 0 )) && echo "ALL PASS" && exit 0
exit 1
