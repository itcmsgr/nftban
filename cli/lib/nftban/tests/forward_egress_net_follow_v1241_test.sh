#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 Y1-a - egress allows checked against live bridges (A)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="forward_egress_net_follow_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="BUG-FWD-EGRESS-BOUND-TO-BRIDGE-NAME-COMPOSE-DOWN-UP-LOSES-EGRESS (v1.241 Y1-a; owner decision 2026-12-13: stop writing the 5th field). Egress is stored per bridge NAME; `docker compose down/up` gives the network a new br-<id> and egress silently stops. Option A (detect and tell, read-only): `forward status` checks every egress allow against the live interfaces: OK (present) / MISSING + Review. No Docker network identity is recorded, so no replacement bridge is ever named. A 5th field written by a v1.241 development build is still read and ignored (no migration, no rewrite). Drives the REAL lib/nftban_forward.sh with stub ip / docker / id (fixtures; documentation IPs only). Arms: A9 a new `allow egress` writes 4 fields (no Docker identity) and prints no owner line; A1 4-field allow MISSING -> MISSING + Review, no bridge named; A2 a 5th-field allow whose network was recreated on a new bridge -> MISSING + Review, the new bridge is NOT named; A3 another project took over -> MISSING + Review, nothing named; A4 present -> OK with the current Docker owner; A5 a 5th field naming another project than the current owner -> plain OK (field ignored); A6 ip fails -> UNKNOWN; A7 docker fails -> MISSING + Review (no Docker needed); A8 (N10) status x20 writes nothing (store sha, no new file); A10 the render ignores a 5th field; A11 (N8) existing records byte-identical after an allow; A12 status of a store with 5th fields is byte-identical to the same store without them. Negative control: on the reference tree (631373c6, which wrote the field) A9 fails. In-memory/hermetic, documentation IPs, no traffic/firewall change."
# meta:input="cli/lib/nftban/lib/nftban_forward.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,sha256sum,grep,awk"
# meta:inventory.files="cli/lib/nftban/lib/nftban_forward.sh,cli/lib/nftban/lib/validation.sh"
# meta:inventory.binaries="bash,mktemp,sha256sum,grep,awk"
# meta:inventory.env_vars="FWD_REF_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="forward_egress_net_follow_v1241_test"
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
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$TEST_DIR/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }

echo "=== v1.241 Y1-a: egress allows vs live bridges (A) ==="
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin"
# ip: $FIX/links "name kind" lines (kind bridge|nic|lo); $FIX/ip.fail = every call fails.
cat > "$SB/bin/ip" <<'EOF'
#!/usr/bin/env bash
[[ -f "$FIX/ip.fail" ]] && exit 1
a="$*"; i=1
case "$a" in
  "-o route show default") echo "default via 192.0.2.1 dev eth0 proto static"; exit 0 ;;
  "-6 -o route show default") exit 0 ;;
  "-o link show type bridge") while read -r n k; do [[ "$k" == bridge ]] && echo "$i: $n: <BROADCAST,UP> mtu 1500"; i=$((i+1)); done < "$FIX/links"; exit 0 ;;
  "-o link show") while read -r n k; do echo "$i: $n: <UP> mtu 1500"; i=$((i+1)); done < "$FIX/links"; exit 0 ;;
  "-o link show dev "*) grep -q "^${a#-o link show dev } " "$FIX/links" && { echo "9: ${a#-o link show dev }: <UP>"; exit 0; }; echo "Device does not exist." >&2; exit 1 ;;
esac
exit 1
EOF
# docker: $FIX/docker lines "id name bridgeopt|- project|- composenet|-"; $FIX/docker.fail = fails.
cat > "$SB/bin/docker" <<'EOF'
#!/usr/bin/env bash
[[ -f "$FIX/docker.fail" ]] && exit 1
if [[ "$1 $2" == "network ls" ]]; then awk '{print substr($1,1,12)}' "$FIX/docker"; exit 0; fi
if [[ "$1 $2" == "network inspect" ]]; then
    awk '{o=($3=="-"?"<no value>":$3); p=($4=="-"?"<no value>":$4); c=($5=="-"?"<no value>":$5); printf "%s\t%s\t%s\t%s\t%s\n", $1, $2, o, p, c}' "$FIX/docker"; exit 0
fi
exit 1
EOF
printf '#!/bin/sh\n[ "$1" = "-u" ] && { echo 0; exit 0; }\nexec /usr/bin/id "$@"\n' > "$SB/bin/id"
chmod 0755 "$SB/bin/ip" "$SB/bin/docker" "$SB/bin/id"

OLD="br-0123456789ab"; NEW="br-abcdef012345"; OTHER="br-555555555555"
ID_NEW="abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
ID_OTHER="5555555555555555555555555555555555555555555555555555555555555555"
ID_PIN="7777777777777777777777777777777777777777777777777777777777777777"
APP="docker:app:default:app_default"

