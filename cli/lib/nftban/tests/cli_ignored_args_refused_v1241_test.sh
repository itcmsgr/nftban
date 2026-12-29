#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: an argument that a command does not use stops it
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="cli_ignored_args_refused_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="Table of commands that dropped an argument they do not use, --dry-run included, and ran anyway. Runs the REAL command handlers of nftables, system (enable, disable, restart), metrics, mail, health conflicts, port allow remove, trust, ddos and portscan mode set, zabbix, login, botscan, botguard, rbl, pro, firewall logs and whitelist management, mail test and queue dlq retry-all. Each unsupported form must exit 1, name the argument, say that nothing changed, reach no worker, call no systemctl and leave every file unchanged; the supported form of each must still reach its worker. Root gates are opened in a private copy; workers, systemctl, nft and the mail sender are recorders. Sandbox files and reserved documentation addresses only; no traffic, no mail, no firewall change."
# meta:input="cmd_*.sh handlers named above, lib/cmd_common.sh (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,grep,sed,sha256sum,find,mktemp"
# meta:inventory.files="cli/lib/nftban/lib/cmd_common.sh,cli/lib/nftban/cli/cmd_nftables.sh,cli/lib/nftban/cli/cmd_system.sh,cli/lib/nftban/cli/cmd_metrics.sh,cli/lib/nftban/cli/cmd_mail.sh,cli/lib/nftban/cli/cmd_queue.sh,cli/lib/nftban/cli/cmd_health_analysis.sh,cli/lib/nftban/cli/cmd_port.sh,cli/lib/nftban/cli/cmd_trust.sh,cli/lib/nftban/cli/cmd_ddos.sh,cli/lib/nftban/cli/cmd_portscan.sh,cli/lib/nftban/cli/cmd_zabbix.sh,cli/lib/nftban/cli/cmd_login.sh,cli/lib/nftban/cli/cmd_botscan.sh,cli/lib/nftban/cli/cmd_botguard.sh,cli/lib/nftban/cli/cmd_rbl.sh,cli/lib/nftban/cli/cmd_pro.sh,cli/lib/nftban/cli/cmd_firewall_logs.sh,cli/lib/nftban/cli/cmd_whitelist.sh"
# meta:inventory.binaries="bash,grep,sed,sha256sum,find,mktemp"
# meta:inventory.env_vars="NFTBAN_TEST_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="cli_ignored_args_refused_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="argument-validation"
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
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${NFTBAN_TEST_SUBJECT_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
SRC="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  [PASS] $1"; }
no() { FAIL=$((FAIL + 1)); echo "  [FAIL] $1"; }
T="$(mktemp -d)" || exit 2
trap 'rm -rf "$T"' EXIT

# module -> "entry function | worker functions replaced by recorders"
declare -A SPEC=(
    [nftables]="nftban_cmd_nftables|_nftban_nftables_cmd_start _nftban_nftables_cmd_stop _nftban_nftables_cmd_restart _nftban_nftables_cmd_reload _nftban_nftables_cmd_enable _nftban_nftables_cmd_disable"
    [system]="nftban_cmd_system|nftban_enable_all nftban_disable_all _nftban_timers_control"
    [metrics]="nftban_cmd_metrics|nftban_metrics_disable _metrics_enable_pro _metrics_enable_remote_user nftban_metrics_check_deps nftban_metrics_install_deps nftban_metrics_start_stack _set_metrics_backend"
    [mail]="nftban_cmd_mail|nftban_mail_send nftban_mail_send_test nftban_mail_test_dryrun"
    [queue]="nftban_cmd_queue|_queue_is_root _queue_as_service_account _queue_dlq_retry_all"
    [health_analysis]="nftban_health_cmd_conflicts|nftban_detect_all_conflicts nftban_detect_panel nftban_detect_distro nftban_get_panel_conflicts _nftban_health_conflicts_scan _nftban_health_conflicts_verdict_box _nftban_health_conflicts_rc nftban_fw_guide_load nftban_fw_conflict_guide nftban_cleanup_ghost_tables nftban_validate_hook_authority"
    [port]="nftban_cmd_port|nftban_port_allow_drop_entry"
    [trust]="nftban_cmd_trust|"
    [ddos]="nftban_cmd_ddos|_nftban_ddos_mode"
    [portscan]="nftban_cmd_portscan|_nftban_portscan_mode"
    [zabbix]="nftban_cmd_zabbix|_zabbix_config_set"
    [login]="nftban_cmd_login|_nftban_login_set_config _nftban_login_apply_daemon_state"
    [botscan]="nftban_cmd_botscan|_nftban_botscan_cmd_enable _nftban_botscan_cmd_disable"
    [botguard]="nftban_cmd_botguard|_nftban_botguard_enable _nftban_botguard_disable"
    [rbl]="nftban_cmd_rbl|nftban_cmd_rbl_disable"
    [stats]="nftban_cmd_stats|nftban_stats_cleanup_logs"
    [pro]="nftban_cmd_pro|nftban_pro_cmd_disable"
    [firewall_logs]="nftban_cmd_firewall_logs|_fwlog_disable"
    [whitelist]="nftban_cmd_whitelist|nftban_whitelist_mgmt_add_ip nftban_whitelist_mgmt_remove_ip _nftban_wl_warn_still_stored"
)
for m in "${!SPEC[@]}"; do
    [[ -r "$SRC/cli/cmd_$m.sh" ]] || { echo "NOT_EXECUTED: subject missing: cmd_$m.sh" >&2; exit 2; }
