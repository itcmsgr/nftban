#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 row 1248: `nftban health fix` never removes UFW or any package
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health-fix-never-removes-packages-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="health_fix_never_removes_packages_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="health-fix"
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
# meta:description="UX-HEALTH-FIX-OUTPUT-REMOVED-COUNT-DOUBLE-PASS-PANEL-BANNER part (a), owner decisions 2026-12-20 and 2026-12-29: health fix never uninstalls a package and never stops, disables or removes another firewall or fail2ban. (1) Static: the health-fix files (cmd_health.sh, cmd_health_core.sh, core/nftban_health_fixes.sh) contain no package-removal command. (2) Behaviour: the REAL step [1/9] block is cut from cmd_health_core.sh and run with stub apt-get/dnf/ufw/systemctl/csf/fail2ban-client on PATH that only log, and a stub of the conflict library with its contract: every program is named, no command runs; none and not checked are two texts. (3) The REAL step [5/9] block deletes no nftables table beside another firewall or when that is unknown. NFTBAN_TEST_SUBJECT can point at another copy of cmd_health_core.sh (BEFORE run). Hermetic: stubs only; nothing on the host is called."
# meta:inventory.files="cli/lib/nftban/core/nftban_firewall_conflicts.sh,cli/lib/nftban/cli/cmd_health_core.sh,cli/lib/nftban/cli/cmd_health.sh,cli/lib/nftban/core/nftban_health_fixes.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUBJECT="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/cli/cmd_health_core.sh}"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

echo "=== health fix never removes packages (row 1248) ==="
# (1) static: no package-removal command in the health-fix files (comments ignored)
RM_RE='(apt-get|apt|dnf|yum|zypper)[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*(remove|purge|erase|autoremove)|dpkg[[:space:]]+(-r|-P|--remove|--purge)|rpm[[:space:]]+(-e|--erase)'
hits=""
for f in "$SUBJECT" "$LIB_DIR/cli/cmd_health.sh" "$LIB_DIR/core/nftban_health_fixes.sh"; do
    h=$(grep -nE "$RM_RE" "$f" 2>/dev/null | grep -vE '^[0-9]+:[[:space:]]*#') || true
    [[ -n "$h" ]] && hits+="${f##*/}:$h"$'\n'
done
[[ -z "$hits" ]] && ok "S1 no package-removal command in the health-fix files" \
    || bad "S1 package removal found: $(tr '\n' ' ' <<<"$hits")"

# (2) behaviour: cut the real step [1/9] block (from its echo to the [2/9] echo)
awk '/echo "\[1\/9\]/{f=1} /echo "\[2\/9\]/{exit} f' "$SUBJECT" > "$W/step1.sh"
[[ -s "$W/step1.sh" ]] && ok "B0 step [1/9] block found" || bad "B0 step [1/9] block not found"
mkdir -p "$W/bin"
for t in apt-get ufw csf; do
    printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\nexit 0\n' "$t" "$W" > "$W/bin/$t"
done
printf '#!/bin/sh\necho "systemctl $*" >> "%s/calls"\nexit 0\n' "$W" > "$W/bin/systemctl"
cp "$W/bin/apt-get" "$W/bin/dnf"; cp "$W/bin/csf" "$W/bin/fail2ban-client"
chmod +x "$W/bin/"*
# The block runs inside nftban_health_cmd_fix, so it is wrapped in a function (it uses local).
# The conflict library is a stub with its contract; FW holds the names.
run_step1() {  # $1 = names, "" = none, "missing" = the library cannot be loaded
    : > "$W/calls"
    local body; body="$(cat "$W/step1.sh")"
    ( export PATH="$W/bin:/usr/bin:/bin" FW="$1"
      nftban_fw_guide_load() { [[ "$FW" != missing ]]; }
      nftban_fw_conflict_names() { echo "$FW"; }
      nftban_fw_conflict_summary() { [[ -z "$FW" ]] || echo "Also on this server: $FW"; }
      eval "step1() { local _hf_conflicts=unknown
      $body
      echo \"left=\$_hf_conflicts\"
      }"
      step1 ) 2>&1
}
for n in ufw firewalld csf iptables fail2ban ufw,csf,fail2ban; do
    out=$(run_step1 "$n")
    [[ ! -s "$W/calls" && "$out" == *"Also on this server: $n"* && "$out" == *"NFTBan did not change them."* && "$out" == *"left=$n" && "$out" != *takeover* ]] \
        && ok "B1 $n: named, no command is run" || bad "B1 $n: calls $(tr '\n' ' ' < "$W/calls") out $out"
done
out=$(run_step1 "")
[[ ! -s "$W/calls" && "$out" == *"None is active or starts at boot"* && "$out" == *"left=" ]] && ok "B2 no other firewall: said, no command" || bad "B2: $out"
out=$(run_step1 missing)
[[ ! -s "$W/calls" && "$out" == *"Not checked"* && "$out" == *"left=unknown" ]] && ok "B3 the check is not possible: said, not called clean" || bad "B3: $out"

# (3) step [5/9]: beside another firewall no table is deleted (it can belong to that program)
awk '/echo "\[5\/9\]/{f=1} /echo "\[6\/9\]/{exit} f' "$SUBJECT" > "$W/step5.sh"
step5() { : > "$W/calls"; ( _hf_conflicts="$1"; nftban_cleanup_ghost_tables() { echo cleanup >> "$W/calls"; }; eval "s5() { $(cat "$W/step5.sh")
    }"; s5 ) 2>&1; }
for n in fail2ban ufw unknown; do
    out=$(step5 "$n"); [[ ! -s "$W/calls" && "$out" == *"Skipped"* ]] && ok "T1 $n: no table is deleted" || bad "T1 $n: $out"
done
step5 "" >/dev/null; [[ "$(cat "$W/calls")" == cleanup ]] && ok "T2 no other firewall: the cleanup runs" || bad "T2 no cleanup"

echo "=== health_fix_never_removes_packages: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
