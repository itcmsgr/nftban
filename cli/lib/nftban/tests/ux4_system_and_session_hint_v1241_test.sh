#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 UX-4: bare `nftban system` acts; session-whitelist hint
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="ux4-system-and-session-hint-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="ux4_system_and_session_hint_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-ux"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="UX-SYSTEM-COMMAND-SHOWS-OTHER-COMMANDS-HELP-NO-OWN-ACTION and UX-OPERATOR-IP-ONLY-SESSION-WHITELISTED-NO-PERMANENT-HINT (v1.241 UX-4, wording only). Bare `nftban system` printed other verbs' help; it now runs the read-only services status and names the next command; the help's See also points at services status, not login help. After a COMMITTED update the operator whose SSH address is only in 00-session.conf (30 min) is told so once, with the permanent command `nftban whitelist add --static <ip>` (plain `whitelist add` is runtime-only); nothing is written. Runs the REAL _update_session_whitelist_hint against fixture whitelist.d dirs: no session address -> silent; address in a permanent file -> silent; only in 00-session.conf or absent -> hint; a longer address sharing the prefix does not count as a match. Static checks pin the system dispatch arm. Run against the v1.240 tree the checks FAIL (negative control). Reserved documentation addresses; no writes outside a temp dir."
# meta:inventory.files="cli/lib/nftban/cli/cmd_system.sh,cli/lib/nftban/cli/cmd_update.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

echo "[1] bare 'nftban system' runs the read-only status"
SYS="$LIB_DIR/cli/cmd_system.sh"
blk=$(awk '/^nftban_cmd_system\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$SYS")
arm=$(awk '/^[[:space:]]*""\)/{f=1} f{print} f&&/;;/{exit}' <<<"$blk")
grep -q 'nftban_system_status' <<<"$arm" && ok "empty action -> nftban_system_status" || bad "bare system does not run the status"
grep -q 'nftban system --help' <<<"$arm" && ok "bare system names the next command" || bad "no next-command line"
grep -qE '^[[:space:]]*(enable|disable|restart)\)' <<<"$blk" && ok "enable/disable/restart arms unchanged" || bad "verb arms changed"
grep -q '^See also: nftban services status' "$SYS" && ok "help See also -> services status" || bad "See also still points elsewhere"
grep -q '^See also: nftban login help' "$SYS" && bad "login help See also still present" || ok "unrelated login-help pointer gone"

echo "[2] session-whitelist hint (real function)"
UPD="$LIB_DIR/cli/cmd_update.sh"
awk '/^_update_session_whitelist_hint\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$UPD" > "$W/hint.sh"
[[ -s "$W/hint.sh" ]] || bad "_update_session_whitelist_hint not found"
mkdir -p "$W/etc/whitelist.d"
hint() { NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_OPERATOR_SESSION_IP="$1" bash -c 'source "$1"; _update_session_whitelist_hint' _ "$W/hint.sh" 2>&1; }
printf '192.0.2.10 # expires=0\n' > "$W/etc/whitelist.d/00-session.conf"
out=$(hint "")
[[ -z "$out" ]] && ok "no SSH session address -> silent" || bad "printed without a session address: $out"
out=$(hint 192.0.2.10)
[[ "$out" == *"whitelisted for 30 minutes only"* && "$out" == *"nftban whitelist add --static 192.0.2.10"* ]] \
    && ok "address only in 00-session.conf -> hint with the permanent (--static) command" || bad "session-only hint: $out"
printf '192.0.2.100\n' > "$W/etc/whitelist.d/99-manual.conf"
out=$(hint 192.0.2.10)
[[ -n "$out" ]] && ok "a longer address sharing the prefix (192.0.2.100) is not a match" || bad "prefix address suppressed the hint"
printf '192.0.2.100\n192.0.2.10   # admin\n' > "$W/etc/whitelist.d/99-manual.conf"
out=$(hint 192.0.2.10)
[[ -z "$out" ]] && ok "address in a permanent file -> silent" || bad "hint despite a permanent entry: $out"
out=$(hint 2001:db8::5)
[[ "$out" == *"--static 2001:db8::5"* ]] && ok "IPv6 session address -> hint" || bad "IPv6 hint: $out"
before=$(cd "$W/etc/whitelist.d" && cat -- *.conf | sha256sum)
hint 198.51.100.9 >/dev/null
after=$(cd "$W/etc/whitelist.d" && cat -- *.conf | sha256sum)
[[ "$before" == "$after" && ! -e "$W/etc/whitelist.d/99-manual.conf.new" ]] && ok "the hint writes nothing" || bad "whitelist files changed"
grep -q '_update_session_whitelist_hint$' <(awk '/COMMITTED\)/{f=1} f' "$UPD") && ok "hint is called on the COMMITTED path" || bad "hint not wired into COMMITTED"

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