done

# Private copy of the library: only the root gates are opened, and the trust core is a recorder
# (cmd_trust.sh loads it inside the handler).
cp -r "$SRC" "$T/lib"
sed -i -E 's/"?\$\{?EUID\}?"? -ne 0/1 -eq 0/' "$T"/lib/cli/cmd_*.sh
for m in nftables system port trust login; do
    if grep -qE 'EUID\}?"? -ne 0' "$T/lib/cli/cmd_$m.sh"; then echo "NOT_EXECUTED: root gate not opened: $m" >&2; exit 2; fi
done
cat > "$T/lib/core/nftban_trust.sh" <<'EOF'
nftban_trust_enable() { rec nftban_trust_enable "$@"; }
nftban_trust_disable() { rec nftban_trust_disable "$@"; }
nftban_trust_update() { rec nftban_trust_update "$@"; }
nftban_trust_update_all() { rec nftban_trust_update_all; }
EOF
for m in ddos portscan; do   # loaded inside the handler too
    printf 'nftban_%s_%s() { rec nftban_%s_%s "$@"; }\n' "$m" enable "$m" enable "$m" disable "$m" disable > "$T/lib/core/nftban_$m.sh"
done
mkdir -p "$T/bin"
for b in systemctl nft curl wget dig host socat nftban nftban-core sudo sendmail mail mailx msmtp apt-get dnf nc ncat zabbix_sender; do
    printf '#!/bin/sh\necho "%s $*" >> "$REC"\nexit 0\n' "$b" > "$T/bin/$b"; chmod 755 "$T/bin/$b"
done
CONF="$T/etc"; REC="$T/worker"
seed() {
    rm -rf "$CONF"; mkdir -p "$CONF/conf.d" "$CONF/access.d" "$CONF/whitelist.d" "$T/state" "$T/log" "$T/data"
    printf 'NFTBAN_ENABLED="true"\n' > "$CONF/nftban.conf"
    printf '443|192.0.2.7|tcp|0||2026-01-01T00:00:00Z\n' > "$CONF/access.d/port_allow.conf"
}
snap() { find "$CONF" -printf '%P %m\n' | sort; find "$CONF" -type f -exec sha256sum {} + | sort; }

