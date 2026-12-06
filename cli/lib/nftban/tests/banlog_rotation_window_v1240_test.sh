#!/usr/bin/env bash
# =============================================================================
# NFTBan - exporter + PortScan windows read across bans.log rotation (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="banlog_rotation_window_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="BUG-EXPORTER-AND-ESCALATION-WINDOW-CUT-AT-LOG-ROTATION (owner GO 2026-12-06). Owner acceptance: the same bans.log history immediately BEFORE and AFTER a rotation gives the SAME window totals (unified exporter: 5m, 1h, 24h, 7d, 30d, unique_ips_24h, by-source 24h; runs the REAL exporter entrypoint) and the SAME PortScan decision (stealth aggregate: evidence already acted on is not acted on again; runs the REAL nftban_portscan_aggregate in a fresh shell). Rotation layouts: numbered (bans.log.1 + bans.log.2.gz, delaycompress), dated (bans.log-YYYYMMDD + .gz), and the dedup cases (copytruncate copy not truncated, plain + .gz left by an interrupted compression, the same rotation under both naming styles): each event once. The exporter's all-time counters keep their documented meaning (live bans.log = since the last rotation). L: copies whose mtime is older than the window are not opened. Temp dirs, fake nft/ip/hostname, reserved documentation IPs, no traffic or firewall change."
# meta:input="cli/lib/nftban/exporters/*.sh, cli/lib/nftban/core/nftban_portscan_classic.sh, cli/lib/nftban/lib/nftban_banlog_history.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,gzip,touch,stat,awk,date"
# meta:inventory.files="banlog_rotation_window_v1240_test.sh"
# meta:inventory.binaries="bash,gzip,touch,stat,awk,date"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_LOG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="banlog_rotation_window_v1240_test"
# meta:ta.owner="metrics"
# meta:ta.module="banlog-rotation"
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
PASS=0; FAIL=0
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s%s\n' "$1" "${2:+ — $2}"; FAIL=$((FAIL+1)); }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIBDIR="$ROOT/cli/lib/nftban"
EXP="$LIBDIR/exporters/nftban_unified_exporter.sh"
PSC="$LIBDIR/core/nftban_portscan_classic.sh"
for t in gzip touch stat awk date; do command -v "$t" >/dev/null 2>&1 || { echo "  FATAL: $t needed"; exit 2; }; done

W="$(mktemp -d)"; trap 'rm -rf "${W:?}"' EXIT
now=$(date +%s)
D=86400

# line <seconds ago> <source> <ip> <status> <reason>  (internal/banlog BLC-1, 10 fields, local time)
line() { printf '%s|%s|%s|UNK|%s|%s|id%s|900|temp\n' "$(date -d "@$(( now - $1 ))" '+%Y-%m-%d|%H:%M:%S')" "$2" "$3" "$4" "$5" "$1"; }
# One history, oldest first. In 30 d: 8 bans (two identical rows = two bans in the same second);
# 7 d: 4; 24 h: 3; 1 h: 2; 5 m: 1; unique IPs 24 h: 3.
PART_A="$( line $((40*D)) login 192.0.2.60 BANNED r
           line $((25*D)) login 192.0.2.60 BANNED r
           line $((20*D)) portscan 192.0.2.61 BANNED r
           line $((19*D)) manual 192.0.2.61 UNBANNED r )"
same="$(line $((12*D)) login 192.0.2.62 BANNED r)"
PART_B="$( printf '%s\n%s\n' "$same" "$same"
           line $((5*D)) ddos 192.0.2.63 BANNED r
           line $((6*3600)) login 192.0.2.64 BANNED ssh_invalid_user )"
PART_C="$( line 1800 portscan 198.51.100.20 BANNED r
           line 120 login 203.0.113.30 BANNED ssh_auth_failure )"
# put <file> <mtime seconds ago> <text>: plain or .gz by name
put() {
    if [[ "$1" == *.gz ]]; then printf '%s\n' "$3" | gzip -c > "$1"; else printf '%s\n' "$3" > "$1"; fi
    touch -d "@$(( now - $2 ))" "$1"
}
dated() { date -d "@$(( now - $1 ))" +%Y%m%d; }