mkfix(){ # <name> <store content> <links> <docker lines>
    local d="$SB/$1"; mkdir -p "$d/etc/forward.d"
    printf '%s' "$2" > "$d/etc/forward.d/forward.conf"
    printf '%s\n' "$3" > "$d/links"
    printf '%s\n' "$4" > "$d/docker"
    printf '%s' "$d"
}
# lib <root> <fixture> <shell code> : runs code with the real lib, CLI IFS, stubs first in PATH
lib(){
    env -i PATH="$SB/bin:/usr/bin:/bin" FIX="$2" NFTBAN_CONFIG_DIR="$2/etc" NFTBAN_LIB_DIR="$1/cli/lib/nftban" \
        LIB="$1/cli/lib/nftban/lib/nftban_forward.sh" CODE="$3" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        # shellcheck source=/dev/null
        source "$LIB"
        eval "$CODE"' 2>&1
}
status(){ lib "$1" "$2" 'nftban_forward_status' | sed -n '/^Egress allows checked/,/^$/p'; }

LINKS_NEW=$'lo lo\neth0 nic\ndocker0 bridge\n'"$NEW"' bridge'
DOCKER_NEW="$ID_NEW app_default - app default"
UPL=$'uplink|eth0|lab|2026-12-13T00:00:00Z\n'

suite(){ # arms that must FAIL on the pre-fix tree (631373c6 wrote the 5th field)
    local root="$1" d r rc
    # A9 a new allow of a recognised bridge writes exactly 4 fields and prints no owner line.
    d="$(mkfix a9-$RANDOM "$UPL" "$LINKS_NEW" "$DOCKER_NEW")"
    r="$(lib "$root" "$d" "nftban_forward_cli allow egress $NEW")"; rc=$?
    if [[ $rc -eq 0 ]] && grep -qE "^egress\|$NEW\|\|[0-9TZ:-]+$" "$d/etc/forward.d/forward.conf" \
        && ! grep -q "docker:" "$d/etc/forward.d/forward.conf" && [[ "$r" != *"Docker owner"* && "$r" == *"Recorded: egress|$NEW"* ]]; then
        ok "A9 allow egress $NEW writes 4 fields (no Docker identity), no owner line"
    else no "A9" "rc=$rc $(tr '\n' '|' <<<"$r") store=$(tr '\n' '|' < "$d/etc/forward.d/forward.conf")"; fi
}
suite "$REPO"

d="$(mkfix a1 "egress|$OLD|migrated|2026-12-05T12:29:42Z"$'\n'"$UPL" "$LINKS_NEW" "$DOCKER_NEW")"
r="$(status "$REPO" "$d")"
[[ "$r" == *"egress $OLD: MISSING"* && "$r" == *"Review: if the Docker network was recreated, its new bridge is listed under Bridges"* && "$r" != *"$NEW"* ]] \
    && ok "A1 4-field allow MISSING -> MISSING + Review, no bridge named" || no "A1" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix a2 "egress|$OLD|lab|2026-12-13T00:00:00Z|$APP"$'\n'"$UPL" "$LINKS_NEW" "$DOCKER_NEW")"
r="$(status "$REPO" "$d")"
[[ "$r" == *"egress $OLD: MISSING"* && "$r" == *"Review: if the Docker network was recreated, its new bridge is listed under Bridges"* && "$r" != *"$NEW"* && "$r" != *"run:"* ]] \
    && ok "A2 5th-field allow, network recreated on $NEW -> MISSING + Review; $NEW is NOT named" || no "A2" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix a3 "egress|$OLD|lab|2026-12-13T00:00:00Z|$APP"$'\n'"$UPL" $'lo lo\neth0 nic\n'"$OTHER bridge" "$ID_OTHER other_default - other default")"
r="$(status "$REPO" "$d")"
[[ "$r" == *"egress $OLD: MISSING"* && "$r" == *"Review: if the Docker network was recreated, its new bridge is listed under Bridges"* && "$r" != *"$OTHER"* ]] \
    && ok "A3 (N1) another project took the freed subnet/bridge -> MISSING + Review, nothing named" || no "A3" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix a4 "egress|$NEW|lab|2026-12-13T00:00:00Z|$APP"$'\n'"$UPL" "$LINKS_NEW" "$DOCKER_NEW")"
r="$(status "$REPO" "$d")"
[[ "$r" == *"egress $NEW: OK (present; network app_default (compose project app, network default))"* ]] \
    && ok "A4 present -> OK with the current Docker owner" || no "A4" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix a5 "egress|app-br0|lab|2026-12-13T00:00:00Z|$APP"$'\n'"$UPL" $'lo lo\neth0 nic\napp-br0 bridge' "$ID_PIN evil_default app-br0 evil default")"
r="$(status "$REPO" "$d")"
[[ "$r" == *"egress app-br0: OK (present; network evil_default (compose project evil, network default))"* && "$r" != *"OWNER CHANGED"* && "$r" != *"app_default"* ]] \
    && ok "A5 a 5th field naming another project is ignored -> plain OK with the current owner" || no "A5" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix a6 "egress|$OLD|x|2026-12-13T00:00:00Z"$'\n' "$LINKS_NEW" "$DOCKER_NEW")"; : > "$d/ip.fail"