run() {   # run <module> args...
    local spec="${SPEC[$1]}"
    : > "$REC"
    OUT="$(cd "$T" && PATH="$T/bin:$PATH" NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$CONF" NFTBAN_ETC_DIR="$CONF" \
        NFTBAN_DATA_DIR="$T/data" NFTBAN_STATE_DIR="$T/state" NFTBAN_RUN_DIR="$T/run" NFTBAN_LOG_DIR="$T/log" NFTBAN_BIN="$T/bin/nftban" \
        NFTBAN_SOCKET="$T/no.sock" NFTBAN_NO_BANNER=1 REC="$REC" ENTRY="${spec%%|*}" WORKERS="${spec#*|}" timeout 60 \
        bash -c '
            rec() { local IFS=" "; printf "%s\n" "$*" >> "$REC"; }
            mod="$1"; shift
            source "$NFTBAN_LIB_DIR/lib/cmd_common.sh" || exit 99   # as cli/sbin/nftban does
            source "$NFTBAN_LIB_DIR/cli/cmd_$mod.sh" || exit 99
            IFS=" "
            for w in $WORKERS; do eval "$w() { rec $w \"\$@\"; }"; done
            # Setup stops at its first configuration write: what follows edits the host agent.
            [[ "$mod ${1:-}" != "zabbix setup" ]] || _zabbix_config_set() { rec _zabbix_config_set "$@"; exit 0; }
            IFS=$(printf "\n\t")
            "$ENTRY" "$@"
        ' _ "$@" 2>&1 </dev/null)"
    RC=$?
}
refused() {   # refused <argument the message names> <text of the correct form> <module> args...
    local bad="$1" advice="$2" before after; shift 2
    seed; before="$(snap)"; run "$@"; after="$(snap)"
    if [[ $RC -eq 1 && "$OUT" == *"'$bad'"* && "$OUT" == *"No changes were made."* && "$OUT" == *"$advice"* && ! -s "$REC" && "$after" == "$before" ]]; then ok "refused: $*"
    else no "refused: $* (rc=$RC, reached='$(tr '\n' ';' < "$REC")', files changed=$([[ "$after" == "$before" ]] && echo no || echo yes))"; fi
}
reaches() {   # reaches <recorder text> <module> args...
    local want="$1"; shift
    seed; run "$@"
    if grep -qF -- "$want" "$REC" && [[ "$OUT" != *"Unexpected argument"* ]]; then ok "still runs: $*"
    else no "still runs: $* (rc=$RC, reached='$(tr '\n' ';' < "$REC")')"; fi
}

echo "nftables"
for v in start stop restart reload enable disable; do
    refused --dry-run "Usage: nftban nftables $v" nftables "$v" --dry-run
    refused extra     "Usage: nftban nftables $v" nftables "$v" extra
    # v1.242: stop and disable end the protection; without a terminal they need --yes.
    y=(); case "$v" in stop|disable) y=(--yes) ;; esac
    reaches "_nftban_nftables_cmd_$v" nftables "$v" "${y[@]}"
    reaches "_nftban_nftables_cmd_$v" nftables "$v" --quiet "${y[@]}"