# layout <dir> <name>: the same history, rotated per <name>
layout() {
    local d="$1"; rm -rf "$d"; mkdir -p "$d"
    case "$2" in
        before)       put "$d/bans.log" 0 "$PART_A"$'\n'"$PART_B"$'\n'"$PART_C" ;;
        numbered)     put "$d/bans.log.2.gz" $((12*D)) "$PART_A"; put "$d/bans.log.1" $((6*3600)) "$PART_B"
                      put "$d/bans.log" 0 "$PART_C" ;;
        dated)        put "$d/bans.log-$(dated $((12*D))).gz" $((12*D)) "$PART_A"
                      put "$d/bans.log-$(dated $((6*3600)))" $((6*3600)) "$PART_B"; put "$d/bans.log" 0 "$PART_C" ;;
        copytruncate) put "$d/bans.log.1" $((6*3600)) "$PART_A"$'\n'"$PART_B"
                      put "$d/bans.log" 0 "$PART_A"$'\n'"$PART_B"$'\n'"$PART_C" ;;
        interrupted)  put "$d/bans.log.2.gz" $((12*D)) "$PART_A"; put "$d/bans.log.1" $((6*3600)) "$PART_B"
                      put "$d/bans.log.1.gz" $((6*3600)) "$PART_B"; put "$d/bans.log" 0 "$PART_C" ;;
        bothstyles)   put "$d/bans.log.1" $((6*3600)) "$PART_A"$'\n'"$PART_B"
                      put "$d/bans.log-$(dated $((6*3600)))" $((6*3600)) "$PART_A"$'\n'"$PART_B"
                      put "$d/bans.log" 0 "$PART_C" ;;
    esac
}

echo "--- L. the reader: mtime bound ---"
# shellcheck source=/dev/null
( source "$LIBDIR/lib/nftban_banlog_history.sh"
  d="$W/L"; layout "$d" numbered
  put "$d/bans.log.3.gz" $((45*D)) "$(line $((46*D)) login 192.0.2.99 BANNED r)"
  got=$(nftban_banlog_window_files "$d/bans.log" $(( now - 30*D )) | sed "s|$d/||" | tr '\n' ' ')
  [[ "$got" == "bans.log.2.gz bans.log.1 " ]] ) \
  && ok "L1 a copy with mtime older than the 30 d window is not opened; newer copies oldest first" \
  || no "L1 window file set" "$(source "$LIBDIR/lib/nftban_banlog_history.sh"; nftban_banlog_window_files "$W/L/bans.log" $(( now - 30*D )) | tr '\n' ' ')"

