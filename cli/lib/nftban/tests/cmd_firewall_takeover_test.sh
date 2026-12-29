#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: firewall takeover only explains and refuses
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="cmd_firewall_takeover_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-05-16"
# meta:description="v1.242 (owner 2026-12-28): nftban firewall takeover prints the manual way and ends with 1 for every option, and never starts the installer or another command; its help ends with 0; nftban update --panel-auto-takeover updates as without the option, in every position, sets no variable and says that it has no effect; the registry offers no takeover option. Hermetic."
# meta:input="None (self-contained sandbox)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,awk"
# meta:inventory.files=""
# meta:inventory.binaries="bash,awk,python3"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_INSTALLER_BIN"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="cmd_firewall_takeover_test"
# meta:ta.owner="firewall"
# meta:ta.module="firewall-takeover"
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
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIB="$REPO/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1: $2"; }
W=$(mktemp -d) || exit 2; trap 'rm -rf -- "$W"' EXIT
export W; printf '#!/bin/bash\necho "installer $*" >> "$W/calls"\n' > "$W/installer"; chmod 755 "$W/installer"

echo "=== T. nftban firewall takeover ==="
fn="$(awk '/^firewall_takeover\(\)/,/^}$/' "$LIB/cli/cmd_firewall.sh")"
[[ -n "$fn" ]] || { echo "NOT_EXECUTED: firewall_takeover not found" >&2; exit 2; }
for a in "" --panel-auto-takeover --dry-run "--panel-auto-takeover --dry-run" --bogus; do
    : > "$W/calls"; rc=0
    out="$(NFTBAN_TAKEOVER=1 NFTBAN_INSTALLER_BIN="$W/installer" bash -c 'eval "$1"; shift; firewall_takeover "$@"' _ "$fn" $a 2>&1)" || rc=$?
    [[ $rc -eq 1 && ! -s "$W/calls" && "$out" == *"NFTBan does not take over from another firewall any more."* && "$out" == *"Nothing was changed."* ]] \
        && ok "T1 '${a:-no option}': refused, installer not started" || no "T1 '${a:-no option}'" "rc=$rc $out"
done
rc=0; out="$(bash -c 'eval "$1"; firewall_takeover --help' _ "$fn" 2>/dev/null)" || rc=$?
[[ $rc -eq 0 && "$out" == "Usage: nftban firewall takeover"* && "$out" == *"resolve the conflict manually"* && "$out" != *"TAKEOVER=1"* ]] && ok "T2 help" || no "T2 help" "rc=$rc $out"

echo "=== U. nftban update --panel-auto-takeover ==="
up="$(awk '/^nftban_cmd_update\(\)/{c=1} c{print} c&&/^    case "\$cmd" in/{print "        *) echo \"cmd=$cmd rest=$* env=${NFTBAN_PANEL_AUTO_TAKEOVER:-unset}\"; return 0 ;;"; print "    esac"; print "}"; exit}' "$LIB/cli/cmd_update.sh")"
for a in "--panel-auto-takeover" "check --panel-auto-takeover" "--panel-auto-takeover check"; do
    want="cmd= rest= env=unset"; [[ "$a" == *check* ]] && want="cmd=check rest= env=unset"
    out="$(env -u NFTBAN_PANEL_AUTO_TAKEOVER bash -c 'eval "$1"; shift; nftban_cmd_update "$@"' _ "$up" $a 2>"$W/err")"
    [[ "$out" == "$want" && "$(cat "$W/err")" == *"has no effect any more"* ]] && ok "U1 'update $a': taken out, named" || no "U1 'update $a'" "$out / $(cat "$W/err")"
done

echo "=== R. registry ==="
if command -v python3 >/dev/null && python3 -c 'import yaml' 2>/dev/null; then
    out="$(python3 -c 'import sys,yaml
d=yaml.safe_load(open(sys.argv[1]))
t=d["firewall"]["subcommands"]["takeover"]
print(t["mutates"], "options" in t, "No effect" in d["update"]["options"]["--panel-auto-takeover"]["description"])' "$REPO/commands.registry.yml" 2>&1)"
    [[ "$out" == "False False True" ]] && ok "R1 no takeover option is offered" || no "R1 registry" "$out"
else echo "  [SKIP] R1 python3 yaml is missing"; fi

echo "Results: PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