done
echo "enable, disable, restart"
refused --dry-run "Usage: nftban enable"  system enable all --dry-run
refused --dry-run "Usage: nftban disable" system disable all --dry-run
refused --dry-run "Usage: nftban disable" system disable all --flush-rules --dry-run
refused --flush-rules "Only 'all' takes options" system disable suricata --flush-rules
refused login     "Usage: nftban disable" system disable suricata login
refused --dry-run "Usage: nftban restart" system restart suricata --dry-run
reaches "nftban_enable_all" system enable
reaches "nftban_enable_all" system enable all --json
reaches "nftban_disable_all --flush-rules --yes" system disable all --flush-rules --yes
reaches "systemctl restart suricata.service" system restart suricata
echo "metrics"
refused --dry-run "Usage: nftban metrics enable" metrics enable --dry-run
refused --agent=vmagent "Usage: nftban metrics enable" metrics enable --agent=vmagent --storage=remote
refused --dry-run "Usage: nftban metrics enable" metrics enable --pro --dry-run
refused --dry-run "Usage: nftban metrics disable" metrics disable --dry-run
reaches "_metrics_enable_pro" metrics enable --pro
reaches "_metrics_enable_remote_user https://metrics.example.com/w" metrics enable --remote --url https://metrics.example.com/w
reaches "nftban_metrics_start_stack" metrics enable --force --quiet
reaches "nftban_metrics_disable" metrics disable
echo "mail"
refused config    "nftban mail {content} {email}" mail config
refused --dry-run "nftban mail {content} {email}" mail --dry-run admin@example.com
refused --dry-run "nftban mail {content} {email}" mail "Server restarted" admin@example.com --dry-run
refused restarted "Put the text in quotes" mail Server restarted admin@example.com
reaches "nftban_mail_send Server restarted admin@example.com" mail "Server restarted" admin@example.com
reaches "nftban_mail_send_test admin@example.com" mail test admin@example.com
refused --bogus   "Usage: nftban mail test" mail test --bogus
refused --dryrun  "Usage: nftban mail test" mail test admin@example.com --dryrun
refused second@example.com "Usage: nftban mail test" mail test admin@example.com second@example.com
reaches "nftban_mail_test_dryrun admin@example.com" mail test admin@example.com --dry-run
reaches "nftban_mail_send_test" mail test --json
echo "queue"
refused task1     "nftban queue dlq retry <task_id>" queue dlq retry-all task1
refused --dry-run "nftban queue dlq retry <task_id>" queue dlq retry-all --dry-run
reaches "_queue_as_service_account --cli nftban_cmd_queue dlq retry-all" queue dlq retry-all
echo "health conflicts"
refused --dry-run "nftban health conflicts --fix" health_analysis --fix --dry-run
refused --dry-run "nftban health conflicts --fix" health_analysis --fix --yes --dry-run
refused ufw       "nftban health conflicts --fix" health_analysis --fix ufw
reaches "_nftban_health_conflicts_scan" health_analysis --fix --yes --json
echo "port allow remove"
refused --dry-run "nftban port allow remove <port> from <ip>" port allow remove 443 from 192.0.2.7 --dry-run
refused 192.0.2.8 "nftban port allow remove <port> from <ip>" port allow remove 443 from 192.0.2.7 192.0.2.8
reaches "nftban_port_allow_drop_entry 443 192.0.2.7 udp" port allow remove 443 from 192.0.2.7 --proto udp
echo "trust"
for v in enable disable update; do
    refused --dry-run "Usage: nftban trust $v" trust "$v" CLOUDFLARE --dry-run
    refused GOOGLE    "Usage: nftban trust $v" trust "$v" CLOUDFLARE GOOGLE
    reaches "nftban_trust_$v CLOUDFLARE" trust "$v" CLOUDFLARE --json
done
refused --dry-run "Usage: nftban trust update" trust update --dry-run
reaches "nftban_trust_update_all" trust update
echo "ddos and portscan mode set"
for m in ddos portscan; do
    refused --dry-run "Usage: nftban $m mode set" "$m" mode set classic --dry-run
    reaches "_nftban_${m}_mode set false classic" "$m" mode set classic
    for v in enable disable; do
        refused synflood  "Usage: nftban $m $v" "$m" "$v" synflood
        refused --dry-run "Usage: nftban $m $v" "$m" "$v" --dry-run
        refused synflood  "Usage: nftban $m $v" "$m" "$v" all synflood
        reaches "nftban_${m}_$v" "$m" "$v"
        reaches "nftban_${m}_$v" "$m" "$v" all
    done
done
echo "stats"
refused --dry-run "Usage: nftban stats cleanup" stats cleanup --dry-run
reaches "nftban_stats_cleanup_logs 30" stats cleanup --days 30
for d in abc 0 -5 ""; do
    seed; run stats cleanup --days "$d"
    if [[ $RC -eq 1 && ! -s "$REC" ]]; then ok "refused: stats cleanup --days '$d'"; else no "stats cleanup --days '$d' rc=$RC reached=$(cat "$REC")"; fi
