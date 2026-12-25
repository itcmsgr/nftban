#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - Commands that end the whole protection ask first
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="protection_end_confirm_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="Owner decision 2026-12-24. nftban nftables stop, nftables disable and disable all say that the protection ends and ask; without a terminal they refuse and change nothing unless --yes is given. The start, restart, reload and enable verbs ask nothing. The library function that packages use asks nothing. Recorded systemctl, no firewall change."
#
# meta:inventory.files="cli/lib/nftban/lib/cmd_common.sh,cli/lib/nftban/cli/cmd_nftables.sh,cli/lib/nftban/cli/cmd_system.sh"
# meta:inventory.binaries="bash,script"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="protection_end_confirm_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="cli"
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
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HBS_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
echo "subject: $REPO"
PASS=0; FAIL=0
eq(){ if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- want '$2', got '$1'"; fi; }
has(){ if [[ "$1" == *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is not in: ${1:0:400}"; fi; }
hasnt(){ if [[ "$1" != *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is in: ${1:0:400}"; fi; }
SB=$(mktemp -d); trap 'rm -rf "${SB:?}"' EXIT

cp -r "$LIB" "$SB/lib"; sed -i -E 's/"?\$\{?EUID\}?"? -ne 0/1 -eq 0/' "$SB/lib/cli/cmd_nftables.sh" "$SB/lib/cli/cmd_system.sh"
mkdir -p "$SB/etc/conf.d"; REC="$SB/rec"
cat > "$SB/run.sh" <<'EOF'
source "$NFTBAN_LIB_DIR/lib/cmd_common.sh"; m="$1"; e="$2"; shift 2
source "$NFTBAN_LIB_DIR/cli/cmd_$m.sh" >/dev/null 2>&1
rec(){ local IFS=" "; echo "$*" >> "$REC"; }
# A question to systemd (is-enabled, show) changes nothing and is not recorded.
systemctl(){ case "$1" in is-enabled|show) return 0 ;; esac; rec systemctl "$@"; }
nftban_disable_all(){ rec nftban_disable_all "$@"; }
for f in start restart reload enable; do eval "_nftban_nftables_cmd_$f(){ rec cmd_$f; }"; done
IFS=$(printf '\n\t'); "$e" "$@"
EOF
go(){ : > "$REC"; O=$(NFTBAN_LIB_DIR="$SB/lib" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_NO_BANNER=1 REC="$REC" timeout 60 bash "$SB/run.sh" "$@" 2>&1 </dev/null); RC=$?; D="$(tr '\n' ';' < "$REC")"; }
# tty <answer> <args>: the same with a terminal
tty_go(){ local a="$1" c; shift; : > "$REC"; printf -v c '%q ' bash "$SB/run.sh" "$@"
    O=$(printf '%s\n' "$a" | NFTBAN_LIB_DIR="$SB/lib" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_NO_BANNER=1 REC="$REC" timeout 60 script -qec "$c" /dev/null 2>&1); D="$(tr '\n' ';' < "$REC")"; }
command -v script >/dev/null 2>&1 && T=1 || { T=0; echo "  [NOTE] 'script' is missing: the arms with a terminal are not run"; }
check(){ # <recorded action> <command text> args...
    local act="$1" name="$2"; shift 2
    go "$@"; eq "$D" "" "$name: nothing is done without a terminal"; eq "$((RC != 0))" 1 "$name: not a success"
    has "$O" "ends the protection" "$name: says what ends"; has "$O" "nftban $name --yes" "$name: names the option"
    go "$@" --yes; has "$D" "$act" "$name --yes: done"; has "$O" "ends the protection" "$name --yes: still says it"
    (( T )) || return 0
    tty_go no "$@"; eq "$D" "" "$name: 'no' changes nothing"
    tty_go "" "$@"; eq "$D" "" "$name: Enter changes nothing"
    tty_go yes "$@"; has "$D" "$act" "$name: 'yes' does it"; }
check "systemctl stop nftables" "nftables stop" nftables nftban_cmd_nftables stop
check "systemctl disable nftables" "nftables disable" nftables nftban_cmd_nftables disable
check "nftban_disable_all" "disable all" system nftban_system_disable all
check "nftban_disable_all --flush-rules" "disable all --flush-rules" system nftban_system_disable all --flush-rules
for v in start restart reload enable; do go nftables nftban_cmd_nftables "$v"; eq "$D" "cmd_$v;" "nftables $v asks nothing"; done
hasnt "$(sed -n '/^nftban_disable_all()/,/^}/p' "$LIB/lib/service_control.sh")" "read -r -p" "the library function for packages asks nothing"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