r="$(status "$REPO" "$d")"
[[ "$r" == *"UNKNOWN (cannot list interfaces"* && "$r" != *MISSING* ]] && ok "A6 ip fails -> UNKNOWN, never MISSING" || no "A6" "$(tr '\n' '|' <<<"$r")"

d="$(mkfix a7 "egress|$OLD|x|2026-12-13T00:00:00Z|$APP"$'\n' "$LINKS_NEW" "$DOCKER_NEW")"; : > "$d/docker.fail"
r="$(status "$REPO" "$d")"
[[ "$r" == *"egress $OLD: MISSING"* && "$r" == *"Review: if the Docker network was recreated, its new bridge is listed under Bridges"* ]] \
    && ok "A7 docker fails -> MISSING + Review (Docker not needed)" || no "A7" "$(tr '\n' '|' <<<"$r")"

# A8 (N10) status never writes: 20 runs, store byte-identical, no new file under the config dir.
d="$(mkfix a8 "egress|$OLD|lab|2026-12-13T00:00:00Z|$APP"$'\n'"$UPL" "$LINKS_NEW" "$DOCKER_NEW")"
s0=$(sha256sum "$d/etc/forward.d/forward.conf"); l0=$(find "$d/etc" | sort)
for _ in $(seq 20); do lib "$REPO" "$d" 'nftban_forward_status' >/dev/null; done
[[ "$s0" == "$(sha256sum "$d/etc/forward.d/forward.conf")" && "$l0" == "$(find "$d/etc" | sort)" ]] \
    && ok "A8 (N10) status x20: store byte-identical, nothing created" || no "A8"

# A10 the render ignores the 5th field (kernel set unchanged by the recorded owner).
d="$(mkfix a10 "egress|$NEW|lab|2026-12-13T00:00:00Z|$APP"$'\n'"$UPL" "$LINKS_NEW" "$DOCKER_NEW")"
r="$(lib "$REPO" "$d" 'nftban_forward_render_elements; printf "%s\n" "$FWD_EL_EGRESS"')"
[[ "$r" == "        elements = { \"$NEW\" }" ]] && ok "A10 render: fwd_egress_ifaces = { \"$NEW\" } (identity field ignored)" || no "A10" "$r"

# A11 (N8) existing records (a legacy migrated allow + the approved-plan marker) byte-identical after an allow.
LEG=$'# nftban:approved-plan cfa387d5d002\negress|'"$OLD"$'|migrated from an unmanaged forward rule|2026-12-05T12:29:42Z\negress|docker0|migrated from an unmanaged forward rule|2026-12-05T12:29:42Z\n'"$UPL"
d="$(mkfix a11 "$LEG" "$LINKS_NEW" "$DOCKER_NEW")"
lib "$REPO" "$d" "nftban_forward_cli allow egress $NEW" >/dev/null
[[ "$(head -c ${#LEG} "$d/etc/forward.d/forward.conf")" == "${LEG%$'\n'}" && "$(wc -l < "$d/etc/forward.d/forward.conf")" -eq 5 ]] \
    && ok "A11 (N8) legacy records + plan marker byte-identical; one line appended" || no "A11" "$(tr '\n' '|' < "$d/etc/forward.d/forward.conf")"

# A12 a store with 5th fields gives byte-identical status to the same store without them.
S5="egress|$NEW|lab|2026-12-13T00:00:00Z|$APP"$'\n'"egress|$OLD|lab|2026-12-13T00:00:00Z|$APP"$'\n'"$UPL"
S4="egress|$NEW|lab|2026-12-13T00:00:00Z"$'\n'"egress|$OLD|lab|2026-12-13T00:00:00Z"$'\n'"$UPL"
# Same fixture directory for both runs (status prints the store path).
d="$(mkfix a12 "$S4" "$LINKS_NEW" "$DOCKER_NEW")"
r4="$(lib "$REPO" "$d" 'nftban_forward_status' | grep -v '^  egress|')"
printf '%s' "$S5" > "$d/etc/forward.d/forward.conf"
r5="$(lib "$REPO" "$d" 'nftban_forward_status' | grep -v '^  egress|')"
[[ -n "$r5" && "$r5" == "$r4" && "$r5" == *"egress $NEW: OK"* && "$r5" == *"egress $OLD: MISSING"* ]] \
    && ok "A12 status with 5th fields == status without them (field read and ignored)" || no "A12" "$(diff <(printf '%s\n' "$r4") <(printf '%s\n' "$r5") | tr '\n' '|')"

if [[ -n "${FWD_REF_ROOT:-}" ]]; then
    echo "--- negative control: reference tree $FWD_REF_ROOT (A9 must FAIL) ---"
    p0=$PASS; f0=$FAIL
    suite "$FWD_REF_ROOT" >/dev/null
    nf=$((FAIL - f0)); PASS=$p0; FAIL=$f0
    if [[ $nf -eq 1 ]]; then ok "negative control: A9 fails on the reference tree (it writes the 5th field)"; else no "negative control: A9 passed on the reference tree"; fi
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
if (( FAIL > 0 )); then echo "RESULT: FAIL"; exit 1; fi
echo "RESULT: PASS"
exit 0
