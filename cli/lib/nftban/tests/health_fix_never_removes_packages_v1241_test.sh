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
# meta:description="UX-HEALTH-FIX-OUTPUT-REMOVED-COUNT-DOUBLE-PASS-PANEL-BANNER part (a), owner decision 2026-12-20: health fix must never uninstall UFW or any third-party package; it reports the conflict, states the impact and names the explicit takeover (nftban health conflicts --fix, which backs up first and asks). Up to v1.240 step [1/9] of `health fix all` ran `apt-get remove -y ufw` on every Debian/Ubuntu host. (1) Static: the health-fix files (cmd_health.sh, cmd_health_core.sh, core/nftban_health_fixes.sh) contain no package-removal command. (2) Behaviour: the REAL step [1/9] block is cut from cmd_health_core.sh and run with stub apt-get/ufw/systemctl/csf on PATH (they only log their arguments): active UFW -> no apt-get call, the warning and the takeover command are printed; inactive UFW -> 'not active: no conflict', no apt-get call. NFTBAN_TEST_SUBJECT can point at another copy of cmd_health_core.sh (BEFORE run). Hermetic: stubs only; nothing on the host is called. Also (owner 2026-12-20, row 1248 CSF): step [1/9] runs no CSF/LFD disable of its own; with a CSF marker it reports the state via _nftban_csf_activity and prints the existing reversible takeover (with --panel-auto-takeover when nftban_detect_panel names a panel); firewalld and fail2ban are still disabled as before."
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
# systemctl: is-active ufw answers from UFW_ACTIVE; everything else is logged and succeeds
cat > "$W/bin/systemctl" <<EOF
#!/bin/sh
echo "systemctl \$*" >> "$W/calls"
case "\$*" in *is-active*ufw*) [ "\${UFW_ACTIVE:-0}" = 1 ] && exit 0; exit 3 ;; esac
exit 0
EOF
chmod +x "$W/bin/"*
# The block runs inside nftban_health_cmd_fix, so it is wrapped in a function (it uses `local`).
# CSF_STATE / PANEL answer the two existing readers (_nftban_csf_activity, nftban_detect_panel).
run_step1() {  # $1 = UFW_ACTIVE (0|1) [$2 = PATH, default: stub bin + system] [$3 CSF_STATE] [$4 PANEL]
    : > "$W/calls"
    local body; body="$(cat "$W/step1.sh")"   # read before PATH is narrowed
    ( export PATH="${2:-$W/bin:/usr/bin:/bin}" UFW_ACTIVE="$1"
      _csf_s="${3:-active}" _csf_p="${4:-none}"
      _nftban_csf_activity() { echo "$_csf_s"; }
      nftban_detect_panel() { echo "$_csf_p"; }
      # dnf must not be found, so the Debian branch runs (unless $2 provides it)
      hash -r
      eval "step1() { $body
      }"
      step1 ) 2>&1
}
out=$(run_step1 1)
if grep -q '^apt-get ' "$W/calls"; then bad "B1 active UFW: apt-get was called ($(grep '^apt-get' "$W/calls"))"
else ok "B1 active UFW: no apt-get call"; fi
[[ "$out" == *"UFW is active"* && "$out" == *"nftban health conflicts --fix"* ]] \
    && ok "B2 active UFW: impact and the takeover command are printed" || bad "B2 no conflict report: $out"
out=$(run_step1 0)
if grep -q '^apt-get ' "$W/calls"; then bad "B3 inactive UFW: apt-get was called"
else ok "B3 inactive UFW: no apt-get call"; fi
[[ "$out" == *"not active: no conflict"* ]] && ok "B4 inactive UFW: reported as no conflict" \
    || bad "B4 inactive UFW not reported: $out"

# (3) v1.241 row 1248 CSF (owner 2026-12-20): no own CSF/LFD disable; report + existing takeover
csf_untouched() { ! grep -qE '^csf ' "$W/calls" && ! grep -qE '^systemctl .*(csf|lfd)' "$W/calls"; }
out=$(run_step1 0 "" active directadmin)
csf_untouched && ok "C1 CSF active (DirectAdmin): no csf call, no systemctl stop/disable of csf/lfd" \
    || bad "C1 CSF touched: $(grep -E '^csf |csf|lfd' "$W/calls" | tr '\n' ' ')"
[[ "$out" == *"CSF is active"* && "$out" == *"nftban firewall takeover --panel-auto-takeover   (control panel: directadmin)"* \
   && "$out" == *"undo by hand, see the RESTORE file"* && "$out" != *"firewall restore csf"* ]] && ok "C2 panel host: CSF active reported, takeover --panel-auto-takeover and undo printed" \
    || bad "C2 panel host output: $out"
out=$(run_step1 0 "" active none)
csf_untouched && grep -qE '^    nftban firewall takeover$' <<<"$out" \
    && ok "C3 no panel: no CSF change, plain takeover printed" || bad "C3: $out"
out=$(run_step1 0 "" not-active none)
csf_untouched && [[ "$out" == *"CSF is installed but not active"* && "$out" != *"firewall takeover"* ]] \
    && ok "C4 CSF installed, not active: no change, no takeover hint" || bad "C4: $out"
# (4) firewalld (dnf hosts) and fail2ban are still disabled as before
mkdir -p "$W/bin2"; cp "$W/bin/systemctl" "$W/bin/csf" "$W/bin2/"
printf '#!/bin/sh\nexit 0\n' > "$W/bin2/dnf"; chmod +x "$W/bin2/dnf"
out=$(run_step1 0 "$W/bin2" not-active none)
grep -q '^systemctl disable --now firewalld$' "$W/calls" && grep -q '^systemctl disable --now fail2ban$' "$W/calls" \
    && ok "F1 dnf host: firewalld and fail2ban still disabled (unchanged)" || bad "F1 calls: $(tr '\n' ' ' < "$W/calls")"

echo "=== health_fix_never_removes_packages: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
