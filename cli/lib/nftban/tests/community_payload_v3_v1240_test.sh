#!/usr/bin/env bash
# =============================================================================
# NFTBan - community v3 payload: measured module states and agreed values (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="community_payload_v3_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-07"
# meta:description="COMMUNITY_STATS_CHECK_v1240 C1-C7 (owner GO 2026-12-07) + portal fixture review A/B (nft_table_present unknown on a failed read; watchlist_empty unknown while RBL/monitor is off or unknown). Runs the REAL nftban_community_build_payload_v3 with a temp config tree, a stub nftban-validate, a stub validate-unit result file and PATH stubs (systemctl, nft, date, dpkg), and asserts per row: C1 ddos/portscan/loginmon/feeds/botscan/communication/watchdog come from their own enable switch + own validator health, never the overall status (a disabled DDoS on an OK host is installed_disabled; a module with structural missing is enabled_fatal while the host is OK); C2 rblmon_watchlist_empty from the entry count only (no address in the payload); C3 last_validate_age_bucket <1h / 1-6h / >7d / unknown; C4 metrics_available true / false / unknown; C6 modules.tunnel = the DNS tunnel switch, not the alert transport; C7 botguard/geoban through the shared module rule (.local override wins); rbl_enabled / rblmon_enabled normalised true / false / unknown; every value is inside the agreed sets. No network, no daemon, reserved documentation IPs."
#
# meta:inventory.files="community_payload_v3_v1240_test.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_CACHE_DIR,NFTBAN_VALIDATE_DIR,NFTBAN_COMMUNITY_CONF"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="community_payload_v3_v1240_test"
# meta:ta.owner="comms"
# meta:ta.module="community"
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
REPO="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
command -v jq >/dev/null 2>&1 || fail "jq is required"

NOW=1796600000   # fixed clock (date stub)

# fresh <case>: a clean config/lib/cache tree for one case
fresh() {
    C="$tmp/$1"; rm -rf "$C"; mkdir -p "$C/bin" "$C/cache/metrics" "$C/validate"
    cp -a "$REPO/cli/lib/nftban" "$C/lib"; mkdir -p "$C/lib/bin"
    cp -a "$REPO/etc/nftban" "$C/etc"
    printf 'COMMUNITY_STATS_ENABLED=yes\nCOMMUNITY_STATS_ID="00000000-0000-4000-8000-000000000001"\n' > "$C/etc/conf.d/community_stats.conf"
    # PATH stubs: systemctl answers from $C/systemctl.<verb>.<unit> files (absent = no answer)
    cat > "$C/bin/systemctl" <<'EOF'
#!/bin/bash
v=""; u=""
for a in "$@"; do case "$a" in -*) ;; *) if [[ -z "$v" ]]; then v="$a"; elif [[ -z "$u" ]]; then u="$a"; fi ;; esac; done
f="$NFTBAN_TEST_CASE/systemctl.$v.${u:-none}"
[[ -f "$f" ]] && { cat "$f"; exit 0; }
case "$v" in is-active) echo inactive; exit 3 ;; is-enabled) exit 1 ;; *) exit 0 ;; esac
EOF
    printf '#!/bin/sh\nexit 1\n' > "$C/bin/nft"
    printf '#!/bin/sh\nexit 0\n' > "$C/bin/dpkg"
    cat > "$C/bin/date" <<EOF
#!/bin/bash
for a in "\$@"; do case "\$a" in +%s) echo $NOW; exit 0 ;; +%Y-%m-%dT%H:%M:%SZ) echo "2026-12-07T08:53:20Z"; exit 0 ;; esac; done
exec /bin/date "\$@"
EOF
    chmod 0755 "$C/bin/"*
}

# validator <json|none>: the stub nftban-validate prints <json> (none = exits 1, no output)
validator() {
    if [[ "$1" == none ]]; then printf '#!/bin/sh\nexit 1\n' > "$C/lib/bin/nftban-validate"
    else printf '#!/bin/sh\ncat <<'"'"'J'"'"'\n%s\nJ\n' "$1" > "$C/lib/bin/nftban-validate"; fi
    chmod 0755 "$C/lib/bin/nftban-validate"
}

