#!/usr/bin/env bash
# =============================================================================
# NFTBan - Suricata at /usr/sbin: `nftban modes` and LoginMon agree with nftband (v1.239.1 O3)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="suricata_sbin_modes_agree_v1239_1_test"
# meta:type="test"
# meta:version="1.1.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="v1.239.1 O3 (v1.239.0 RC R1 Rocky 9 / R2 Rocky 10: EPEL installs /usr/sbin/suricata; readers checked only /usr/bin/suricata, nftband resolved LoginMon auto to classic while nftban modes said suricata). Runs the REAL CLI entry (cli/sbin/nftban, its own set -Eeuo pipefail) as `nftban modes --json` with LOGIN_MODE=auto, a fake systemctl reporting suricata active, no EVE file, and the executable only at the second candidate (/usr/sbin role, via the test seam _NFTBAN_SURICATA_CANDIDATES). v1.239.2 (v1.239.1 RC O3: on Rocky 9.9/10.3 Enforcing the root CLI still said hybrid while the confined daemon resolved classic): part A drives `nftban modes` with a socket file + fake socat answering the existing modules IPC and expects Login effective = nftband's answer (classic while every CLI-side check passes; hybrid while none does; unavailable with no answer; table text). Part B keeps the shared binary rule nftban_suricata_binary returning the /usr/sbin candidate under the CLI IFS. Hermetic: no root, no Suricata, no daemon. The daemon side is internal/loginmon/suricata_sbin_v1239_1_test.go; the real EL run (EPEL suricata, nftband + modes + login status) is an RC row."
# meta:input="cli/sbin/nftban,cli/lib/nftban/lib/module_authority.sh,cli/lib/nftban/lib/suricata_binary.sh,cli/lib/nftban/cli/cmd_modes.sh,cli/lib/nftban/core/nftban_login.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,jq,python3"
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

# v1.239.2: `nftban modes` Login Effective is nftband's own answer (existing modules IPC), never the
# CLI's recomputation. A socket file + fake socat stand in for nftband (FAKE_IPC = its answer).
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()' "$W/run/nftband.sock"
cat > "$W/bin/socat" <<'EOF2'
#!/bin/bash
cat >/dev/null
[[ -n "${FAKE_IPC:-}" ]] || exit 1
printf '%s\n' "$FAKE_IPC"
EOF2
chmod 0755 "$W/bin/socat"
ipc_mode() { jq -cn --arg m "$1" '{ok:true,data:[{name:"loginmon",enabled:true,running:true,extra:{mode:$m,suricata_available:false}}]}'; }

modes_login() {  # $1 service rc, $2 candidates, $3 nftband answer ("" = none), $4 json|"" → login.effective or the table
  env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" FAKE_SURI_ACTIVE="${1:-0}" FAKE_IPC="${3:-}" \
      _NFTBAN_SURICATA_CANDIDATES="$2" \
      NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LOG_DIR="$W/log" \
      NFTBAN_RUN_DIR="$W/run" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_DATA_DIR="$W/data" \
      bash "$CLI" modes ${4:+--json} 2>"$W/err" | { if [[ -n "${4:-}" ]]; then jq -r '.modules.login.effective // empty' 2>/dev/null; else cat; fi; }
}

echo "--- A. nftban modes shows nftband's mode (real CLI entry) ---"
# A1 = the v1.239.1 RC O3 case: as root every CLI check passes (executable at /usr/sbin, service
# active), while the confined daemon answers classic. The row must say classic.
got=$(modes_login 0 "$UB $US" "$(ipc_mode classic)" json)
[[ "$got" == classic ]] && ok "A1 CLI-side checks all pass, nftband answers classic → login effective classic (the daemon's mode)" \
  || no "A1 modes login effective" "got '${got}' want classic; $(head -c 300 "$W/err")"
got=$(modes_login 3 "$W/none1 $W/none2" "$(ipc_mode hybrid)" json)
[[ "$got" == hybrid ]] && ok "A2 nftband answers hybrid → hybrid, whatever the CLI would compute" || no "A2 hybrid" "got '$got'"
got=$(modes_login 0 "$UB $US" "" json)
[[ "$got" == unavailable ]] && ok "A3 nftband gives no answer → unavailable (no CLI guess)" || no "A3 no answer" "got '$got'"
t=$(modes_login 0 "$UB $US" "" "")
grep -qE '^Login +auto +Unavailable +nftband did not answer' <<<"$t" && ok "A4 table: Login auto Unavailable 'nftband did not answer'" \
  || no "A4 table" "$(grep -m1 '^Login' <<<"$t")"
t=$(modes_login 0 "$UB $US" "$(ipc_mode classic)" "")
grep -qE '^Login +auto +classic +Auto, resolved by nftband' <<<"$t" && ok "A5 table: Login auto classic 'Auto, resolved by nftband'" \
  || no "A5 table" "$(grep -m1 '^Login' <<<"$t")"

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
