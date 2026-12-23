#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 the ruleset loads on a kernel without the forward source check
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="render_without_fib_support_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="v1.241: Ubuntu 22.04 (kernel 5.15) refuses 'fib saddr . iif oif' outside prerouting, so the entire ruleset was refused and a clean install ended without a firewall. Runs the real _firewall_substitute_placeholders over the real template with an nft stub. K: a kernel that says 'Operation not supported' gets the ruleset without the four source-check rules and with everything else; a supporting kernel and an unreadable answer keep the rules; a warning is printed only when container interfaces are stored. V: nftban_boot_projection_validate calls an unsupported rule INVALID (1), not a privilege problem (2). Hermetic: temp dir, stubs, no root, no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/lib/nftban_forward.sh,cli/lib/nftban/lib/boot_projection.sh,install/nftables/nftables.conf.tpl (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,grep,diff,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,grep,diff,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="render_without_fib_support_v1241_test"
# meta:ta.owner="cli"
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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TPL="${NFTBAN_TEST_TPL:-$LIB/../../../install/nftables/nftables.conf.tpl}"
[[ -r "$TPL" ]] || { echo "NOT_EXECUTED: template missing: $TPL" >&2; exit 2; }
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/bin" "$W/etc/forward.d"
cat > "$W/bin/nft" <<'EOF'
#!/bin/bash
in=""; [[ "$*" == "-c -f -" ]] && in=$(cat)
case "$MODE" in
    old)    [[ "$in" == *"fib saddr . iif oif"* ]] && { echo "/dev/stdin:1:1-2: Error: Could not process rule: Operation not supported" >&2; exit 1; } ;;
    denied) echo "Error: Could not process rule: Operation not permitted" >&2; exit 1 ;;
esac
exit 0
EOF
printf '#!/bin/bash\necho "unshare: write failed /proc/self/uid_map: Operation not permitted" >&2\nexit 1\n' > "$W/bin/unshare"
chmod +x "$W/bin/"*
render() { # render <mode> <out>
    env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" MODE="$1" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIB" \
        bash -c 'source "$1/cli/cmd_firewall.sh" >/dev/null 2>&1; _firewall_substitute_placeholders "$2" "$3"' _ "$LIB" "$TPL" "$2" 2>"$2.err"
}
nfib() { grep -c '^ *iifname @fwd_antispoof_ifaces fib saddr' "$1"; }

echo "=== K. what the kernel supports decides ==="
: > "$W/etc/forward.d/forward.conf"
render new "$W/new" && [[ "$(nfib "$W/new")" == 4 ]] && ok "K1 supported: the four source-check rules are there" || no "K1 supported" "$(nfib "$W/new")"
render old "$W/old" && [[ "$(nfib "$W/old")" == 0 && ! -s "$W/old.err" ]] && ok "K2 not supported: rendered without them, no warning without containers" || no "K2 not supported" "$(nfib "$W/old") $(cat "$W/old.err")"
d=$(diff "$W/new" "$W/old" | grep '^[<>]')
[[ "$(grep -c . <<<"$d")" == 4 && "$(grep -c 'fib saddr . iif oif missing' <<<"$d")" == 4 ]] && ok "K3 nothing else changes" || no "K3 nothing else changes" "$d"
render denied "$W/den" && [[ "$(nfib "$W/den")" == 4 ]] && ok "K4 no answer from the kernel: the rules stay" || no "K4 no answer"
printf 'egress|docker0|t|d\nuplink|eth0|t|d\n' > "$W/etc/forward.d/forward.conf"
render old "$W/dk" && [[ "$(nfib "$W/dk")" == 0 && "$(<"$W/dk.err")" == *"does not support the source check"* ]] && ok "K5 container interfaces stored: a warning names it" || no "K5 warning" "$(cat "$W/dk.err")"

echo "=== V. an unsupported rule is not a privilege problem ==="
val() { env -i PATH="$W/bin:/usr/bin:/bin" MODE="$1" bash -c 'source "$1/lib/boot_projection.sh"; nftban_boot_projection_validate "$2"' _ "$LIB" "$2" 2>&1; echo "rc=$?"; }
r=$(val old "$W/new"); [[ "$r" == *"Operation not supported"*"rc=1" && "$r" != *privileges* ]] && ok "V1 not supported: INVALID with the reason" || no "V1 not supported" "$r"
r=$(val denied "$W/new"); [[ "$r" == *privileges*"rc=2" ]] && ok "V2 not permitted: UNKNOWN, as before" || no "V2 not permitted" "$r"
r=$(val old "$W/old"); [[ "$r" == "rc=0" ]] && ok "V3 the ruleset rendered for that kernel is valid" || no "V3 rendered" "$r"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
