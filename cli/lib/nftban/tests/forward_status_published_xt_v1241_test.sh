#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 Y1-b - forward status: Docker (iptables-nft xt) published ports are not "none"
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="forward_status_published_xt_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="v1.241 Y1-b. `nftban firewall forward status` printed 'Published ports: none' on Docker hosts: its reader (and the port report's) selected only native {\"dnat\":...} expressions, while Docker with the iptables backend (iptables-nft) writes the DNAT target as an xtables-compat expression, which `nft -j` emits as {\"xt\":{\"type\":\"target\",\"name\":\"DNAT\"}} with no destination. Real shape (production Docker host 29.1.3, Docker 29.10.1 lab VM nft 1.1.6, iptables-nft in a netns on nft 1.0.9): DOCKER chain rule = match(iifname != <bridge>), match(tcp dport <port>), counter, xt(target DNAT). Drives the REAL nftban_forward_status and the shared reader nftban_forward_published_dnat (lib/nftban_forward.sh) against a stub nft serving JSON fixtures in that shape (documentation addresses only). Arms: X1 native dnat -> port, bridge, target addr:port; X2 xt DNAT x3 (5432/7700/8080) -> each port 'target: unknown (xt)' with the bridge, blocked by the NFTBan forward policy; X3 mixed native + xt -> both; X4 no DNAT (xt MASQUERADE + xt addrtype match only) -> none; X5 malformed JSON -> UNKNOWN; X6 nft -j fails -> UNKNOWN; X7 nft -j empty output -> UNKNOWN; X8 ip6 native dnat -> [addr]:port; X9 a stored publish record -> allowed for its source; X10 a dport range -> UNKNOWN (port not a single number); X11 the reader's TSV for the xt case is exact; X12 the foreign forward-hook chain list is printed once (it was printed twice). With FWD_REF_ROOT=<older tree> X2 must FAIL there (negative control: 'none'). In-memory/hermetic, documentation IPs, no traffic/firewall change."
# meta:input="cli/lib/nftban/lib/nftban_forward.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,jq,mktemp,sed,grep"
# meta:inventory.files="cli/lib/nftban/lib/nftban_forward.sh,cli/lib/nftban/lib/validation.sh"
# meta:inventory.binaries="bash,jq,mktemp,sed,grep"
# meta:inventory.env_vars="FWD_REF_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="forward_status_published_xt_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="forward"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }

echo "=== v1.241 Y1-b: forward status published ports (native + iptables-nft xt DNAT) ==="
command -v jq >/dev/null 2>&1 || { echo "  NOT_EXECUTED: jq missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }

SB="$(mktemp -d)"
trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin"
# Stub nft: `-j list ruleset` from $FIX/json (absent = fails); everything else fails as
# "No such file or directory" (no nftban forward chain), which forward status reports and skips.
cat > "$SB/bin/nft" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-} ${2:-} ${3:-}" == "-j list ruleset" ]]; then [[ -f "$FIX/json" ]] && { cat "$FIX/json"; exit 0; }; exit 1; fi
if [[ "${1:-} ${2:-}" == "list ruleset" ]]; then [[ -f "$FIX/text" ]] && { cat "$FIX/text"; exit 0; }; exit 1; fi
echo "Error: No such file or directory" >&2; exit 1
EOF
printf '#!/bin/sh\nexit 0\n' > "$SB/bin/ip"
chmod 0755 "$SB/bin/nft" "$SB/bin/ip"

BR="br-0123456789ab"
xt_rule(){ # <family> <proto> <dport> — the real Docker 29 iptables-nft DNAT rule shape
    printf '{"rule":{"family":"%s","table":"nat","chain":"DOCKER","handle":9,"expr":[{"match":{"op":"!=","left":{"meta":{"key":"iifname"}},"right":"%s"}},{"match":{"op":"==","left":{"payload":{"protocol":"%s","field":"dport"}},"right":%s}},{"counter":{"packets":0,"bytes":0}},{"xt":{"type":"target","name":"DNAT"}}]}}' "$1" "$BR" "$2" "$3"
}
native_rule(){ # <family> <dport JSON> <addr> <port>
    printf '{"rule":{"family":"%s","table":"nat","chain":"DOCKER","handle":7,"expr":[{"match":{"op":"!=","left":{"meta":{"key":"iifname"}},"right":"%s"}},{"match":{"op":"==","left":{"payload":{"protocol":"tcp","field":"dport"}},"right":%s}},{"counter":{"packets":0,"bytes":0}},{"dnat":{"addr":"%s","port":%s}}]}}' "$1" "$BR" "$2" "$3" "$4"
}
# Non-DNAT xt rules Docker also writes (must NOT be read as published ports).
OTHER_XT='{"rule":{"family":"ip","table":"nat","chain":"PREROUTING","handle":3,"expr":[{"xt":{"type":"match","name":"addrtype"}},{"counter":{"packets":5,"bytes":300}},{"jump":{"target":"DOCKER"}}]}},{"rule":{"family":"ip","table":"nat","chain":"POSTROUTING","handle":10,"expr":[{"match":{"op":"==","left":{"payload":{"protocol":"ip","field":"saddr"}},"right":{"prefix":{"addr":"192.0.2.0","len":24}}}},{"match":{"op":"!=","left":{"meta":{"key":"oifname"}},"right":"'"$BR"'"}},{"counter":{"packets":0,"bytes":0}},{"xt":{"type":"target","name":"MASQUERADE"}}]}}'
HEAD='{"metainfo":{"version":"1.1.6","json_schema_version":1}},{"table":{"family":"ip","name":"nat","handle":32}}'

mkfix(){ # <name> <json objects | NONE | RAW:<text>> [store record]
    local d="$SB/$1"; mkdir -p "$d/etc/forward.d"
    case "$2" in
        NONE) ;;
        RAW:*) printf '%s' "${2#RAW:}" > "$d/json" ;;
        *) printf '{"nftables":[%s,%s]}\n' "$HEAD" "$2" > "$d/json" ;;
    esac
    [[ -z "${3:-}" ]] || printf '%s\n' "$3" > "$d/etc/forward.d/forward.conf"
    printf '%s' "$d"
}

