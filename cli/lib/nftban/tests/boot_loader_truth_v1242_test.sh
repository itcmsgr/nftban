#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: status and enable say what loads the rules at boot
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="boot_loader_truth_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="boot_loader_truth_v1242_test"
# meta:ta.owner="firewall"
# meta:ta.module="firewall"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="180"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="STATUS-BOOT-TEXT. An enabled nftband.service has Wants=nftables.service, so a disabled nftables.service still starts at boot and loads the NFTBan rules. The status facts, nftban enable and the nftables disable question say so; a masked nftables.service or a disabled nftband.service is reported as not loaded, and no answer from systemd is UNKNOWN. Real library code with a stub systemctl; also checks that the shipped unit file has the dependency."
# meta:inventory.files="cli/lib/nftban/lib/service_control.sh,cli/lib/nftban/lib/lifecycle_facts.sh,cli/lib/nftban/cli/cmd_nftables.sh,install/systemd/nftband.service"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
is()  { [[ "$2" == "$3" ]] && ok "$1: $2" || bad "$1: want '$3', got '$2'"; }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
mkdir -p "$W/etc/forward.d" "$W/data/state" "$W/data/botguard" "$W/state" "$W/log" "$W/cache" "$W/stubs"
cat > "$W/stubs/systemctl" <<'EOF'
#!/bin/sh
case "$1 $2" in
  "is-enabled nftables.service") [ -s "$HOME/nft" ] || exit 1; cat "$HOME/nft" ;;
  "is-enabled nftband.service") [ -s "$HOME/nftband" ] || exit 1; cat "$HOME/nftband" ;;
  "is-enabled "*) echo enabled ;;
  "is-active "*) echo active ;;
  "show nftband.service") printf 'Requires=system.slice sysinit.target\nWants=%s\n' "$(cat "$HOME/wants")" ;;
esac
exit 0
EOF
printf '#!/bin/sh\nprintf "table ip nftban\\ntable ip6 nftban\\n"\n' > "$W/stubs/nft"; chmod 755 "$W/stubs/"*
echo 'NFTBAN_ENABLED="true"' > "$W/etc/nftban.conf"
printf 'include "/etc/nftban/generated/nftban-boot.nft"\n' > "$W/distro.conf"
box() {
    env -i HOME="$W" PATH="$W/stubs:$PATH" LC_ALL="${LC_ALL:-C}" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/state" \
        NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_NO_BANNER=1 NFTBAN_VERSION=1.242.0 timeout 90 bash -c "$1" 2>/dev/null </dev/null || true
}
# Args: nftables.service state, nftband.service state, units nftband wants. Sets F (facts), J (json) and E (the text of enable).
facts() {
    echo "$1" > "$W/nft"; echo "$2" > "$W/nftband"; echo "$3" > "$W/wants"; [[ -n "$1" ]] || : > "$W/nft"
    F="$(box 'source "$NFTBAN_LIB_DIR/lib/lifecycle_facts.sh"; set +e +u; trap - ERR
        nftban_lifecycle_collect; nftban_lifecycle_render' | grep -E 'On reboot|not loaded at boot|started at boot')"
    J="$(box 'source "$NFTBAN_LIB_DIR/lib/lifecycle_facts.sh"; set +e +u; trap - ERR; nftban_lifecycle_collect; nftban_lifecycle_json' | jq -r '.on_reboot.nftables_started_by' 2>&1)"
    # The block of nftban_enable_all that restores the daemon and speaks about the boot.
    E="$(box 'source "$NFTBAN_LIB_DIR/lib/service_control.sh"; set +e +u; trap - ERR; _nftban_restore_unit() { :; }
        eval "blk() { $(declare -f nftban_enable_all | sed -n "/svc_daemon=/,/nftban-rebuild-recovery.path/p")"$'"'\n'"'"}"; blk')"
}
DIV="the projection is not loaded at boot"
facts enabled enabled "nftables.service network.target"
is "A1 enabled itself" "$J" nftables.service
[[ "$F" != *"$DIV"* && "$E" == *"nftables.service enabled: it loads"* ]] && ok "A2 texts" || bad "A2 $F / $E"
facts disabled enabled "network.target nftables.service"
is "B1 disabled, nftband starts it" "$J" nftband.service
[[ "$F" == *"nftables.service disabled (started by nftband.service)"* && "$F" != *"$DIV"* ]] && ok "B2 status text: $F" || bad "B2 $F"
[[ "$E" == *"NFTBan rules load at boot"* && "$E" != *"will NOT load"* ]] && ok "B3 enable text: $E" || bad "B3 $E"
facts masked enabled "nftables.service"
is "C1 masked" "$J" none
[[ "$F" == *"$DIV"* && "$E" == *"will NOT load at boot"* ]] && ok "C2 texts" || bad "C2 $F / $E"
facts disabled disabled "nftables.service"
is "D1 both disabled" "$J" none
[[ "$F" == *"$DIV"* && "$E" == *"will NOT load at boot"* ]] && ok "D2 texts" || bad "D2 $F / $E"
facts disabled enabled "network.target"
is "E1 nftband does not want it" "$J" none
facts "" enabled "nftables.service"
is "F1 no answer from systemd" "$J" unknown
[[ "$F" != *"$DIV"* && "$F" == *UNKNOWN* && "$E" == *UNKNOWN* && "$E" != *"will NOT load"* ]] && ok "F2 texts are UNKNOWN" || bad "F2 $F / $E"
# The question of 'nftban nftables disable': the answer after the disable, although it is enabled now.
echo enabled > "$W/nft"; echo enabled > "$W/nftband"; echo nftables.service > "$W/wants"
o="$(box 'source "$NFTBAN_LIB_DIR/lib/service_control.sh"; set +e +u; trap - ERR; nftban_rules_boot_loader disabled')"
is "G1 after 'nftables disable'" "$o" nftband.service
grep -q 'nftban_rules_boot_loader disabled' "$LIB/cli/cmd_nftables.sh" && ok "G2 the question uses it" || bad "G2 the question does not use it"
U="$LIB/../../../install/systemd/nftband.service"
if [[ -r "$U" ]]; then grep -qE '^Wants=.*nftables\.service' "$U" && ok "H1 the shipped nftband.service wants nftables.service" || bad "H1 no Wants=nftables.service"; fi

echo "=== boot_loader_truth_v1242_test: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
