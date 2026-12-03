#!/usr/bin/env bash
# =============================================================================
# NFTBan - Suricata at /usr/sbin: `nftban modes` and LoginMon agree with nftband (v1.239.1 O3)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="suricata_sbin_modes_agree_v1239_1_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="v1.239.1 O3 (v1.239.0 RC R1 Rocky 9 / R2 Rocky 10: EPEL installs /usr/sbin/suricata; readers checked only /usr/bin/suricata, nftband resolved LoginMon auto to classic while nftban modes said suricata). Runs the REAL CLI entry (cli/sbin/nftban, its own set -Eeuo pipefail) as `nftban modes --json` with LOGIN_MODE=auto, a fake systemctl reporting suricata active, no EVE file, and the executable only at the second candidate (/usr/sbin role, via the test seam _NFTBAN_SURICATA_CANDIDATES). Expect login effective = hybrid, the daemon's answer for auto + Suricata available (internal/loginmon detectMode, pinned by login_detect_mode_matches_daemon_v1239_test.sh), and the shared rule nftban_suricata_binary (lib/suricata_binary.sh) returning the /usr/sbin candidate under the CLI IFS. Controls: no executable anywhere -> classic; service down -> classic. Hermetic: no root, no Suricata, no daemon. The daemon side is internal/loginmon/suricata_sbin_v1239_1_test.go; the real EL run (EPEL suricata, nftband + modes + login status) is an RC row."
# meta:input="cli/sbin/nftban,cli/lib/nftban/lib/suricata_binary.sh,cli/lib/nftban/cli/cmd_modes.sh,cli/lib/nftban/core/nftban_login.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,jq"
# meta:ta.id="suricata_sbin_modes_agree_v1239_1_test"
# meta:ta.owner="loginmon"
# meta:ta.module="suricata-binary-resolution"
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
CLI="$ROOT/cli/sbin/nftban"
command -v jq >/dev/null 2>&1 || { echo "  FATAL: jq needed"; exit 2; }
[[ -f "$CLI" ]] || { echo "  FATAL: $CLI missing"; exit 2; }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/etc/conf.d/login" "$W/bin" "$W/log" "$W/run" "$W/cache" "$W/data"
printf 'LOGIN_MODE="auto"\n' > "$W/etc/conf.d/login/main.conf"
: > "$W/etc/nftban.conf"
UB="$W/usr-bin-suricata"; US="$W/usr-sbin-suricata"
printf '#!/bin/sh\nexit 0\n' > "$US"; chmod 0755 "$US"
# fake systemctl: is-active suricata* → $FAKE_SURI_ACTIVE (0/3); everything else inactive.
cat > "$W/bin/systemctl" <<'EOF'
#!/bin/bash
if [[ "$1" == is-active ]]; then
  for a in "$@"; do [[ "$a" == suricata* ]] && exit "${FAKE_SURI_ACTIVE:-0}"; done
  exit 3
fi
exit 0
EOF
# fake pgrep: the service check falls back to `pgrep -f suricata`; never see the host's processes.
printf '#!/bin/bash\n[[ "${FAKE_SURI_ACTIVE:-0}" == 0 ]]\n' > "$W/bin/pgrep"
chmod 0755 "$W/bin/systemctl" "$W/bin/pgrep"

modes_login() {  # prints login.effective from `nftban modes --json`
  env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" FAKE_SURI_ACTIVE="${1:-0}" \
      _NFTBAN_SURICATA_CANDIDATES="$2" \
      NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LOG_DIR="$W/log" \
      NFTBAN_RUN_DIR="$W/run" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_DATA_DIR="$W/data" \
      bash "$CLI" modes --json 2>"$W/err" | jq -r '.login.effective // .modules.login.effective // empty' 2>/dev/null
}

echo "--- A. nftban modes --json (real CLI entry) ---"
got=$(modes_login 0 "$UB $US")
[[ "$got" == hybrid ]] && ok "A1 executable only at /usr/sbin + service active → login effective hybrid (nftband's answer)" \
  || no "A1 modes login effective" "got '${got}' want hybrid; $(head -c 300 "$W/err")"
got=$(modes_login 0 "$W/none1 $W/none2")
[[ "$got" == classic ]] && ok "A2 control: no executable anywhere → classic" || no "A2 no executable" "got '$got'"
got=$(modes_login 3 "$UB $US")
[[ "$got" == classic ]] && ok "A3 control: service not running → classic (score 1)" || no "A3 service down" "got '$got'"

echo "--- B. the shared rule, identical under the CLI IFS and the default IFS ---"
# rule <ifs-setup> : prints "<found path>|<is_candidate rc>|<caller IFS unchanged yes/no>"
rule() {
  env -i PATH="/usr/bin:/bin" _NFTBAN_SURICATA_CANDIDATES="$UB $US" NFTBAN_CONFIG_DIR="$W/etc" bash -c \
    'set -Eeuo pipefail; '"$1"'; before=$(printf %q "$IFS"); source "'"$ROOT"'/cli/lib/nftban/lib/suricata_binary.sh"
     p=$(nftban_suricata_binary ""); c=0; nftban_suricata_binary_is_candidate "$p" || c=$?
     [[ "$(printf %q "$IFS")" == "$before" ]] && u=yes || u=no; printf "%s|%s|%s" "$p" "$c" "$u"' 2>&1
}
r_cli=$(rule 'IFS=$'"'"'\n\t'"'"'')
r_def=$(rule ':')
[[ "$r_cli" == "$US|0|yes" ]] && ok "B1 CLI IFS: /usr/sbin candidate found, is_candidate true, caller IFS unchanged" || no "B1 CLI IFS" "got '$r_cli'"
[[ "$r_def" == "$US|0|yes" ]] && ok "B1b default IFS: same answer" || no "B1b default IFS" "got '$r_def'"
grep -qE '^[[:space:]]*local[[:space:]]+IFS' "$ROOT/cli/lib/nftban/lib/suricata_binary.sh" \
  && no "B1c function-level IFS in suricata_binary.sh (Semgrep ifs-tampering)" || ok "B1c no function-level IFS assignment in suricata_binary.sh"
r=$(env -i PATH="/usr/bin:/bin" _NFTBAN_SURICATA_CANDIDATES="$UB $US" NFTBAN_CONFIG_DIR="$W/etc" bash -c \
    'source "'"$ROOT"'/cli/lib/nftban/lib/suricata_binary.sh"; nftban_suricata_binary "'"$W"'/custom/suricata" || echo RC1' 2>&1)
[[ "$r" == RC1 ]] && ok "B2 an explicit non-default configured path is the only path checked" || no "B2 configured path" "got '$r'"

echo "--- C. no reader keeps its own /usr/bin-only check ---"
left=$(grep -rnE '\[\[ -x "?/usr/bin/suricata"? \]\]' "$ROOT/cli/lib/nftban" --include=*.sh 2>/dev/null | grep -v '/tests/' || true)
[[ -z "$left" ]] && ok "C1 no '[[ -x /usr/bin/suricata ]]' reader left in product shell" || no "C1 old check left" "$left"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
