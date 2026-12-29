#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 'nftban enable' beside another firewall, and after the conflict was solved
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="enable_after_conflict_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-29"
# meta:description="v1.242 (owner 2026-12-29). Runs the real nftban_enable_all from a private copy with the root gate opened; the conflict library is a stub with its contract, the installer, nftban, systemctl and nft are stubs that record. C: beside any other firewall or fail2ban enable returns 20, prints the full guidance with every name and the backup, and changes no file and calls no command; one solved of two is still refused. A: AUTHORITY=ABORT and FAILED_AUTHORITY_ABORT need only nftban enable: the installer records the authority while NFTBan is switched off, then the activation with confirmation starts; no --repair is named. S: a RESTORE_* or UNINSTALL_* record is not reset and gets a clear message; an interrupted installation still names --repair. L: a conflict that appears during the steps, a failed installer, a missing library. No unit, firewall or network is touched."
# meta:input="cli/lib/nftban/lib/service_control.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,sed,jq,mktemp,cp,find,sha256sum"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed,jq,mktemp,cp,find,sha256sum"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="enable_after_conflict_v1242_test"
# meta:ta.owner="firewall"
# meta:ta.module="lifecycle"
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
umask 022
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; OUT=""; RC=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1 rc=$RC — $(tr '\n' '|' <<<"$OUT" | tail -c 600) calls=$(tr '\n' '|' < "$T/calls")"; }
command -v jq >/dev/null || { echo "NOT_EXECUTED: jq missing" >&2; exit 2; }
T=$(mktemp -d) || exit 2; trap 'rm -rf -- "$T"' EXIT
cp -r "$SRC" "$T/lib"; mkdir -p "$T/bin"
sed -i -E 's/\[\[ \$EUID -ne 0 \]\]/[[ 1 -eq 0 ]]/' "$T/lib/lib/service_control.sh"
cat > "$T/guide.sh" <<'EOF'
# Stub with the contract of lib/firewall_conflict_guide.sh; the conflicts are the lines of $T/fw.
nftban_fw_conflicts() { cat "$T/fw"; }
nftban_fw_conflict_names() { if [[ -e "$T/blind" ]] && grep -q '^rebuild' "$T/calls"; then return 1; fi; cut -d'|' -f1 "$T/fw" | paste -sd, -; }
nftban_fw_conflict_backup() { echo "BACKUP" >> "$T/calls"; echo "dir|$T/bk"; echo "verified|/etc/x"; }
nftban_fw_conflict_guide() {
    [[ ! -e "$T/guide.fail" ]] || return 1
    echo "GUIDE $1: $(nftban_fw_conflict_names) backup=$(sed -n 's/^dir|//p' "${2:-/dev/null}")"
}
nftban_fw_conflict_summary() { [[ ! -s "$T/fw" ]] || echo "SUMMARY $(nftban_fw_conflict_names)"; }
EOF
cp "$T/guide.sh" "$T/lib/lib/firewall_conflict_guide.sh"
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
[[ "$1" == list-unit-files && -e "$T/units" ]] && { echo "${*: -1} disabled"; exit 0; }
case "$1" in is-active) echo inactive; exit 3 ;; is-enabled) echo disabled; exit 1 ;; show|list-*|status|cat) exit 0 ;; esac
echo "systemctl $*" >> "$T/calls"
EOF
# The installer writes the record like the real one: the authority depends on what is active now.
cat > "$T/bin/installer" <<'EOF'
#!/bin/bash
case "$*" in *--detect-external*) echo '{"verdict":"empty"}'; exit 0 ;; esac
echo "installer $1 $(sed -n 's/^NFTBAN_ENABLED=//p' "$T/etc/conf.d/services.conf" "$T/etc/conf.d/services.conf.local" 2>/dev/null | tail -n 1)" >> "$T/calls"
[[ ! -e "$T/ins.fail" ]] || exit 1
printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=UPDATE\n' > "$T/data/install_state"
[[ ! -e "$T/late" ]] || cp "$T/late" "$T/fw"
EOF
printf '#!/bin/bash\n[[ "$*" == "firewall rebuild --confirm" ]] || exit 0\necho "rebuild --confirm" >> "$T/calls"\n[[ -e "$T/rebuild.ok" ]] || exit 1\necho "Keep it: nftban firewall confirm A1"\n' > "$T/bin/nftban"
printf '#!/bin/bash\necho "$(basename "$0") $*" >> "$T/calls"\n' | tee "$T/bin/ufw" "$T/bin/csf" "$T/bin/fail2ban-client" "$T/bin/firewall-cmd" >/dev/null
printf '#!/bin/bash\nexit 0\n' | tee "$T/bin/nft" "$T/bin/iptables" "$T/bin/ip6tables" "$T/bin/iptables-save" "$T/bin/ip6tables-save" "$T/bin/logger" "$T/bin/systemd-run" >/dev/null
printf '#!/bin/bash\nexit 1\n' | tee "$T/bin/dpkg-query" "$T/bin/rpm" >/dev/null
chmod 755 "$T"/bin/*
# state <INSTALL_STATE> <AUTHORITY> <NFTBAN_ENABLED> [conflict line]...
state() {
    rm -rf "${T:?}/etc" "${T:?}/data" "$T/late" "$T/ins.fail" "$T/guide.fail"; mkdir -p "$T/etc/conf.d" "$T/etc/generated" "$T/data/state"; : > "$T/calls"; : > "$T/fw"
    printf 'INSTALL_STATE=%s\nAUTHORITY=%s\n' "$1" "$2" > "$T/data/install_state"
    printf 'NFTBAN_ENABLED="%s"\n' "$3" > "$T/etc/conf.d/services.conf"; shift 3
    [[ $# -eq 0 ]] || printf '%s\n' "$@" > "$T/fw"
}
sums() { ( cd "$T" && find etc data -type f -exec sha256sum {} + | sort ); }
enable() {
    BEFORE="$(sums)"
    OUT="$(env -i PATH="$T/bin:/usr/bin:/bin" T="$T" HOME="$T" LC_ALL="${L:-C}" NFTBAN_INSTALLER_BIN="$T/bin/installer" NFTBAN_LIB_DIR="$T/lib" \
        NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_DATA_DIR="$T/data" NFTBAN_STATE_DIR="$T/data" NFTBAN_RUN_DIR="$T/run" timeout 90 bash -c '
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/lib/service_control.sh" || exit 99
        nftban_refuse_under_bypass() { return 0; }
        cc_record_applied_baseline() { return 0; }
        nftban_enable_all' 2>&1 </dev/null)"; RC=$?
}
says() { [[ "$OUT" == *"$1"* ]]; }
unchanged() { [[ "$(sums)" == "$BEFORE" ]]; }
called() { grep -qxF -- "$1" "$T/calls"; }
quiet() { ! grep -qv '^BACKUP$' "$T/calls"; }   # only the backup was made

echo "=== C. beside another firewall or fail2ban ==="
for l in "ufw|running+boot|ufw" "firewalld|running|firewalld" "csf|running+boot|csf,lfd" "iptables|boot|iptables" "ip6tables|running|ip6tables" "netfilter-persistent|boot|netfilter-persistent" "fail2ban|running+boot|fail2ban" "fail2ban|boot|fail2ban"; do
    state COMMITTED ABORT false "$l"; enable
    if [[ $RC -eq 20 ]] && unchanged && quiet && says "GUIDE enable: ${l%%|*} backup=$T/bk" && ! says "--repair"; then ok "C1 $l: 20, guidance, nothing changed"; else no "C1 $l"; fi
done
for L in C C.UTF-8 en_US.UTF-8 el_GR.UTF-8 zh_CN.UTF-8; do
    [[ "$L" == C ]] || grep -qix "${L//-/}" < <(locale -a 2>/dev/null | tr -d -) || { echo "  [SKIP] C2 $L is not installed"; continue; }
    state COMMITTED ABORT false "ufw|running+boot|ufw" "fail2ban|running+boot|fail2ban"; enable; a=$RC; says "GUIDE enable: ufw,fail2ban" || a=x
    echo "fail2ban|boot|fail2ban" > "$T/fw"; enable; b=$RC; says "GUIDE enable: fail2ban " || b=x
    : > "$T/fw"; enable
    if [[ "$a $b" == "20 20" ]] && called "rebuild --confirm"; then ok "C2 $L: both named, one solved is still refused, both solved goes on"; else no "C2 $L ($a $b)"; fi
done
unset L
state COMMITTED UPDATE true "fail2ban|running|fail2ban"; enable
if [[ $RC -eq 20 ]] && unchanged && quiet; then ok "C3 an NFTBan that is switched on: refused, nothing changed"; else no "C3 switched on"; fi
state COMMITTED ABORT false "ufw|running|ufw" "csf|boot|csf,lfd"; touch "$T/guide.fail"; enable
if [[ $RC -eq 20 ]] && unchanged && says "ufw,csf" && says "Nothing was changed" && says "nftban health conflicts"; then ok "C4 the guidance cannot be printed: the names and the reason are"; else no "C4 guidance fails"; fi

echo "=== A. the conflict is solved: one command ==="
for s in "COMMITTED ABORT" "FAILED_AUTHORITY_ABORT ABORT" "DEGRADED ABORT"; do for sw in false true; do
    state "${s% *}" "${s#* }" "$sw"; enable
    if [[ "$(grep -E '^(installer|rebuild)' "$T/calls")" == $'installer --mode=install "false"\nrebuild --confirm' ]] && ! says "--repair" && ! says "nftban-installer" && says "Recorded"; then
        ok "A1 $s, switch $sw: recorded while switched off, then the activation with confirmation"; else no "A1 $s, switch $sw"; fi
done; done
state COMMITTED UPDATE false; enable
if called "rebuild --confirm" && ! grep -q '^installer' "$T/calls"; then ok "A2 a granted authority is not recorded again"; else no "A2 granted"; fi

# A missed maintenance run starts at once with its timer, and its 'firewall reload' loads the rules: the
# rebuild was refused, or rolled back to those rules. The timer starts only after the rebuild and its rollback.
before_rebuild() { sed '/^rebuild --confirm$/,$d' "$T/calls" | grep -E '^systemctl (enable|start) '; }
after_rebuild() { sed '1,/^rebuild --confirm$/d' "$T/calls" | grep -E '^systemctl (enable|start) '; }
touch "$T/units" "$T/rebuild.ok"; state COMMITTED UPDATE false; enable
if [[ "$(before_rebuild)" == *"start nftband.service"* && "$(before_rebuild)" == *"start nftban-health.timer"* && "$(before_rebuild)" != *maintenance* && "$(after_rebuild)" == *"start nftban-maintenance.timer"* ]]; then ok "A3 the maintenance timer starts only after the rebuild"; else no "A3 maintenance timer"; fi
NC="not checked at the end whether another firewall or fail2ban runs"
says "$NC" && no "A5 checked: no warning" || ok "A5 checked at the end: no warning"
touch "$T/blind"; state COMMITTED UPDATE false; enable; rm -f "$T/blind"
says "WARNING: $NC" && ok "A5 the check at the end cannot run: said, not taken as 'no conflict'" || no "A5 not checked at the end"
rm -f "$T/rebuild.ok"; state COMMITTED UPDATE false; enable
if [[ $RC -eq 1 ]] && called "rebuild --confirm" && ! grep -qE 'start nftban-maintenance' "$T/calls" && [[ "$OUT" == *"wait until it has ended, then run again: nftban enable"* ]]; then ok "A4 the rebuild is refused: the maintenance timer was never started, the text says what to do"; else no "A4 maintenance timer after a refusal"; fi
rm -f "$T/units"

echo "=== S. other states ==="
for s in RESTORE_EXECUTED RESTORE_DEGRADED RESTORE_FAILED_VERIFICATION UNINSTALL_COMPLETE; do
    state "$s" ABORT false; enable
    if [[ $RC -eq 1 ]] && unchanged && [[ ! -s "$T/calls" ]] && says "INSTALL_STATE=$s" && says "does not reset this record" && says "Nothing was changed" && ! says "--repair" && { [[ $s == UNINSTALL_* ]] || says "After it, when no other firewall is active, as root: nftban enable"; } && ! says "No command is verified"; then ok "S1 $s: not reset, clear message"; else no "S1 $s"; fi
done
for s in RESTORE_REFUSED RESTORE_INTENT_REQUIRED RESTORE_FAILED_EXECUTION; do for sw in true false; do
    state "$s" FRESH "$sw"; enable; a=1; says "so after it: nftban enable" && a=0
    if [[ $RC -eq 1 ]] && unchanged && [[ ! -s "$T/calls" ]] && says "INSTALL_STATE=$s" && says "Nothing was changed" && says "nftban-installer --repair" && [[ "$a" == "$([[ $sw == true ]]; echo $((1 - $?)))" ]]; then ok "S3 $s, switch $sw: nothing changed, the verified way back is named"; else no "S3 $s, switch $sw"; fi
done; done
for s in FAILED_REBUILD SWITCH_COMPLETE; do
    state "$s" FRESH false; enable
    if [[ $RC -eq 1 ]] && unchanged && [[ ! -s "$T/calls" ]] && says "nftban-installer --repair"; then ok "S2 $s: the interrupted installation still names --repair"; else no "S2 $s"; fi
done

echo "=== R. the last line of a rebuild (the real lines of cmd_firewall.sh) ==="
state COMMITTED UPDATE true
{ echo 'r() { local post_status="$1" _final_case="$1" quiet="$2" _rebuild_whitelist_converged="$3" _rebuild_failed_modules=""'
  sed -n '/^    local _final_word=/,/WARNING: ${_final_other}"$/p' "$T/lib/cli/cmd_firewall.sh"; echo '    esac; }'; } > "$T/last.sh"
last() { OUT="$(env -i PATH="$T/bin:/usr/bin:/bin" T="$T" NFTBAN_LIB_DIR="$T/lib" bash -c 'source "$NFTBAN_LIB_DIR/core/nftban_output.sh"; set +eu; source "$T/last.sh"; r "$@"' _ "$@" 2>&1)"; RC=$?; }
echo "fail2ban|running|fail2ban" > "$T/fw"
for a in "protected false true" "idle false true" "protected false deferred"; do
    # shellcheck disable=SC2086  # three words
    last $a
    if says "Final status: RULES LOADED, NOT ALONE" && says "WARNING: SUMMARY fail2ban" && ! says PROTECTED && ! says "all checks passed"; then ok "R1 beside fail2ban ($a): no PROTECTED, the conflict is named"; else no "R1 $a"; fi
done
last protected true true; if [[ -z "$OUT" ]]; then ok "R2 --quiet prints nothing"; else no "R2 quiet"; fi
: > "$T/fw"; last protected false true
if [[ "$OUT" == "Final status: PROTECTED (all checks passed)" ]]; then ok "R3 no conflict: as before"; else no "R3 no conflict"; fi

echo "=== L. late and failed steps ==="
state COMMITTED ABORT false; echo "firewalld|running|firewalld" > "$T/late"; enable
if [[ $RC -eq 20 ]] && says "GUIDE enable: firewalld" && ! called "rebuild --confirm" && ! grep -q '^systemctl' "$T/calls"; then ok "L1 a firewall that starts during the steps stops the activation"; else no "L1 late conflict"; fi
state FAILED_AUTHORITY_ABORT ABORT true; touch "$T/ins.fail"; enable
if [[ $RC -eq 1 ]] && says "NFTBan was not activated" && says "installer.log" && ! called "rebuild --confirm" && [[ ! -e "$T/etc/conf.d/services.conf.local" ]] && grep -qx 'NFTBAN_ENABLED="true"' "$T/etc/conf.d/services.conf"; then ok "L2 the installer fails: not activated, the switch is as before"; else no "L2 installer fails"; fi
# A failed enable puts the stored choice back as it was: also when it was on, and byte for byte.
LOC="$T/etc/conf.d/services.conf.local"
for how in rebuild late; do for sw in true false; do for f in with without; do
    if [[ $how == rebuild ]]; then state COMMITTED UPDATE "$sw"; else state COMMITTED ABORT "$sw"; echo "firewalld|running|firewalld" > "$T/late"; fi
    if [[ $f == with ]]; then printf '# mine\nNFTBAN_ENABLED="%s"\nX=1' "$sw" > "$LOC"; a="$(sha256sum < "$LOC")"; else a=absent; fi
    enable; b=absent; [[ ! -e "$LOC" ]] || b="$(sha256sum < "$LOC")"
    if [[ $RC -ne 0 && "$a" == "$b" ]] && { [[ $how == late ]] || called "rebuild --confirm"; }; then ok "L4 $how fails, switch $sw, $f a local file: the stored choice is as before"; else no "L4 $how, $sw, $f local file"; fi
done; done; done
state COMMITTED ABORT false; rm "$T/lib/lib/firewall_conflict_guide.sh"; enable
if [[ $RC -eq 1 ]] && unchanged && [[ ! -s "$T/calls" ]] && says "could not be run"; then ok "L3 no check, no activation"; else no "L3 library missing"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