VJSON_OK='{"schema_version":"1.84.0","status":"protected","service_state":{"nftband":"RUNNING"},"modules":{"ddos":{"config":"enabled","structural":"present","effective":"enforcing"},"portscan":{"config":"enabled","structural":"present","effective":"enforcing"},"loginmon":{"config":"enabled","structural":"present","runtime":"running","effective":"idle"},"botguard":{"config":"disabled"},"blacklist":{"manual":{"state":"idle"},"feeds":{"state":"loaded"},"geoban":{"state":"disabled"}}},"consistency":{"kernel_vs_validator":"ok"},"findings":[]}'

build() {   # -> PAYLOAD (the wire bytes)
    mkdir -p "$C/lib/bin"
    PAYLOAD=$(NFTBAN_TEST_CASE="$C" PATH="$C/bin:/usr/bin:/bin" NFTBAN_LIB_DIR="$C/lib" NFTBAN_CONFIG_DIR="$C/etc" \
        NFTBAN_CACHE_DIR="$C/cache" NFTBAN_VALIDATE_DIR="$C/validate" NFTBAN_COMMUNITY_CONF="$C/etc/conf.d/community_stats.conf" \
        bash -c 'C_CONF="$NFTBAN_COMMUNITY_CONF"; source "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1; set +e +u; trap - ERR; NFTBAN_COMMUNITY_CONF="$C_CONF"; nftban_community_build_payload_v3' 2>/dev/null)
    jq -e . >/dev/null <<< "$PAYLOAD" || fail "payload is not JSON: $PAYLOAD"
    [[ "$(jq -r .anonymous_install_id <<< "$PAYLOAD")" == "00000000-0000-4000-8000-000000000001" ]] || fail "install id not read from the case conf"
}
f() { jq -r "$1" <<< "$PAYLOAD"; }

AGREED_STATES='["unavailable","installed_disabled","enabled_ok","enabled_warn","enabled_degraded","enabled_fatal","unknown"]'
agreed() {   # every C-row field is inside its agreed value set
    jq -e --argjson st "$AGREED_STATES" '
        ([.modules[]] | all(. as $v | $st | index($v)))
        and (.health.last_validate_age_bucket | IN("<1h","1-6h","6-24h","1-7d",">7d","unknown"))
        and (.api_metrics.metrics_available | IN("true","false","unknown"))
        and (.api_metrics.api_enabled | IN("true","unknown"))
        and (.rbl.rbl_enabled | IN("true","false","unknown"))
        and (.rbl.rblmon_enabled | IN("true","false","unknown"))
        and (.rbl.rblmon_watchlist_empty | IN("true","false","unknown"))' <<< "$PAYLOAD" >/dev/null \
        || fail "$1: a field outside the agreed values: $(jq -c '{modules,health:.health.last_validate_age_bucket,api_metrics,rbl}' <<< "$PAYLOAD")"
}

# --- C1 + C3 (<1h) + C7: OK host, DDoS disabled by .local, botguard enabled by .local -------------
fresh c1; validator "$VJSON_OK"
sed -i 's/^DDOS_ENABLED=.*/DDOS_ENABLED="true"/' "$C/etc/conf.d/ddos/main.conf"
sed -i 's/^PORTSCAN_ENABLED=.*/PORTSCAN_ENABLED="true"/' "$C/etc/conf.d/portscan/main.conf"
printf 'DDOS_ENABLED="false"\n' > "$C/etc/conf.d/ddos/main.conf.local"
printf 'HTTP_BOTGUARD_ENABLED="true"\n' > "$C/etc/conf.d/botguard/main.conf.local"
printf 'GEOBAN_ENABLED="false"\n' > "$C/etc/conf.d/geoban/main.conf.local"
build; agreed c1
[[ "$(f .health.overall_status)" == OK ]] || fail "c1: fixture host is not OK: $(f .health.overall_status)"
[[ "$(f .modules.ddos)" == installed_disabled ]] || fail "C1: DDoS disabled by main.conf.local reported $(f .modules.ddos) (overall copied)"
[[ "$(f .modules.portscan)" == enabled_ok ]] || fail "C1: portscan $(f .modules.portscan)"
[[ "$(f .modules.feeds)" != "" ]] || fail "C1: feeds missing"
[[ "$(f .modules.botguard)" == unknown ]] || fail "C7: botguard enabled by .local but validator says disabled -> unknown, got $(f .modules.botguard)"
[[ "$(f .modules.geoban)" == installed_disabled ]] || fail "C7: geoban disabled by .local reported $(f .modules.geoban)"
[[ "$(f .health.last_validate_age_bucket)" == "<1h" ]] || fail "C3: a result produced now must be <1h, got $(f .health.last_validate_age_bucket)"
pass "C1/C7: per-module state from its own switch (.local wins) and own health; C3 <1h for a result produced now"