done
echo "zabbix"
# push: the exporter is a recorder; without a server the command stops before it
mkdir -p "$T/lib/exporters"
printf '#!/bin/sh\necho "EXPORTER $*" >> "$REC"\n' > "$T/lib/exporters/nftban_unified_exporter.sh"; chmod 755 "$T/lib/exporters/nftban_unified_exporter.sh"
zbx_push() { seed; printf 'NFTBAN_ZABBIX_ENABLED="true"\nNFTBAN_ZABBIX_SERVER="192.0.2.5"\n' | tee "$CONF/conf.d/zabbix.conf" > "$CONF/conf.d/zabbix.conf.local"; run zabbix push "$@"; }
zbx_push;           if grep -q EXPORTER "$REC"; then ok "still runs: zabbix push"; else no "zabbix push rc=$RC: $OUT"; fi
zbx_push --dry-run; if [[ $RC -eq 0 && ! -s "$REC" && "$OUT" == *"nothing was sent"* && "$OUT" == *"192.0.2.5"* ]]; then ok "sends nothing: zabbix push --dry-run"; else no "zabbix push --dry-run rc=$RC reached=$(cat "$REC"): $OUT"; fi
zbx_push --dryrun;  if [[ $RC -eq 1 && ! -s "$REC" && "$OUT" == *"'--dryrun'"* ]]; then ok "refused: zabbix push --dryrun"; else no "zabbix push --dryrun rc=$RC: $OUT"; fi
# disabled: the shipped file says false, the .local file wins in both directions
zbx_cfg() { seed; printf 'NFTBAN_ZABBIX_ENABLED="%s"\nNFTBAN_ZABBIX_SERVER="192.0.2.5"\n' "$1" > "$CONF/conf.d/zabbix.conf"; [[ -z "$2" ]] || printf 'NFTBAN_ZABBIX_ENABLED="%s"\n' "$2" > "$CONF/conf.d/zabbix.conf.local"; shift 2; run zabbix push "$@"; }
for c in "false:" "true:false"; do
    zbx_cfg "${c%%:*}" "${c#*:}"
    if [[ $RC -eq 1 && ! -s "$REC" && "$OUT" == *"disabled: nothing was sent"* && "$OUT" != *"finished"* ]]; then ok "disabled ($c): zabbix push says so, exit 1"; else no "disabled ($c): zabbix push rc=$RC reached=$(cat "$REC"): $OUT"; fi
    zbx_cfg "${c%%:*}" "${c#*:}" --dry-run
    if [[ $RC -eq 0 && ! -s "$REC" && "$OUT" == *"nothing was sent"* && "$OUT" == *"Zabbix is disabled"* ]]; then ok "disabled ($c): --dry-run names it, exit 0"; else no "disabled ($c): --dry-run rc=$RC: $OUT"; fi
done
zbx_cfg false true; if [[ $RC -eq 0 ]] && grep -q EXPORTER "$REC"; then ok "enabled in .local: zabbix push runs"; else no "enabled in .local: rc=$RC: $OUT"; fi
refused --dry-run "Usage: nftban zabbix setup" zabbix setup --server 192.0.2.5 --non-interactive --dry-run
refused 192.0.2.5 "Usage: nftban zabbix setup" zabbix setup 192.0.2.5 --non-interactive
reaches "_zabbix_config_set" zabbix setup --server 192.0.2.5 --non-interactive
for v in enable disable; do
    refused --dry-run "Usage: nftban zabbix $v" zabbix "$v" --dry-run
    reaches "_zabbix_config_set NFTBAN_ZABBIX_ENABLED" zabbix "$v"
done
echo "login"
for v in enable disable; do
    refused --dry-run "Usage: nftban login $v" login "$v" ssh --dry-run
    refused su        "Usage: nftban login $v" login "$v" ssh su
    reaches "_nftban_login_set_config NFTBAN_LOGIN_ALERT_SSH" login "$v" ssh
done
refused --dry-run "Usage: nftban login restart" login restart --dry-run
reaches "systemctl restart nftband" login restart
echo "modules"
for m in botscan botguard; do
    for v in enable disable; do
        refused --dry-run "Usage: nftban $m $v" "$m" "$v" --dry-run
    done
done
reaches "_nftban_botscan_cmd_disable" botscan disable
reaches "_nftban_botscan_cmd_enable" botscan enable
reaches "_nftban_botguard_disable true" botguard disable --json
reaches "_nftban_botguard_enable false" botguard enable
refused --dry-run "Usage: nftban rbl disable" rbl disable --dry-run
reaches "nftban_cmd_rbl_disable" rbl disable
refused --dry-run "Usage: nftban pro disable" pro disable --dry-run
reaches "nftban_pro_cmd_disable" pro disable
refused --dry-run "Usage: nftban firewall logs disable" firewall_logs disable --dry-run
reaches "_fwlog_disable" firewall_logs disable
echo "whitelist management"
for v in add remove; do
    refused --dry-run "Usage: nftban whitelist management $v" whitelist management "$v" 192.0.2.10 --dry-run
    refused 192.0.2.11 "Usage: nftban whitelist management $v" whitelist management "$v" 192.0.2.10 192.0.2.11
    reaches "nftban_whitelist_mgmt_${v}_ip 192.0.2.10" whitelist management "$v" 192.0.2.10
done

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
