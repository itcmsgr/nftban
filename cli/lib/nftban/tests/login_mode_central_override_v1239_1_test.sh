#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239.1 §3d(d): one reader for LOGIN_MODE, central override included
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="login_mode_central_override_v1239_1_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-04"
# meta:description="BUG-LOGIN-MODE-CLI-READERS-IGNORE-CENTRAL-OVERRIDE (v1.239.0 RC §3d(d), EL9+EL10): `nftban config set login LOGIN_MODE=suricata` writes LOGIN_MODE into /etc/nftban/nftban.conf.local, which nftband's LoginMon applies (internal/loginmon/module.go loadConfig, central override last), while `nftban modes` (cmd_modes.sh _modes_read_config conf.d/login/main.conf) and `nftban login status` (core/nftban_login.sh nftban_login_load_config, sources main.conf + main.conf.local) kept showing the old mode. Part 1 replays the shared fixture table internal/loginmon/testdata/login_mode_precedence.tsv (the daemon side runs it in login_mode_precedence_v1239_1_test.go) through lib/module_authority.sh nftban_login_mode_resolve and through core/nftban_config_schema.sh nftban_get_effective_mode login. Part 2 drives the REAL dispatcher cli/sbin/nftban (its own set -Eeuo pipefail + IFS) on a sandbox config tree. v1.241 row 1127 (owner 2026-12-20, LOGIN_MODE deprecated): config set login LOGIN_MODE=hybrid still writes nftban.conf.local rc 0 and the shared reader resolves hybrid (its remaining consumer: legacy `nftban login run`), while `modes --json` login is [deprecated, none, input_sources null], the modes table Login row says no mode / Sources UNKNOWN and `login status` shows no Configured/Active Mode line (UNKNOWN sources without a daemon); config set LOGIN_MODE=suricata -> shared reader suricata. Non-vacuity: LMC_SUBJECT_ROOT=<origin/main tree> must FAIL part 2 (the resolver is absent there, part 1 reports NOT_EXECUTED rows). Sandbox only (temp NFTBAN_CONFIG_DIR); the host /etc/nftban is never read or written; no daemon, no traffic, no firewall change."
# meta:input="cli/sbin/nftban, cli/lib/nftban (repo, read-only); internal/loginmon/testdata/login_mode_precedence.tsv; temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure, 2 NOT_EXECUTED"
# meta:depends="bash,mktemp,grep,jq,timeout"
# meta:inventory.files="cli/lib/nftban/lib/module_authority.sh,cli/lib/nftban/cli/cmd_modes.sh,cli/lib/nftban/core/nftban_login.sh,cli/lib/nftban/core/nftban_config_schema.sh,cli/lib/nftban/cli/cmd_config.sh"
# meta:inventory.binaries="bash,jq,timeout"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_LIB_DIR,LMC_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="login_mode_central_override_v1239_1_test"
# meta:ta.owner="core"
# meta:ta.module="login"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF_REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
REPO="${LMC_SUBJECT_ROOT:-$SELF_REPO}"
LIB="$REPO/cli/lib/nftban"
TSV="$SELF_REPO/internal/loginmon/testdata/login_mode_precedence.tsv"
for f in "$REPO/cli/sbin/nftban" "$LIB/lib/module_authority.sh" "$TSV"; do
    [[ -r "$f" ]] || { echo "NOT_EXECUTED: missing $f" >&2; exit 2; }
done
command -v jq >/dev/null 2>&1 || { echo "NOT_EXECUTED: jq missing" >&2; exit 2; }
echo "subject: $REPO"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
unset LOGIN_MODE

# --- Part 1: the shared fixture table through the shell reader ------------------------------
echo "=== Part 1: shared fixtures (daemon table) through nftban_login_mode_resolve ==="
names=(main.conf scorer.conf main.conf.local scorer.conf.local nftban.conf.local)
n=0
while IFS=$'\t' read -r name c1 c2 c3 c4 c5 want_raw _want_eff; do
    [[ -z "$name" || "$name" == \#* ]] && continue
    n=$((n+1))
    sb="$W/p1/$name"; mkdir -p "$sb/conf.d/login"
    cells=("$c1" "$c2" "$c3" "$c4" "$c5")
    for i in 0 1 2 3 4; do
        [[ "${cells[$i]}" == - ]] && continue
        if [[ $i -eq 4 ]]; then dst="$sb/${names[$i]}"; else dst="$sb/conf.d/login/${names[$i]}"; fi
        printf '%b\n' "${cells[$i]}" > "$dst"
    done
    [[ "$want_raw" == "<empty>" ]] && want_raw=""
    case "$want_raw" in auto|classic|suricata|hybrid) want_mode="$want_raw" ;; *) want_mode=auto ;; esac
    r=$(env -u LOGIN_MODE NFTBAN_CONFIG_DIR="$sb" bash -c "source '$LIB/lib/module_authority.sh' >/dev/null 2>&1; declare -F nftban_login_mode_resolve >/dev/null || { echo NOT_EXECUTED; exit 0; }; nftban_login_mode_resolve" 2>&1)
    IFS=$'\t' read -r mode raw _src st <<<"$r"
    if [[ "$mode" == NOT_EXECUTED ]]; then no "$name: resolver absent in subject"; continue; fi
    [[ "$raw" == - ]] && raw=""
    if [[ "$mode" == "$want_mode" ]] && { [[ "$st" == unset ]] || [[ "$raw" == "$want_raw" ]]; }; then
        ok "$name: mode=$mode raw='${raw}' ($st) == daemon '$want_raw'"
    else
        no "$name: shell [$r] != daemon raw '$want_raw' (acts as $want_mode)"
    fi
    # The config schema reader (nftban config test / show) agrees on the configured value.
    s=$(env -u LOGIN_MODE NFTBAN_CONFIG_DIR="$sb" NFTBAN_LIB_DIR="$LIB" bash -c "
        source '$LIB/core/nftban_config_schema.sh' >/dev/null 2>&1; nftban_detect_suricata(){ return 1; }
        nftban_get_effective_mode login" 2>&1)
    case "$want_mode" in auto) want_s=classic ;; *) want_s="$want_mode" ;; esac
    [[ "$s" == "$want_s" ]] && ok "$name: config schema login mode $s" || no "$name: config schema login mode" "got '$s' want '$want_s'"