# --- C1 fatal module on an OK host ---------------------------------------------------------------
fresh c1b; validator "$(jq -c '.modules.portscan.structural = "missing"' <<< "$VJSON_OK")"
sed -i 's/^PORTSCAN_ENABLED=.*/PORTSCAN_ENABLED="true"/' "$C/etc/conf.d/portscan/main.conf"
build; agreed c1b
[[ "$(f .modules.portscan)" == enabled_fatal ]] || fail "C1: portscan structural missing -> enabled_fatal, got $(f .modules.portscan)"
[[ "$(f .modules.loginmon)" == enabled_ok ]] || fail "C1: loginmon must not copy another module: $(f .modules.loginmon)"
pass "C1: one module fatal, the others keep their own state"

# --- C3 from the validate unit result; C4; C6; rbl normalisation; C2 -----------------------------
fresh c3; validator none
cp <(printf '%s\n' "$VJSON_OK") "$C/validate/last.json"; touch -d "@$((NOW - 7200))" "$C/validate/last.json"
build; [[ "$(f .health.last_validate_age_bucket)" == "1-6h" ]] || fail "C3: 2 h old unit result -> 1-6h, got $(f .health.last_validate_age_bucket)"
touch -d "@$((NOW - 8*86400))" "$C/validate/last.json"
build; [[ "$(f .health.last_validate_age_bucket)" == ">7d" ]] || fail "C3: 8 d old -> >7d, got $(f .health.last_validate_age_bucket)"
rm -f "$C/validate/last.json"
build; agreed c3
[[ "$(f .health.last_validate_age_bucket)" == unknown ]] || fail "C3: no result -> unknown"
[[ "$(f .modules.loginmon)" == unknown ]] || fail "C1: enabled loginmon with no validator result -> unknown, got $(f .modules.loginmon)"
pass "C3: 1-6h / >7d from the unit result age, unknown without a result; no result = module health unknown"

fresh c4
build; [[ "$(f .api_metrics.metrics_available)" == unknown ]] || fail "C4: no stats file, no timer answer -> unknown"
echo disabled > "$C/systemctl.is-enabled.nftban-unified-exporter.timer"
build; [[ "$(f .api_metrics.metrics_available)" == false ]] || fail "C4: timer disabled -> false, got $(f .api_metrics.metrics_available)"
echo '{}' > "$C/cache/metrics/stats.json"
build; [[ "$(f .api_metrics.metrics_available)" == true ]] || fail "C4: stats file -> true"
pass "C4: metrics_available true / false / unknown"

fresh c6
sed -i 's/^NFTBAN_MAIL_ENABLED=.*/NFTBAN_MAIL_ENABLED="YES"/' "$C/etc/conf.d/mail.conf"
build
[[ "$(f .communication.alert_transport_classes)" == email ]] || fail "c6: mail fixture not on"
[[ "$(f .modules.tunnel)" == installed_disabled ]] || fail "C6: tunnel switch NO -> installed_disabled even with mail on, got $(f .modules.tunnel)"
[[ "$(f .modules.communication)" == enabled_ok ]] || fail "communication with mail on -> enabled_ok, got $(f .modules.communication)"
printf 'NFTBAN_TUNNEL_ENABLED="YES"\n' > "$C/etc/conf.d/tunnel/main.conf.local"
build; [[ "$(f .modules.tunnel)" == enabled_ok ]] || fail "C6: tunnel YES -> enabled_ok, got $(f .modules.tunnel)"
pass "C6: modules.tunnel follows the DNS tunnel switch, not the alert transport"

