#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 N-6 - publish allow per family: say when it cannot take effect
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="forward_publish_family_path_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="FWD-PUBLISH-FAMILY6-ACCEPTED-BUT-INEFFECTIVE (v1.241 N-6). `nftban firewall forward allow publish <port> --family 6` was recorded silently when Docker serves IPv6 for that port through docker-proxy on the host input path (network without IPv6: no IPv6 DNAT), so the allow had no effect and the port stayed closed (reproduced on f2-u2604, Docker 29). Also: Docker with iptables-nft writes DNAT as an xt target, which `nft -j` shows as {xt: DNAT}, so forward status listed no published port at all; and status listed an IPv6 allow under an IPv4-only DNAT. Drives the REAL lib with a stub nft (JSON fixture) and the real jq. Arms: J1 Docker xt DNAT (ip6 8081, ip 8082) and native dnat (ip 9090) are all listed; W1 allow 8082 --family 6 with only IPv4 DNAT -> recorded + WARNING NO EFFECT + source-scoped input suggestion, rc 0; W2 allow 8081 --family 6 with IPv6 DNAT -> no warning; W3 --from any -> 'nftban port add 8082 tcp in'; W4 ruleset unreadable -> Note UNKNOWN, still recorded; S1 status: 8081 (ip6 DNAT) allowed for the IPv6 source, 8082 (ip DNAT) not allowed (the IPv6 allow is not listed there) + NO EFFECT line; S2 status with the ruleset unreadable -> UNKNOWN, never none. Negative control: on the reference tree J1 and W1 fail. In-memory/hermetic, reserved documentation IPs, no traffic/firewall change."
# meta:input="cli/lib/nftban/lib/nftban_forward.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,jq,awk"
# meta:inventory.files="cli/lib/nftban/lib/nftban_forward.sh,cli/lib/nftban/lib/validation.sh"
# meta:inventory.binaries="bash,mktemp,jq,awk"
# meta:inventory.env_vars="FWD_REF_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="forward_publish_family_path_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="forward-policy"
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
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }

echo "=== v1.241 N-6: publish allow per family (forward path vs docker-proxy) ==="
command -v jq >/dev/null 2>&1 || { echo "  [NOT_EXECUTED] jq not installed"; echo "RESULT: FAIL"; exit 1; }
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin"
# nft stub: `nft -j list ruleset` -> $FIX/ruleset.json ($FIX/fail = read error); everything else empty.
cat > "$SB/bin/nft" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == "-j list ruleset" ]]; then [[ -f "$FIX/fail" ]] && exit 1; cat "$FIX/ruleset.json"; exit 0; fi
exit 0
EOF
# id stub: allow/remove require root; the store lives in the sandbox.
printf '#!/usr/bin/env bash\n[[ "${1:-}" == -u ]] && { echo 0; exit 0; }\nexec /usr/bin/id "$@"\n' > "$SB/bin/id"
chmod 0755 "$SB/bin/nft" "$SB/bin/id"

# Docker 29 / iptables-nft shape: dport match + xt DNAT target. One native dnat rule too.
xt(){ printf '{"rule":{"family":"%s","table":"nat","chain":"DOCKER","handle":%s,"expr":[{"match":{"op":"!=","left":{"meta":{"key":"iifname"}},"right":"br-0123456789ab"}},{"match":{"op":"==","left":{"payload":{"protocol":"tcp","field":"dport"}},"right":%s}},{"counter":{"packets":0,"bytes":0}},{"xt":{"type":"target","name":"DNAT"}}]}}' "$1" "$2" "$3"; }
nat(){ printf '{"rule":{"family":"ip","table":"f2nat","chain":"pre","handle":%s,"expr":[{"match":{"op":"==","left":{"payload":{"protocol":"tcp","field":"dport"}},"right":%s}},{"dnat":{"addr":"192.0.2.10","port":80}}]}}' "$1" "$2"; }
mkfix(){ local d="$SB/$1"; mkdir -p "$d/etc/forward.d"; : > "$d/etc/forward.d/forward.conf"
    printf '{"nftables":[{"metainfo":{"json_schema_version":1}},%s,%s,%s,%s]}' "$(xt ip6 10 8081)" "$(xt ip 11 8081)" "$(xt ip 12 8082)" "$(nat 13 9090)" > "$d/ruleset.json"
    printf '%s' "$d"; }