done < "$TSV"
[[ $n -ge 10 ]] && ok "fixture rows replayed: $n" || no "fixture rows replayed: $n (<10)"

# --- Part 2: the real dispatcher on a sandbox tree ------------------------------------------
echo "=== Part 2: real CLI (cli/sbin/nftban) on a sandbox config tree ==="
SB="$W/p2"; mkdir -p "$SB/etc/conf.d/login" "$SB/log" "$SB/data" "$SB/cache" "$SB/run" "$W/bin"
cp "$SELF_REPO/etc/nftban/conf.d/login/main.conf" "$SB/etc/conf.d/login/main.conf"
cp "$SELF_REPO/etc/nftban/conf.d/login_alert.conf" "$SB/etc/conf.d/login_alert.conf"
# No live Suricata / services: deterministic availability (systemctl and suricata absent).
printf '#!/bin/sh\nexit 3\n' > "$W/bin/systemctl"; chmod 0755 "$W/bin/systemctl"
nft_cli(){
    env -u LOGIN_MODE NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_LOG_DIR="$SB/log" \
        NFTBAN_DATA_DIR="$SB/data" NFTBAN_CACHE_DIR="$SB/cache" NFTBAN_RUN_DIR="$SB/run" NFTBAN_NO_BANNER=1 \
        PATH="$W/bin:$PATH" timeout 120 bash "$REPO/cli/sbin/nftban" "$@" 2>&1
}
# v1.241 row 1127 (owner 2026-12-20, LOGIN_MODE deprecated): `modes` and `login status` show no
# configured or active mode (nftband's input sources instead; UNKNOWN without a daemon). The
# shared reader still resolves the central override, for its remaining consumer, the legacy
# `nftban login run` (core/nftban_login.sh nftban_login_load_config).
resolve(){ env -u LOGIN_MODE NFTBAN_CONFIG_DIR="$SB/etc" bash -c "source '$LIB/lib/module_authority.sh' >/dev/null 2>&1; nftban_login_mode_resolve" 2>&1 | cut -f1; }
pre=$(nft_cli modes --json); pre_cfg=$(sed -n '/^{/,$p' <<<"$pre" | jq -r '.modules.login.config' 2>/dev/null)
[[ "$pre_cfg" == deprecated ]] && ok "before: modes --json login.config 'deprecated' (no configured mode shown)" || no "before: modes --json login.config" "got '$pre_cfg'"

out=$(nft_cli config set login LOGIN_MODE=hybrid); rc=$?
grep -q 'LOGIN_MODE="hybrid"' "$SB/etc/nftban.conf.local" 2>/dev/null && [[ $rc -eq 0 ]] \
    && ok "config set login LOGIN_MODE=hybrid rc 0 -> nftban.conf.local (old automation keeps working)" || no "config set rc=$rc" "$out"
grep -q 'LOGIN_MODE is deprecated' <<<"$out" && ! grep -q 'systemctl restart nftband' <<<"$out" \
    && ok "config set prints the deprecation note (nothing to apply), no restart instruction" \
    || no "config set: deprecation note" "$(tail -3 <<<"$out" | tr '\n' '|')"
[[ "$(resolve)" == hybrid ]] && ok "shared reader (legacy login run) resolves the central override: hybrid" || no "shared reader" "got '$(resolve)'"
j=$(nft_cli modes --json); lj=$(sed -n '/^{/,$p' <<<"$j" | jq -c '.modules.login | [.config, .effective, .input_sources]' 2>/dev/null)
[[ "$lj" == '["deprecated","none",null]' ]] && ok "modes --json login: deprecated, none, input_sources null (no nftband)" || no "modes --json login" "got '$lj'"
t=$(nft_cli modes); grep -qE '^Login +- +no mode +Sources: UNKNOWN \(nftband did not answer\)' <<<"$t" && ok "modes table: Login - no mode, Sources UNKNOWN (no nftband)" \
    || no "modes table" "$(grep -m1 '^Login' <<<"$t")"
ls=$(nft_cli login status)
if grep -qE '^(Configured|Active) Mode' <<<"$ls" || ! grep -q '^  UNKNOWN (nftband did not answer)$' <<<"$ls"; then
    no "login status: a mode line is shown or the sources are not UNKNOWN" "$(grep -m2 -E 'Mode:|UNKNOWN' <<<"$ls" | tr '\n' '|')"
else
    ok "login status: no Configured/Active Mode line; input sources UNKNOWN (no nftband)"
fi

out=$(nft_cli config set login LOGIN_MODE=suricata); rc=$?
[[ $rc -eq 0 && "$(resolve)" == suricata ]] && ok "config set suricata rc 0 -> shared reader suricata (the RC §3d(d) command)" \
    || no "config set suricata" "rc=$rc got '$(resolve)'"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
