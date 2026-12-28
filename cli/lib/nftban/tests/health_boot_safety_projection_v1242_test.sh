#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: boot safety checks the rules file that is loaded at boot
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_boot_safety_projection_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="health_boot_safety_projection_v1242_test"
# meta:ta.owner="health"
# meta:ta.module="health"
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
# meta:description="BUG-HEALTH-BOOT-SAFETY-READS-OLD-RULES-FILE. The boot safety check and the support bundle read /etc/nftban/nftables.conf; since v1.229.13 the distro nftables config includes generated/nftban-boot.nft (internal/installer/render/sysconf.go). A broken boot file next to a good old file read OK. Runs the REAL check with the REAL lib/boot_projection.sh and an nft stub that reads the file it is given: good, placeholder, syntax error, missing, inert (switch on, switch off), no table, directory that may not be entered, nft without privileges, old file broken and boot file good. The three support readers are run on the same files. P: the path equals the include line of the Go installer. Sandbox only; no traffic, no firewall change."
# meta:inventory.files="cli/lib/nftban/core/nftban_health_checks_security.sh,cli/lib/nftban/cli/cmd_support.sh,cli/lib/nftban/lib/boot_projection.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

mkdir -p "$W/bin" "$W/conf/generated"
cat > "$W/bin/nft" <<'EOF'
#!/usr/bin/env bash
f=""; p=""; for a in "$@"; do [[ "$p" == -f ]] && f="$a"; p="$a"; done
[[ "${NFT_STUB:-}" == deny ]] && { cat >/dev/null; echo "Operation not permitted" >&2; exit 1; }
if [[ "$f" == - ]]; then b="$(cat)"; else b="$(cat "$f")"; fi
case "$b" in *NOT_NFT*|*__SSH_PORT__*) echo "Error: syntax error" >&2; exit 1 ;; esac
exit 0
EOF
printf '#!/bin/sh\nshift; exec "$@"\n' > "$W/bin/unshare"; chmod 755 "$W/bin/"*
B="$W/conf/generated/nftban-boot.nft"; OLD="$W/conf/nftables.conf"
good='table ip nftban {
}
table ip6 nftban {
}'
# Args: SWITCH(0 on, 1 off). Prints "status|issue".
check() {
    env -i PATH="$W/bin:$PATH" HOME="$W" NFT_STUB="${NFT_STUB:-}" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/conf" SW="$1" bash -c '
        set -Eeuo pipefail
        declare -A NFTBAN_HEALTH_RESULTS NFTBAN_HEALTH_ISSUES
        declare -a NFTBAN_HEALTH_WARNINGS=() NFTBAN_HEALTH_ERRORS=()
        HEALTH_OK=0 HEALTH_WARNING=1 HEALTH_ERROR=2 HEALTH_CRITICAL=3 HEALTH_DISABLED=5 HEALTH_UNKNOWN=6
        nftban_master_switch_on() { return "$SW"; }
        nftban_emergency_bypass_active() { return 1; }
        source <(sed -n "/^nftban_health_check_boot_safety() {/,/^}/p" "$NFTBAN_LIB_DIR/core/nftban_health_checks_security.sh")
        nftban_health_check_boot_safety || true
        printf "%s|%s\n" "${NFTBAN_HEALTH_RESULTS[boot_safety]}" "${NFTBAN_HEALTH_ISSUES[boot_safety]:-}"' 2>&1
}
# Args: LABEL STATUS TEXT [SWITCH]
expect() {
    local o; o="$(check "${4:-0}")"
    [[ "${o%%|*}" == "$2" && "$o" == *"$3"* ]] && ok "$1: $2" || bad "$1: want $2 '$3', got '$o'"
}
echo "=== H: health check ==="
printf '%s\n' "$good" > "$B"; printf '%s\n' "$good" > "$OLD"
expect "H1 good file" 0 ""
printf 'NOT_NFT __SSH_PORT__\n' > "$OLD"
expect "H2 good boot file, broken old file (it is not loaded)" 0 ""
printf '%s\n' "$good" > "$OLD"
printf '%s\nadd rule __SSH_PORT__\n' "$good" > "$B"; expect "H3 placeholder in the boot file" 3 "__SSH_PORT__"
printf '%s\nNOT_NFT\n' "$good" > "$B";               expect "H4 syntax error in the boot file" 3 "fails nft validation"
rm -f "$B";                                          expect "H5 boot file missing" 1 "is missing"
expect "H5b missing: the advice writes the file, the rebuild alone does not" 1 "FIX: nftban firewall render-boot, then: nftban firewall rebuild"
: > "$B";                                            expect "H5c empty: the same advice" 3 "FIX: nftban firewall render-boot, then: nftban firewall rebuild"
printf '# NFTBAN-PROJECTION-STATE: inert\n' > "$B";  expect "H6 inert, NFTBan switched on" 1 "is inert"
expect "H7 inert, NFTBan switched off (wanted)" 0 "" 1
rm -f "$B";                                          expect "H8 missing, NFTBan switched off" 0 "" 1
printf '# nothing\n' > "$B";                         expect "H9 no NFTBan table" 1 "no NFTBan table"
printf '%s\n' "$good" > "$B"
NFT_STUB=deny expect "H10 nft without privileges: UNKNOWN, not OK" 6 "not validated"
if [[ $EUID -ne 0 ]]; then
    chmod 000 "$W/conf/generated"; expect "H11 directory not readable: UNKNOWN, not missing" 6 "not read by this account"; chmod 755 "$W/conf/generated"