run(){ # <root> <fixture> <shell code>
    env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$2" NFTBAN_CONFIG_DIR="$2/etc" NFTBAN_LIB_DIR="$1/cli/lib/nftban" LIB="$1/cli/lib/nftban/lib/nftban_forward.sh" CODE="$3" \
        bash -c 'source "$LIB" >/dev/null 2>&1; eval "$CODE"' 2>&1; }

j1(){ local d r; d="$(mkfix j1-$RANDOM)"
    r="$(run "$1" "$d" '_nftban_fwd_read_published')"
    if [[ "$r" == *$'ip6\tnat\ttcp\t8081\t'* && "$r" == *$'ip\tnat\ttcp\t8082\t'* && "$r" == *$'ip\tf2nat\ttcp\t9090\t'* ]]; then
        ok "J1 the single read + Y1-b reader list Docker xt DNAT (ip6 8081, ip 8082) and native dnat (ip 9090)"
    else no "J1" "$(tr '\n\t' '| ' <<<"$r")"; fi; }
w1(){ local d r; d="$(mkfix w1-$RANDOM)"
    r="$(run "$1" "$d" 'nftban_forward_allow_remove allow publish 8082/tcp --from 2001:db8:f2a1:50::2 --family 6; echo "rc=$?"')"
    if [[ "$r" == *"Recorded: publish|tcp|8082|6|2001:db8:f2a1:50::2"* && "$r" == *"WARNING: 8082/tcp IPv6 allow from 2001:db8:f2a1:50::2 has NO EFFECT: there is no IPv6 DNAT for this port. Docker serves IPv6 clients of a network without IPv6 through docker-proxy on the host input path"* \
          && "$r" == *"nftban port allow add 8082 from 2001:db8:f2a1:50::2 --proto tcp"* && "$r" == *"rc=0"* ]]; then
        ok "W1 allow 8082 --family 6 with only an IPv4 DNAT -> recorded + WARNING NO EFFECT + input-path suggestion, rc 0"
    else no "W1" "$(tr '\n' '|' <<<"$r")"; fi; }
j1 "$REPO"; w1 "$REPO"

d="$(mkfix w2)"
r="$(run "$REPO" "$d" 'nftban_forward_allow_remove allow publish 8081/tcp --from 2001:db8:f2a1:50::2 --family 6; echo "rc=$?"')"
[[ "$r" == *"Recorded: publish|tcp|8081|6|"* && "$r" != *WARNING* && "$r" != *Note:* && "$r" == *"rc=0"* ]] \
    && ok "W2 allow 8081 --family 6 with an IPv6 DNAT -> recorded, no warning" || no "W2" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix w3)"
r="$(run "$REPO" "$d" 'nftban_forward_allow_remove allow publish 8082/tcp --from any --family 6')"
[[ "$r" == *"NO EFFECT"* && "$r" == *"nftban port add 8082 tcp in"* ]] \
    && ok "W3 --from any -> suggests 'nftban port add 8082 tcp in'" || no "W3" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix w4)"; : > "$d/fail"
r="$(run "$REPO" "$d" 'nftban_forward_allow_remove allow publish 8082/tcp --from 2001:db8:f2a1:50::2 --family 6; echo "rc=$?"')"
[[ "$r" == *"Recorded: publish|tcp|8082|6|"* && "$r" == *"Note: whether an IPv6 DNAT exists for 8082/tcp is UNKNOWN (JSON ruleset read failed)."* && "$r" == *"rc=0"* ]] \
    && ok "W4 ruleset unreadable -> recorded + Note UNKNOWN (never silent)" || no "W4" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix s1)"
printf 'publish|tcp|8081|6|2001:db8:f2a1:50::2|t|2026-12-13T00:00:00Z\npublish|tcp|8082|6|2001:db8:f2a1:50::2|t|2026-12-13T00:00:00Z\n' > "$d/etc/forward.d/forward.conf"
r="$(run "$REPO" "$d" 'nftban_forward_status' | sed -n '/^Published ports/,$p')"
[[ "$r" == *"  8081/tcp (ip6 nat DNAT, bridge br-0123456789ab, target: UNKNOWN (xt target not decoded)): allowed for 2001:db8:f2a1:50::2 (IPv6)"* && "$r" == *"  8082/tcp (ip nat DNAT, bridge br-0123456789ab, target: UNKNOWN (xt target not decoded)): not allowed: blocked by the NFTBan forward policy"* \
   && "$r" == *"  8081/tcp (ip nat DNAT, bridge br-0123456789ab, target: UNKNOWN (xt target not decoded)): not allowed"* && "$r" == *"  8082/tcp IPv6 allow from 2001:db8:f2a1:50::2 has NO EFFECT"* && "$r" != *"8081/tcp IPv6 allow"* ]] \
    && ok "S1 status: allows listed under their own family's DNAT only; the IPv6 allow without IPv6 DNAT says NO EFFECT" || no "S1" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix s2)"; : > "$d/fail"
r="$(run "$REPO" "$d" 'nftban_forward_status' | sed -n '/^Published ports/,$p')"
[[ "$r" == *"  UNKNOWN (JSON ruleset read failed)"* && "$r" != *"  none"* ]] \
    && ok "S2 status with the ruleset unreadable -> UNKNOWN, never none" || no "S2" "$(tr '\n' '|' <<<"$r")"

if [[ -n "${FWD_REF_ROOT:-}" ]]; then
    echo "--- negative control: reference tree $FWD_REF_ROOT (J1 and W1 must FAIL) ---"
    p0=$PASS; f0=$FAIL
    j1 "$FWD_REF_ROOT" >/dev/null; w1 "$FWD_REF_ROOT" >/dev/null
    nf=$((FAIL - f0)); PASS=$p0; FAIL=$f0
    if [[ $nf -eq 2 ]]; then ok "negative control: J1 and W1 fail on the reference tree"; else no "negative control: $nf of 2 failed on the reference tree"; fi
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
