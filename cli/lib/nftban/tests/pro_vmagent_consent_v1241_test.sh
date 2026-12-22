#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 D23: vmagent sends to PRO only with consent; `pro disable` moves its config aside
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="pro_vmagent_consent_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 D23. Before, `nftban pro disable` stopped and disabled vmagent but left its PRO config (remote_write to the portal) in place, so any later start resumed sending, and setup/install_vmagent.sh start never checked consent. S: the REAL start_vmagent (install_vmagent.sh sourced, recording systemctl) with a PRO config and no recorded consent refuses (no enable, no restart); with a consent record that is not root's it refuses; with a user-backend config it starts. Root only: with consent=on it starts, with consent=off it refuses. D: the REAL nftban_pro_cmd_disable (its /etc/victoriametrics path rewritten to a sandbox) stops and disables vmagent and moves the PRO config aside (content kept, no vmagent.yml left); a non-PRO config is left in place. Set PVC_SUBJECT_ROOT to an older tree: the S refusals and D must FAIL there. Sandbox only; no real systemd, no network."
# meta:input="cli/lib/nftban/setup/install_vmagent.sh,cli/lib/nftban/cli/cmd_pro.sh,cli/lib/nftban/lib/nftban_pro.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep,awk,stat"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,grep,awk,stat"
# meta:inventory.env_vars="PVC_SUBJECT_ROOT,NFTBAN_PRO_CONSENT_FILE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (the consent=on/off arms run only as root)"
# meta:ta.id="pro_vmagent_consent_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="pro"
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
LIBDIR="${PVC_SUBJECT_ROOT:-$(cd "$HERE/.." && pwd)}"
PASS=0; FAIL=0; SKIP=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }; sk(){ SKIP=$((SKIP+1)); echo "  [SKIP] $1"; }
ROOT=false; [[ $EUID -eq 0 ]] && ROOT=true
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
chmod 755 "$W"; mkdir -p "$W/bin" "$W/vm" "$W/etc"
cat > "$W/bin/systemctl" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$W/systemctl.log"
[[ "\$1" == is-active ]] && exit 0
exit 0
STUB
chmod 755 "$W/bin/systemctl"
PRO_CFG='# Managed by nftban
# vmagent Configuration - NFTBan Pro (Case B)
remote_write:
  - url: https://pro.nftban.com/api/v1/write'
USER_CFG='# Managed by nftban
remote_write:
  - url: https://metrics.example.invalid/api/v1/write'

# start <config text>: REAL start_vmagent; prints rc and whether systemctl restart was called
start() {
    printf '%s\n' "$1" > "$W/vm/vmagent.yml"; : > "$W/systemctl.log"
    local rc
    PATH="$W/bin:/usr/bin:/bin" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_PRO_CONSENT_FILE="$W/etc/pro.consent" NFTBAN_PRO_DATA_DIR="$W/pro" \
        bash -c 'source "$NFTBAN_LIB_DIR/setup/install_vmagent.sh" >/dev/null 2>&1; set +e; VMAGENT_CONFIG_DIR="$1"; start_vmagent >/dev/null 2>&1; echo $?' _ "$W/vm" > "$W/rc"
    rc=$(cat "$W/rc")
    grep -q '^restart vmagent' "$W/systemctl.log" && echo "rc=$rc started" || echo "rc=$rc not-started"
}

echo "=== S. start_vmagent ==="
rm -f "$W/etc/pro.consent"
r=$(start "$PRO_CFG"); [[ "$r" == "rc=1 not-started" ]] && ok "S PRO config, no consent: refused" || no "S PRO/missing: $r"
printf 'consent=on\n' > "$W/etc/pro.consent"
if [[ $ROOT == true ]]; then chown nobody "$W/etc/pro.consent"; fi
r=$(start "$PRO_CFG"); [[ "$r" == "rc=1 not-started" ]] && ok "S PRO config, consent record not root's: refused" || no "S PRO/untrusted: $r"
rm -f "$W/etc/pro.consent"
r=$(start "$USER_CFG"); [[ "$r" == "rc=0 started" ]] && ok "S user-backend config, no PRO consent: started" || no "S user: $r"
if [[ $ROOT == true ]]; then
    chown root:root "$W/etc"; chmod 0755 "$W/etc"
    printf 'consent=on\n' > "$W/etc/pro.consent"; chmod 0644 "$W/etc/pro.consent"
    r=$(start "$PRO_CFG"); [[ "$r" == "rc=0 started" ]] && ok "S PRO config, consent=on: started" || no "S PRO/on: $r"
    printf 'consent=off\n' > "$W/etc/pro.consent"
    r=$(start "$PRO_CFG"); [[ "$r" == "rc=1 not-started" ]] && ok "S PRO config, consent=off: refused" || no "S PRO/off: $r"
    # recording consent must not change the caller's umask: the vmagent config directory is
    # created right after it and the vmagent account has to be able to enter it
    r=$(umask 022; NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_PRO_CONSENT_FILE="$W/etc/pro.consent" NFTBAN_PRO_DATA_DIR="$W/pro" \
        bash -c 'source "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1; set +e; umask 022
            nftban_pro_record_consent on test >/dev/null 2>&1; echo "rc=$? umask=$(umask) $(grep -m1 ^consent= "$NFTBAN_PRO_CONSENT_FILE")"')
    [[ "$r" == "rc=0 umask=0022 consent=on" ]] && ok "S recording consent leaves the caller's umask unchanged" || no "S umask: $r"
else
    sk "S consent=on/off need a root-owned record"
fi

echo "=== D. pro disable moves the PRO config aside ==="
disable() { # disable <config text>
    rm -rf "$W/d"; mkdir -p "$W/d"; printf '%s\n' "$1" > "$W/d/vmagent.yml"; : > "$W/systemctl.log"
    PATH="$W/bin:/usr/bin:/bin" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_PRO_DATA_DIR="$W/pro" NFTBAN_PRO_VMAGENT_CONFIG="$W/d/vmagent.yml" D="$W/d" bash -c '
        source "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1; set +e
        fn=$(awk "/^nftban_pro_cmd_disable\\(\\)/{f=1} f{print} f&&/^\\}/{exit}" "$NFTBAN_LIB_DIR/cli/cmd_pro.sh")
        eval "${fn//\/etc\/victoriametrics/$D}"
        nftban_pro_record_consent() { return 0; }
        nftban_pro_cmd_disable' >/dev/null 2>&1
}
disable "$PRO_CFG"
aside=$(find "$W/d" -name 'vmagent.yml.pro-disabled.*' -print -quit)
if [[ ! -e "$W/d/vmagent.yml" && -n "$aside" ]] && grep -q 'pro.nftban.com' "$aside" \
   && grep -qx 'stop vmagent' "$W/systemctl.log" && grep -qx 'disable vmagent' "$W/systemctl.log"; then
    ok "D PRO config: vmagent stopped and disabled, config moved aside with its content"
else
    no "D PRO: $(ls "$W/d" | tr '\n' ' ') sysctl=$(tr '\n' '|' < "$W/systemctl.log")"
fi
disable "$USER_CFG"
[[ -f "$W/d/vmagent.yml" ]] && ! grep -qx 'stop vmagent' "$W/systemctl.log" \
    && ok "D user-backend config: left in place, vmagent not stopped" || no "D user: $(ls "$W/d" | tr '\n' ' ')"

echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[[ $FAIL -eq 0 ]]