elif id nobody >/dev/null 2>&1 && command -v runuser >/dev/null; then
    chmod 755 "$W"; chmod 700 "$W/conf/generated"
    o="$(runuser -u nobody -- bash -c "$(declare -f check); LIB='$LIB' W='$W'; check 0")"
    [[ "${o%%|*}" == 6 && "$o" == *"not read by this account"* ]] && ok "H11 directory not readable: 6" || bad "H11 '$o'"
    chmod 755 "$W/conf/generated"
fi

echo "=== S: support bundle ==="
sup() {
    env -i PATH="$W/bin:$PATH" HOME="$W" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$W/conf" OUT="$W/out" bash -c '
        source <(sed -n "/^_support_boot_file() {/,/^}/p; /^_collect_boot_safety() {/,/^}/p; /^_collect_ssh_port() {/,/^}/p; /^_collect_config_divergence() {/,/^}/p" "$NFTBAN_LIB_DIR/cli/cmd_support.sh")
        _support_log() { :; }
        mkdir -p "$OUT"
        for f in _collect_boot_safety _collect_ssh_port _collect_config_divergence; do $f "$OUT"; done' >/dev/null 2>&1
}
printf '%s\n# NEWFILE ssh\nadd rule __SSH_PORT__\n' "$good" > "$B"; printf '%s\n' "$good" > "$OLD"; sup
t="$(cat "$W/out/boot-safety/boot-safety.txt" 2>/dev/null)"
[[ "$t" == *"Config: $B "* && "$t" == *"CRITICAL: 1 raw placeholders"* && "$t" == *"FAIL: nft -c -f"* ]] && ok "S1 boot-safety.txt reads the boot file" || bad "S1 $(grep -E 'Config:|CRITICAL|OK|PASS|FAIL' <<<"$t" | tr '\n' ' ')"
grep -rq "NEWFILE" "$W/out" && ok "S2 the SSH section reads the boot file" || bad "S2 SSH section"
grep -rq "1 raw placeholders found" "$W/out" && ok "S3 the placeholder section reads the boot file" || bad "S3 placeholder section"

echo "=== P: one path ==="
go="$LIB/../../../internal/installer/render/sysconf.go"
if [[ -r "$go" ]]; then
    want="$(sed -n 's/^const IncludeDirective = .include "\(.*\)".$/\1/p' "$go")"
    got="$(env -i PATH="$PATH" bash -c 'source "$1/lib/boot_projection.sh"; nftban_boot_projection_path' _ "$LIB" 2>/dev/null)"
    [[ -n "$want" && "$got" == "$want" ]] && ok "P1 $got is the file of the include line" || bad "P1 include '$want', library '$got'"
else ok "P1 skipped: no Go source here"; fi
echo "=== health_boot_safety_projection_v1242: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
