#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 A load that is refused for its number of entries says so: the number, the limit, that the old rules stay, and what helps; it does not advise a rebuild or a repair that is refused again
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="too_many_entries_text_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-27"
# meta:description="v1.242. A load that is refused for its number of entries says so: the number, the limit, that the old rules stay, and what helps; it does not advise a rebuild or a repair that is refused again. Every other failure keeps its text Hermetic: temp tree and stubs; no service, no firewall change."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,sed"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="too_many_entries_text_v1242_test"
# meta:ta.owner="security"
# meta:ta.module="firewall"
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
R="${NFTBAN_TEST_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
L="$R/cli/lib/nftban"
W="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$W"' EXIT
P=0; F=0
ok(){ P=$((P+1)); echo "  [PASS] $1"; }
no(){ F=$((F+1)); echo "  [FAIL] $1"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (got '$2', want '$3')"; fi; }
has(){ if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (no '$3' in: ${2:0:300})"; fi; }
# fn FILE NAME: the text of one top-level function
fn(){ sed -n "/^$2() *[{(]/,/^[})]/p" "$1"; }
mkdir -p "$W/bin"
printf '#!/bin/sh\necho "$*" >> "%s/journal"\n' "$W" > "$W/bin/logger"; chmod 755 "$W/bin/logger"
export PATH="$W/bin:$PATH"

CF="$L/cli/cmd_firewall.sh"; UM="$L/cli/cmd_update_methods.sh"
MSG='refused before any change: ruleset content exceeds the supported transaction size: 412345 entries, limit 300000 (existing ruleset untouched)'
grep -qF '"%w: %d entries, limit %d", ErrOversized, total' "$R/internal/ruleset/content.go" && ok "nftban-core writes the form that is read here" || no "nftban-core writes another form"

echo "== 1. reload and rebuild"
FN="$(fn "$CF" _fw_too_many_entries); $(fn "$CF" _fw_reload_next)"
say(){ mkdir -p "$W/$1"; [[ "$1" != deb ]] || { printf '#!/bin/sh\n' > "$W/deb/dpkg"; chmod 755 "$W/deb/dpkg"; }
    PATH="$W/$1" "$BASH" -c "set -Eeuo pipefail; IFS=$'\n\t'; $FN; _fw_too_many_entries '$2'; echo NEXT; _fw_reload_next" 2>&1; }
o="$(say deb "$MSG")"
has "the number and the limit" "$o" "412345, the limit is 300000"
has "the old rules stay" "$o" "The old rules stay active"
has "no restart first" "$o" "Do not restart the server first"
has "fewer countries or feeds" "$o" "then: nftban firewall rebuild"
has "Debian: the package step" "$o" "NFTBAN_RULESET_MAX_ELEMENTS=<number above 412345> dpkg --configure -a"
has "it counts once" "$o" "counts for this one command"
[[ "$o" == *repair\ * || "$o" == *--repair* ]] && no "names a repair that is refused again" || ok "names no repair command"
is "reload does not advise a rebuild that is refused as well" "$(sed '1,/^NEXT$/d' <<<"$o")" ""
has "RPM: install the same package again" "$(say rpm "$MSG")" "NFTBAN_RULESET_MAX_ELEMENTS=<number above 412345> dnf reinstall"
for m in "refused before any change: 412345 elements need ~1500 MB free memory, 900 MB available" "nftban-core not found" ""; do
    is "another refusal ($m): only the present advice" "$(say deb "$m")" "NEXT
Try: nftban firewall rebuild"
done
is "the text is printed where the load is refused" "$(grep -c '_fw_too_many_entries "\$(tail -1 "\$err"' "$CF")" 1
is "no reload branch has the old advice after a refused load" "$(grep -A2 'reload did not apply' "$CF" | grep -c 'Try: nftban firewall rebuild')" 0

echo "== 2. update with an RPM"
U="$(fn "$UM" _update_too_many_entries); $(fn "$L/core/nftban_output.sh" nftban_install_state_field)"
mkdir -p "$W/d/state"
WHY='nftban firewall rebuild refused (exit 1): too many entries for one load: 412345, the limit is 300000'
upd(){ printf 'INSTALL_STATE=%s\nFAILURE_REASON=%s\n' "$1" "$2" > "$W/d/state/install_state"
    NFTBAN_DATA_DIR="$W/d" bash -c "set -Eeuo pipefail; _update_log(){ echo \"\$*\"; }; $U; if _update_too_many_entries; then echo TOLD; else echo OLD; fi" 2>&1; }
o="$(upd FAILED_REBUILD "$WHY")"
has "the reason is shown" "$o" "412345, the limit is 300000"
has "the next step is the package" "$o" "dnf reinstall"
has "the branch of update is taken" "$o" "TOLD"
is "another reason: the present text" "$(upd FAILED_REBUILD "nftban firewall rebuild produced no usable result contract (exit 1)")" OLD
is "a finished installation: the present text" "$(upd COMMITTED "$WHY")" OLD
rm -f "$W/d/state/install_state"; is "no record: the present text" "$(NFTBAN_DATA_DIR="$W/d" bash -c "set -Eeuo pipefail; _update_log(){ :; }; $U; if _update_too_many_entries; then echo TOLD; else echo OLD; fi" 2>&1)" OLD
# the condition of update itself, with each way to update
C="$(sed -n 's/^ *elif \(.*_update_too_many_entries\); then$/\1/p' "$L/cli/cmd_update.sh")"
is "update asks it once, before the general text" "$(grep -c . <<<"$C") $(grep -A3 'elif .*_update_too_many_entries; then' "$L/cli/cmd_update.sh" | grep -c 'else')" "1 1"
for w in "github rpm TOLD" "github deb OLD" "git source OLD" "git rpm OLD" "local rpm OLD"; do
    read -r s i want <<<"$w"
    is "update from $s, installed as $i: $want" "$(bash -c 'set -Eeuo pipefail; _update_too_many_entries(){ :; }; source="$2"; install_type="$3"; if eval "$1"; then echo TOLD; else echo OLD; fi' _ "$C" "$s" "$i")" "$want"
done

echo
echo "RESULT: $P passed, $F failed"
[[ "$F" -eq 0 ]]