# published <root> <fixture> -> the "Published ports" section of nftban_forward_status
published(){
    env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$2" NFTBAN_CONFIG_DIR="$2/etc" \
        NFTBAN_LIB_DIR="$1/cli/lib/nftban" LIB="$1/cli/lib/nftban/lib/nftban_forward.sh" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        # shellcheck source=/dev/null
        source "$LIB"
        nftban_forward_status
    ' 2>/dev/null | sed -n '/^Published ports/,$p' | tail -n +2
}

suite(){ # the arms that must FAIL on the pre-fix tree run first, for the negative control
    local root="$1" d r
    d="$(mkfix x2 "$(xt_rule ip tcp 5432),$(xt_rule ip tcp 7700),$(xt_rule ip tcp 8080),$OTHER_XT")"
    r="$(published "$root" "$d")"
    # v1.241 C5 (lane integration): an xt target with no readable text listing is UNKNOWN (not
    # decoded); with the NFTBan forward chain not loaded, status previews what activation cuts.
    if [[ "$r" == "  5432/tcp (ip nat DNAT, bridge $BR, target: UNKNOWN (xt target not decoded)): WOULD BE CUT at activation (no publish allow). To allow: nftban firewall forward allow publish 5432/tcp --from <addr|prefix|any> --family 4
  7700/tcp (ip nat DNAT, bridge $BR, target: UNKNOWN (xt target not decoded)): WOULD BE CUT at activation (no publish allow). To allow: nftban firewall forward allow publish 7700/tcp --from <addr|prefix|any> --family 4
  8080/tcp (ip nat DNAT, bridge $BR, target: UNKNOWN (xt target not decoded)): WOULD BE CUT at activation (no publish allow). To allow: nftban firewall forward allow publish 8080/tcp --from <addr|prefix|any> --family 4" ]]; then
        ok "X2 Docker xt DNAT x3 -> 5432/7700/8080 listed, bridge shown, target UNKNOWN (not decoded), cut at activation"
    else no "X2 xt DNAT" "$(tr '\n' '|' <<<"$r")"; fi
}

suite "$REPO"

d="$(mkfix x1 "$(native_rule ip 8080 192.0.2.5 80)")"
r="$(published "$REPO" "$d")"
[[ "$r" == "  8080/tcp (ip nat DNAT, bridge $BR, target: 192.0.2.5:80 (subnet UNKNOWN)): WOULD BE CUT at activation (no publish allow). To allow: nftban firewall forward allow publish 8080/tcp --from <addr|prefix|any> --family 4" ]] \
    && ok "X1 native dnat -> port, bridge, target 192.0.2.5:80" || no "X1" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix x3 "$(xt_rule ip tcp 7700),$(native_rule ip 8080 192.0.2.5 80)")"
r="$(published "$REPO" "$d")"
[[ "$r" == *"7700/tcp (ip nat DNAT, bridge $BR, target: UNKNOWN (xt target not decoded))"* && "$r" == *"8080/tcp (ip nat DNAT, bridge $BR, target: 192.0.2.5:80 (subnet UNKNOWN))"* ]] \
    && ok "X3 mixed xt + native -> both listed" || no "X3" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix x4 "$OTHER_XT")"
