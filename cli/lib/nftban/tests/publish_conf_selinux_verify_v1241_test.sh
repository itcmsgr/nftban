#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 — row 1307: the ruleset publish always verifies the SELinux type
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="publish_conf_selinux_verify_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-16"
# meta:description="Row 1307 (v1.241). _firewall_publish_conf (boot projection and /etc/nftban/nftables.conf) checked the published type only when `semodule -l` listed nftban; from nftband_t (unit-started rebuild, EL9) that read is denied, so a nftban_conf_t file was published with rc 0 and the next boot could not load it. Sources the REAL cmd_firewall.sh with PATH shims for selinuxenabled, semodule (lists nothing, as in nftband_t), matchpathcon and stat -c %C. V1 right type -> rc 0, new content, no .prev left. V2 wrong type with a previous file -> rc 1, ERROR, previous content AND inode restored, no .prev left. V3 wrong type, no previous file -> rc 1. V4 file contexts unreadable -> expected nftban_nftables_conf_t, wrong type -> rc 1 (the EL9 unit-domain case). V5 module not loaded: expected and actual distro type -> rc 0. V6 SELinux disabled -> rc 0, no .prev, no type check. Sandbox only; no SELinux, no nft."
# meta:input="cli/lib/nftban/cli/cmd_firewall.sh"
# meta:output="PASS/FAIL per assertion; nonzero on any FAIL"
# meta:depends="bash,mktemp,stat"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,stat"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,PATH"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="publish_conf_selinux_verify_v1241_test"
# meta:ta.owner="firewall"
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
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
CMD="${PUBLISH_CMD:-$ROOT/cli/lib/nftban/cli/cmd_firewall.sh}"
P=0; F=0; ok(){ P=$((P+1)); echo "  PASS: $1"; }; no(){ F=$((F+1)); echo "  FAIL: $1"; }

SB=$(mktemp -d) || exit 1
trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin" "$SB/lib" "$SB/conf"
export NFTBAN_LIB_DIR="$SB/lib" NFTBAN_CONFIG_DIR="$SB/conf"
REAL_STAT="$(command -v stat)"

# Shims read their behaviour from files, so each case only rewrites a file.
cat > "$SB/bin/selinuxenabled" <<EOF
#!/bin/sh
exit \$(cat "$SB/se_rc")
EOF
cat > "$SB/bin/semodule" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$SB/bin/restorecon" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$SB/bin/matchpathcon" <<EOF
#!/bin/sh
[ -s "$SB/want" ] || exit 1
cat "$SB/want"
EOF
cat > "$SB/bin/stat" <<EOF
#!/bin/bash
if [[ "\$1" == "-c" && "\$2" == "%C" ]]; then cat "$SB/have"; exit 0; fi
exec "$REAL_STAT" "\$@"
EOF
chmod 755 "$SB/bin/"*
export PATH="$SB/bin:$PATH"

# cmd_firewall.sh only defines functions at top level.
# shellcheck source=/dev/null
source "$CMD" >/dev/null 2>&1
set +e
declare -F _firewall_publish_conf >/dev/null || { no "_firewall_publish_conf not loaded"; echo "Results: $P passed, $F failed"; exit 1; }

OUT="$SB/conf/out.nft"
NFT_T="system_u:object_r:nftban_nftables_conf_t:s0"
CONF_T="system_u:object_r:nftban_conf_t:s0"
ETC_T="system_u:object_r:etc_t:s0"

# case <se_rc> <want ctx or empty> <have ctx> <previous content or empty>
case_run(){
    printf '%s' "$1" > "$SB/se_rc"; printf '%s' "$2" > "$SB/want"; printf '%s\n' "$3" > "$SB/have"
    rm -f -- "$OUT" "$OUT.prev"
    [[ -n "$4" ]] && printf '%s\n' "$4" > "$OUT"
    PREV_INO=""; [[ -f "$OUT" ]] && PREV_INO=$("$REAL_STAT" -c %i "$OUT")
    printf 'table ip nftban { # new }\n' > "$OUT.tmp"
    ERR=$(_firewall_publish_conf "$OUT.tmp" "$OUT" 2>&1 >/dev/null); RC=$?
}

case_run 0 "$NFT_T" "$NFT_T" "old"
[[ $RC -eq 0 && "$(<"$OUT")" == *"# new"* && ! -e "$OUT.prev" ]] \
    && ok "V1 right type -> rc 0, new content, no .prev left" || no "V1 rc=$RC prev=$([[ -e $OUT.prev ]] && echo yes) err=$ERR"

case_run 0 "$NFT_T" "$CONF_T" "old"
[[ $RC -eq 1 ]] && ok "V2 wrong type -> rc 1" || no "V2 wrong type returned rc $RC"
[[ "$ERR" == *ERROR*nftban_conf_t*"NOT published"* ]] && ok "V2 loud ERROR names the type" || no "V2 error text: $ERR"
[[ -f "$OUT" && "$(<"$OUT")" == "old" && "$("$REAL_STAT" -c %i "$OUT")" == "$PREV_INO" ]] \
    && ok "V2 previous file restored (same content, same inode)" || no "V2 previous file not restored"
[[ ! -e "$OUT.prev" ]] && ok "V2 no .prev left" || no "V2 .prev left behind"

case_run 0 "$NFT_T" "$CONF_T" ""
[[ $RC -eq 1 && "$ERR" == *"No previous file"* ]] && ok "V3 wrong type, no previous -> rc 1" || no "V3 rc=$RC err=$ERR"

case_run 0 "" "$CONF_T" "old"
[[ $RC -eq 1 && "$(<"$OUT")" == "old" ]] \
    && ok "V4 file contexts unreadable (unit domain) -> expects nftban_nftables_conf_t, rc 1, previous kept" \
    || no "V4 unreadable file contexts + nftban_conf_t returned rc $RC"

case_run 0 "$ETC_T" "$ETC_T" "old"
[[ $RC -eq 0 && "$(<"$OUT")" == *"# new"* ]] && ok "V5 module not loaded: distro type expected and present -> rc 0" || no "V5 rc=$RC err=$ERR"

case_run 1 "" "$CONF_T" "old"
[[ $RC -eq 0 && "$(<"$OUT")" == *"# new"* && ! -e "$OUT.prev" ]] \
    && ok "V6 SELinux disabled -> rc 0, no .prev, no type check" || no "V6 rc=$RC err=$ERR"

echo "Results: $P passed, $F failed"
[[ $F -eq 0 ]]