echo "--- E. unified exporter: same window totals before and after rotation ---"
mkdir -p "$W/etc/conf.d" "$W/bin"
printf '#!/bin/bash\ncase "$*" in *"list ruleset"*|*"list set"*|*"list table"*) echo "{\\"nftables\\":[]}";; esac\nexit 0\n' > "$W/bin/nft"
printf '#!/bin/bash\n[[ "$(basename "$0")" == hostname ]] && echo testhost\nexit 0\n' > "$W/bin/ip"
cp "$W/bin/ip" "$W/bin/hostname"; chmod 0755 "$W/bin"/*
WINDOW_KEYS="nftban_bans_last_1h nftban_bans_last_24h nftban_bans_7d nftban_bans_30d nftban_unique_ips_24h"
WINDOW_KEYS+=' nftban_bans_by_source_24h{source="login"} nftban_bans_by_source_24h{source="portscan"}'
WINDOW_KEYS+=' nftban_bans_by_reason_24h{reason="ssh_invalid_user"} nftban_bans_by_reason_24h{reason="ssh_auth_failure"}'
exp_run() { # <log dir> -> "key=value ..." for the window keys + nftban_bans_total
    local c="$W/cache.$RANDOM" k v out=""
    env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" \
        NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIBDIR" _NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_RUN_DIR="$W/run" \
        NFTBAN_LOG_DIR="$1" NFTBAN_CACHE_DIR="$c" NFTBAN_DATA_DIR="$W/data" \
        NFTBAN_JSON_CACHE_DIR="$c/metrics" NFTBAN_EXPORT_PROMETHEUS=false \
        NFTBAN_PROMETHEUS_TEXTFILE_DIR="$W/prom" NFTBAN_COLLECT_JITTER_ENABLED=false \
        bash "$EXP" > "$W/exp.out" 2>&1
    for k in $WINDOW_KEYS nftban_bans_total; do
        v=$(awk -v k="$k" '$1 == k { v = $2 } END { print v }' "$c/metrics.cache" 2>/dev/null)
        out+="$k=${v:-MISSING} "
    done
    rm -rf "$c"
    printf '%s' "$out"
}
win_part() { local s="$1"; printf '%s' "${s%nftban_bans_total=*}"; }
layout "$W/E" before
B=$(exp_run "$W/E")
want_b="nftban_bans_last_1h=2 nftban_bans_last_24h=3 nftban_bans_7d=4 nftban_bans_30d=8 nftban_unique_ips_24h=3 "
want_b+='nftban_bans_by_source_24h{source="login"}=2 nftban_bans_by_source_24h{source="portscan"}=1 '
want_b+='nftban_bans_by_reason_24h{reason="ssh_invalid_user"}=1 nftban_bans_by_reason_24h{reason="ssh_auth_failure"}=1 '
if [[ "$(win_part "$B")" == "$want_b" ]]; then ok "E0 BEFORE rotation (subject executed): $(win_part "$B")"
else no "E0 BEFORE rotation: exporter values" "got [$(win_part "$B")] want [$want_b]; $(tail -2 "$W/exp.out" | tr '\n' ' ')"; fi
for lay in numbered dated copytruncate interrupted bothstyles; do
    layout "$W/E" "$lay"
    A=$(exp_run "$W/E")
    if [[ "$(win_part "$A")" == "$(win_part "$B")" ]]; then ok "E-$lay: AFTER rotation window totals = BEFORE"
    else no "E-$lay: AFTER rotation window totals differ" "after [$(win_part "$A")] before [$(win_part "$B")]"; fi
    live_bans=$(grep -c '|BANNED|' "$W/E/bans.log")
    [[ "$A" == *"nftban_bans_total=$live_bans "* ]] \
        && ok "E-$lay: nftban_bans_total = $live_bans = BANNED rows in the live bans.log (all-time = since the last rotation, documented)" \
        || no "E-$lay: nftban_bans_total meaning changed" "[$A] live BANNED rows $live_bans"
done

echo "--- P. PortScan aggregate: the same acted-on evidence is not acted on again after rotation ---"
P="$W/P"; mkdir -p "$P/log" "$P/etc" "$P/bin"
# PATH without journalctl: the FILE event source is used (as on EL enforcing).
for b in bash date awk sort tr grep wc cat mkdir dirname tail head sed cut gzip stat touch mv rm seq; do
    p=$(command -v "$b") && ln -sf "$p" "$P/bin/$b"
done
EV="$P/log/portscan-events.log"; : > "$EV"; : > "$P/log/bans.log"
for i in $(seq 0 24); do
    printf 'ts=%s src=192.0.2.80 dst=192.0.2.1 proto=TCP dpt=%s flags=SYN\n' \
        "$(date -u -d "@$(( now - 900 + i ))" +%Y-%m-%dT%H:%M:%S+00:00)" "$((41001 + i))"
done >> "$EV"
ps_run() { # one scheduled aggregate run in a fresh shell; prints the addresses banned
    : > "$P/act"
    env -i PATH="$P/bin" HOME="$P" NFTBAN_LOG_DIR="$P/log" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$P/etc" P="$P" bash -c '
        source "$1" >/dev/null 2>&1 || { echo SOURCE_FAILED; exit 9; }
        nftban_ban() { echo "$1" >> "$P/act"
            printf "%s|%s|portscan|%s|ZZ|BANNED|portscan:stealth|t|3600|temp\n" "$(date +%Y-%m-%d)" "$(date +%H:%M:%S)" "$1" >> "$P/log/bans.log"; }
        nftban_portscan_aggregate --since 24h --ban >/dev/null 2>&1' _ "$PSC"
    tr '\n' ' ' < "$P/act" | sed 's/ $//'
}
r=$(ps_run); [[ "$r" == "192.0.2.80" ]] && ok "P0 qualifying evidence: 1 action (subject executed)" || no "P0 first run" "[$r]"
cp "$P/log/bans.log" "$W/acted.log"
r=$(ps_run); [[ -z "$r" ]] && ok "P1 BEFORE rotation: identical input, 0 actions" || no "P1 before rotation" "[$r]"
ps_rotate() { # <layout>: the acted-on bans.log moved away the way logrotate would
    rm -f "$P/log"/bans.log*
    case "$1" in
        numbered)  cp -p "$W/acted.log" "$P/log/bans.log.1" ;;
        numbered2) gzip -c "$W/acted.log" > "$P/log/bans.log.2.gz"; : > "$P/log/bans.log.1" ;;
        dated)     cp -p "$W/acted.log" "$P/log/bans.log-$(dated 0)" ;;
        datedgz)   gzip -c "$W/acted.log" > "$P/log/bans.log-$(dated 0).gz" ;;
    esac
    : > "$P/log/bans.log"
}
for lay in numbered numbered2 dated datedgz; do
    ps_rotate "$lay"
    r=$(ps_run)
    [[ -z "$r" ]] && ok "P-$lay: AFTER rotation identical input, 0 actions (same decision as before)" \
                  || no "P-$lay: AFTER rotation the acted-on evidence was acted on again" "[$r]"
done

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