fresh rbl
sed -i 's/^NFTBAN_RBL_ENABLED=.*/NFTBAN_RBL_ENABLED="false"/' "$C/etc/conf.d/rbl/main.conf"
build; [[ "$(f .rbl.rbl_enabled)|$(f .rbl.rblmon_enabled)" == "false|false" ]] || fail "rbl off -> false|false, got $(f .rbl.rbl_enabled)|$(f .rbl.rblmon_enabled)"
sed -i 's/^NFTBAN_RBL_ENABLED=.*/NFTBAN_RBL_ENABLED="YES"/' "$C/etc/conf.d/rbl/main.conf"
echo "nftban-rbl-check.timer enabled" > "$C/systemctl.list-unit-files.none"
build; [[ "$(f .rbl.rbl_enabled)|$(f .rbl.rblmon_enabled)" == "true|true" ]] || fail "rbl YES -> true|true, got $(f .rbl.rbl_enabled)|$(f .rbl.rblmon_enabled)"
printf '# watchlist\n' > "$C/etc/conf.d/rbl/watchlist.conf"
build; [[ "$(f .rbl.rblmon_watchlist_empty)" == true ]] || fail "C2: comment-only watchlist -> true"
printf '198.51.100.5|mail relay|mail|\n203.0.113.7|web||\n' >> "$C/etc/conf.d/rbl/watchlist.conf"
build; [[ "$(f .rbl.rblmon_watchlist_empty)" == false ]] || fail "C2: 2 entries -> false, got $(f .rbl.rblmon_watchlist_empty)"
grep -qE '198\.51\.100\.5|203\.0\.113\.7|mail relay' <<< "$PAYLOAD" && fail "C2: a watchlist entry leaked into the payload"
rm -f "$C/etc/conf.d/rbl/main.conf"
build; agreed rbl
[[ "$(f .rbl.rbl_enabled)|$(f .rbl.rblmon_enabled)" == "unknown|unknown" ]] || fail "rbl config absent -> unknown|unknown, got $(f .rbl.rbl_enabled)|$(f .rbl.rblmon_enabled)"
pass "rbl_enabled/rblmon_enabled normalised true/false/unknown; C2 watchlist_empty from the entry count, no entry in the payload"
# --- A: nft_table_present "false" only after a successful read --------------------------------
fresh nft
build; [[ "$(f .health.nft_table_present)" == unknown ]] || fail "A: nft list tables failed -> unknown, got $(f .health.nft_table_present)"
printf '#!/bin/sh\necho "table inet filter"\n' > "$C/bin/nft"
build; [[ "$(f .health.nft_table_present)" == false ]] || fail "A: read OK, no nftban table -> false, got $(f .health.nft_table_present)"
printf '#!/bin/sh\nprintf "table inet filter\\ntable ip nftban\\ntable ip6 nftban\\n"\n' > "$C/bin/nft"
build; [[ "$(f .health.nft_table_present)" == true ]] || fail "A: nftban table listed -> true, got $(f .health.nft_table_present)"
pass "A: nft_table_present unknown (read failed) / false (read, none) / true"

# --- B: watchlist_empty unknown whenever RBL or the RBL monitor is off/unknown -----------------
fresh wlb
printf '# watchlist\n' > "$C/etc/conf.d/rbl/watchlist.conf"
sed -i 's/^NFTBAN_RBL_ENABLED=.*/NFTBAN_RBL_ENABLED="false"/' "$C/etc/conf.d/rbl/main.conf"
build; [[ "$(f .rbl.rblmon_watchlist_empty)" == unknown ]] || fail "B: RBL off -> unknown, got $(f .rbl.rblmon_watchlist_empty)"
sed -i 's/^NFTBAN_RBL_ENABLED=.*/NFTBAN_RBL_ENABLED="true"/' "$C/etc/conf.d/rbl/main.conf"
build; [[ "$(f .rbl.rblmon_enabled)|$(f .rbl.rblmon_watchlist_empty)" == "false|unknown" ]] || fail "B: RBL on, monitor timer absent -> false|unknown, got $(f .rbl.rblmon_enabled)|$(f .rbl.rblmon_watchlist_empty)"
rm -f "$C/etc/conf.d/rbl/main.conf"
build; [[ "$(f .rbl.rblmon_watchlist_empty)" == unknown ]] || fail "B: RBL unknown -> unknown"
pass "B: rblmon_watchlist_empty unknown when RBL or the monitor is off/unknown"
echo "ALL PASS"