r="$(published "$REPO" "$d")"
[[ "$r" == "  none" ]] && ok "X4 no DNAT (xt MASQUERADE + xt addrtype only) -> none" || no "X4" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix x5 'RAW:{"nftables":[{"metainfo":{"version":"1.1.6"}},{"rule":{"family":"ip"')"
r="$(published "$REPO" "$d")"
[[ "$r" == "  UNKNOWN (ruleset JSON could not be parsed)" ]] && ok "X5 malformed JSON -> UNKNOWN, never none" || no "X5" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix x6 NONE)"
r="$(published "$REPO" "$d")"
[[ "$r" == "  UNKNOWN (JSON ruleset read failed)" ]] && ok "X6 nft -j fails -> UNKNOWN" || no "X6" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix x7 'RAW:')"
r="$(published "$REPO" "$d")"
[[ "$r" == "  UNKNOWN (ruleset JSON could not be parsed)" ]] && ok "X7 nft -j empty output -> UNKNOWN, never none" || no "X7" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix x8 "$(native_rule ip6 8080 2001:db8::5 80)")"
r="$(published "$REPO" "$d")"
[[ "$r" == "  8080/tcp (ip6 nat DNAT, bridge $BR, target: [2001:db8::5]:80 (subnet UNKNOWN)): WOULD BE CUT at activation (no publish allow). To allow: nftban firewall forward allow publish 8080/tcp --from <addr|prefix|any> --family 6" ]] \
    && ok "X8 ip6 native dnat -> target [2001:db8::5]:80" || no "X8" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix x9 "$(xt_rule ip tcp 8080)" "publish|tcp|8080|4|198.51.100.0/24|test|2026-12-13")"
r="$(published "$REPO" "$d")"
[[ "$r" == "  8080/tcp (ip nat DNAT, bridge $BR, target: UNKNOWN (xt target not decoded)): allowed for 198.51.100.0/24 (IPv4) at activation (stored; NFTBan forwarding policy not active now); every other source WOULD BE CUT" ]] \
    && ok "X9 stored publish record -> allowed for its source" || no "X9" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix x10 "$(native_rule ip '{"range":[8000,8010]}' 192.0.2.5 80)")"
r="$(published "$REPO" "$d")"
[[ "$r" == "  ?/tcp (ip nat DNAT, bridge $BR, target: 192.0.2.5:80 (subnet UNKNOWN)): UNKNOWN (port not a single number)" ]] \
    && ok "X10 dport range -> UNKNOWN (port not a single number)" || no "X10" "$(tr '\n' '|' <<<"$r")"

# X11 — the reader's machine output (consumed by the port report) for the xt case.
r="$(env -i PATH="/usr/bin:/bin" LIB="$REPO/cli/lib/nftban/lib/nftban_forward.sh" J="$SB/x2/json" bash -c '
    # shellcheck source=/dev/null
    source "$LIB"; nftban_forward_published_dnat < "$J"')"
[[ "$r" == "ip"$'\t'"nat"$'\t'"tcp"$'\t'"5432"$'\t'"$BR"$'\t'"unknown (xt)"$'\n'"ip"$'\t'"nat"$'\t'"tcp"$'\t'"7700"$'\t'"$BR"$'\t'"unknown (xt)"$'\n'"ip"$'\t'"nat"$'\t'"tcp"$'\t'"8080"$'\t'"$BR"$'\t'"unknown (xt)" ]] \
    && ok "X11 reader TSV: family table proto port bridge target, one line per port" || no "X11" "$(tr '\n\t' '|,' <<<"$r")"

# X12 — the foreign forward-hook chain list is printed once (it used to be printed twice).
d="$(mkfix x12 "$OTHER_XT")"
printf 'table ip filter {\n\tchain FORWARD {\n\t\ttype filter hook forward priority filter; policy drop;\n\t}\n}\ntable ip6 filter {\n\tchain FORWARD {\n\t\ttype filter hook forward priority filter; policy accept;\n\t}\n}\n' > "$d/text"
r="$(env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$d" NFTBAN_CONFIG_DIR="$d/etc" NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" \
    LIB="$REPO/cli/lib/nftban/lib/nftban_forward.sh" bash -c '
    # shellcheck source=/dev/null
    source "$LIB"; nftban_forward_status' 2>/dev/null | sed -n '/^Foreign forward-hook chains/,/^$/p')"
# v1.241 N-5 (integration): the list is followed by one coexist note line; the list itself is printed once.
# v1.241 S3: then one fact line per foreign forward chain with policy drop (ip filter here; ip6 filter is accept).
[[ "$r" == "Foreign forward-hook chains:"$'\n'"  ip filter"$'\n'"  ip6 filter"$'\n'"  (they coexist: NFTBan's drop is final; an accept in another table cannot override it)"$'\n'"  ip filter chain FORWARD: policy drop. Forwarded traffic that NFTBan accepts is still dropped there unless that chain accepts it (table fact; NFTBan does not change that table)." ]] \
    && ok "X12 foreign forward-hook chains listed once" || no "X12" "$(tr '\n' '|' <<<"$r")"

if [[ -n "${FWD_REF_ROOT:-}" ]]; then
    echo "--- negative control: reference tree $FWD_REF_ROOT (X2 must FAIL) ---"
    p0=$PASS; f0=$FAIL
    suite "$FWD_REF_ROOT" >/dev/null
    nf=$((FAIL - f0)); PASS=$p0; FAIL=$f0
    if [[ $nf -eq 1 ]]; then ok "negative control: X2 fails on the reference tree"
    else no "negative control: X2 passed on the reference tree"; fi
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
