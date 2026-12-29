#!/usr/bin/env bash
# =============================================================================
# NFTBan - health conflicts: exit code = post-fix verdict; Docker tables are not ghosts (v1.241 Y1-e)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="conflicts_fix_exit_code_docker_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="BUG-HEALTH-CONFLICTS-FIX-EXIT-1-AFTER-SUCCESSFUL-FIX-DOCKER-TABLES-COUNT-AS-GHOST (v1.241 Y1-e). `nftban health conflicts --fix --yes` returned 1 after a successful fix, and the detect-only run kept returning 1 and advising --fix on Docker hosts, because the return code was computed from the PRE-fix scan and Docker's iptables-nft tables counted as ghost tables. Sources the REAL cli/cmd_health_analysis.sh + core/nftban_firewall_conflicts.sh + core/nftban_table_classify.sh in a child bash under set -Eeuo pipefail and IFS=$'\\n\\t' (as nftban health does). Stubs: a PATH `nft` script serving per-table text fixtures shaped from a real Docker 29 / iptables-nft host (ip nat, ip filter, ip6 nat, ip6 filter, ip raw; documentation addresses 192.0.2.0/24 only), systemctl from an ACTIVE list, nftban_nft_write that RECORDS and removes the fixture (so the post-fix scan sees the deletion), the conflict library with its contract (v1.242). Arms: D1 Docker host detect-only rc 0, the four tables reported Docker-managed, no --fix advice; D2 the same with --fix --yes rc 0, no write at all, the ghost/hook pass runs ONCE; D3 (v1.242) Docker host + active fail2ban, --fix runs no command and keeps also an empty table -> rc 1; D4 an empty ip mangle skeleton is still deleted (removal set unchanged) and the Docker tables are not -> rc 0; D5 a populated non-Docker ip filter (INPUT accept rule) stays a ghost: detect rc 1, --fix rc 1 NOT RESOLVED, not deleted; D6 Docker chains plus an INPUT rule in the same table are NOT attributed -> rc 1; D7 Docker table content unreadable -> not attributed -> rc 1; D8 the table list unreadable -> CONFLICT CHECK INCOMPLETE, rc 1 (never clean). With CONFLICTS_REF_ROOT=<older tree> D1/D2 must FAIL there (negative control). In-memory/hermetic, documentation IPs, no traffic/firewall change."
# meta:input="cli/lib/nftban/cli/cmd_health_analysis.sh, cli/lib/nftban/core/nftban_firewall_conflicts.sh, cli/lib/nftban/core/nftban_table_classify.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,cp,mkdir,grep,sed"
# meta:inventory.files="cli/lib/nftban/cli/cmd_health_analysis.sh,cli/lib/nftban/core/nftban_firewall_conflicts.sh,cli/lib/nftban/core/nftban_table_classify.sh"
# meta:inventory.binaries="bash,mktemp,cp,mkdir,grep,sed"
# meta:inventory.env_vars="CONFLICTS_REF_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="conflicts_fix_exit_code_docker_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="firewall-conflicts"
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
REPO="$(cd "$HERE/../../../.." && pwd)"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin"

# Stub nft: tables are the files $FIX/t.<family>.<name>; $FIX/tables.fail = the list read fails;
# $FIX/unreadable.<family>.<name> = that table read fails.
cat > "$SB/bin/nft" <<'EOF'
#!/usr/bin/env bash
# nft joins its argv into one command string; re-split the same way (default IFS here).
# shellcheck disable=SC2048,SC2086
set -- $*
[[ "${1:-}" == "-s" || "${1:-}" == "-j" ]] && shift
if [[ "${1:-} ${2:-}" == "list tables" ]]; then
    [[ -f "$FIX/tables.fail" ]] && exit 1
    for f in "$FIX"/t.*; do [[ -f "$f" ]] || continue; b="${f##*/t.}"; echo "table ${b%%.*} ${b#*.}"; done
    exit 0
fi
if [[ "${1:-} ${2:-}" == "list table" ]]; then
    [[ -f "$FIX/unreadable.$3.$4" ]] && exit 1
    [[ -f "$FIX/t.$3.$4" ]] && { cat "$FIX/t.$3.$4"; exit 0; }
    echo "Error: No such file or directory" >&2; exit 1
fi
exit 1
EOF
chmod 0755 "$SB/bin/nft"

# v1.241 C2: health reads the table classes from `nftban-installer --detect-external --json`
# (extfw.Detect; the classification itself is covered by the Go tests). Stub: the classes are the
# lines "<family> <name> <class>" of $FIX/classes; $FIX/installer.fail = the binary fails.
cat > "$SB/bin/nftban-installer" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == "--detect-external" ]] || exit 2
[[ -f "$FIX/installer.fail" ]] && exit 1
printf '{"verdict":"coexistence","result":{"tables":['
sep=""
while read -r f n c; do
    [[ -n "${f:-}" ]] || continue
    printf '%s{"table":"%s %s","class":"%s"}' "$sep" "$f" "$n" "$c"; sep=","
done < "$FIX/classes"
printf ']}}\n'
STUB
chmod 0755 "$SB/bin/nftban-installer"

# --- fixtures shaped from a real Docker 29.10 / iptables-nft host (addresses replaced) ---------
BR="br-0123456789ab"
NFTBAN_T=$'table ip nftban {\n\tchain input {\n\t\ttype filter hook input priority filter; policy drop;\n\t\ttcp dport 22 accept\n\t}\n}'
IP_NAT=$'table ip nat {\n\tchain DOCKER {\n\t\tiifname != "'$BR$'" tcp dport 7700 counter packets 0 bytes 0 dnat to 192.0.2.2:7700\n\t\tiifname != "'$BR$'" tcp dport 8080 counter packets 0 bytes 0 dnat to 192.0.2.5:80\n\t}\n\n\tchain PREROUTING {\n\t\ttype nat hook prerouting priority dstnat; policy accept;\n\t\tfib daddr type local counter packets 8 bytes 480 jump DOCKER\n\t}\n\n\tchain OUTPUT {\n\t\ttype nat hook output priority dstnat; policy accept;\n\t\tip daddr != 127.0.0.0/8 fib daddr type local counter packets 0 bytes 0 jump DOCKER\n\t}\n\n\tchain POSTROUTING {\n\t\ttype nat hook postrouting priority srcnat; policy accept;\n\t\tip saddr 192.0.2.0/24 oifname != "'$BR$'" counter packets 0 bytes 0 masquerade\n\t}\n}'
IP_FILTER=$'table ip filter {\n\tchain DOCKER {\n\t\tip daddr 192.0.2.5 iifname != "'$BR$'" oifname "'$BR$'" tcp dport 80 counter packets 0 bytes 0 accept\n\t\tiifname != "'$BR$'" oifname "'$BR$'" counter packets 0 bytes 0 drop\n\t}\n\n\tchain DOCKER-FORWARD {\n\t\tcounter packets 0 bytes 0 jump DOCKER-CT\n\t\tcounter packets 0 bytes 0 jump DOCKER-INTERNAL\n\t\tcounter packets 0 bytes 0 jump DOCKER-BRIDGE\n\t\tiifname "'$BR$'" counter packets 0 bytes 0 accept\n\t}\n\n\tchain DOCKER-BRIDGE {\n\t\toifname "'$BR$'" counter packets 0 bytes 0 jump DOCKER\n\t}\n\n\tchain DOCKER-CT {\n\t\toifname "'$BR$'" ct state related,established counter packets 0 bytes 0 accept\n\t}\n\n\tchain DOCKER-INTERNAL {\n\t}\n\n\tchain FORWARD {\n\t\ttype filter hook forward priority filter; policy drop;\n\t\tcounter packets 0 bytes 0 jump DOCKER-USER\n\t\tcounter packets 0 bytes 0 jump DOCKER-FORWARD\n\t}\n\n\tchain DOCKER-USER {\n\t}\n}'
IP6_NAT=$'table ip6 nat {\n\tchain DOCKER {\n\t}\n\n\tchain PREROUTING {\n\t\ttype nat hook prerouting priority dstnat; policy accept;\n\t\tfib daddr type local counter packets 0 bytes 0 jump DOCKER\n\t}\n\n\tchain OUTPUT {\n\t\ttype nat hook output priority dstnat; policy accept;\n\t\tip6 daddr != ::1 fib daddr type local counter packets 0 bytes 0 jump DOCKER\n\t}\n}'
IP6_FILTER=$'table ip6 filter {\n\tchain DOCKER {\n\t}\n\n\tchain DOCKER-FORWARD {\n\t\tcounter packets 0 bytes 0 jump DOCKER-CT\n\t}\n\n\tchain DOCKER-CT {\n\t}\n\n\tchain FORWARD {\n\t\ttype filter hook forward priority filter; policy accept;\n\t\tcounter packets 0 bytes 0 jump DOCKER-USER\n\t\tcounter packets 0 bytes 0 jump DOCKER-FORWARD\n\t}\n\n\tchain DOCKER-USER {\n\t}\n}'
IP_RAW=$'table ip raw {\n\tchain PREROUTING {\n\t\ttype filter hook prerouting priority raw; policy accept;\n\t\tip daddr 192.0.2.5 iifname != "'$BR$'" counter packets 0 bytes 0 drop\n\t}\n}'
OPERATOR_FILTER=$'table ip filter {\n\tchain INPUT {\n\t\ttype filter hook input priority filter; policy accept;\n\t\ttcp dport 22 counter packets 0 bytes 0 accept\n\t}\n}'
EMPTY_MANGLE=$'table ip mangle {\n\tchain PREROUTING {\n\t\ttype filter hook prerouting priority mangle; policy accept;\n\t}\n}'
# Docker's ip filter + an operator INPUT rule in the same table (mixed: not attributable)
MIXED_FILTER="${IP_FILTER%\}}"$'\n\tchain INPUT {\n\t\ttype filter hook input priority filter; policy accept;\n\t\ttcp dport 22 counter packets 0 bytes 0 accept\n\t}\n}'

# mkfix <name> <active services, space-separated> -> fixture dir with the Docker host tables
mkfix() {
    local d="$SB/fx.$1"; mkdir -p "$d"
    printf '%s\n' "$NFTBAN_T" > "$d/t.ip.nftban"
    printf '%s\n' "$NFTBAN_T" | sed 's/table ip nftban/table ip6 nftban/' > "$d/t.ip6.nftban"
    printf '%s\n' "$IP_NAT" > "$d/t.ip.nat"
    printf '%s\n' "$IP_FILTER" > "$d/t.ip.filter"
    printf '%s\n' "$IP6_NAT" > "$d/t.ip6.nat"
    printf '%s\n' "$IP6_FILTER" > "$d/t.ip6.filter"
    printf '%s\n' "$IP_RAW" > "$d/t.ip.raw"
    printf '%s\n' "$2" > "$d/active"
    printf '%s\n' "ip nat runtime:docker" "ip filter runtime:docker" "ip6 nat runtime:docker" "ip6 filter runtime:docker" > "$d/classes"
    : > "$d/rec"
    printf '%s' "$d"
}

# run <lib root> <fixture dir> <args...> -> combined output + "RC=<n>"
run() {
    local root="$1" fix="$2"; shift 2
    # shellcheck disable=SC2016  # the child script is single-quoted on purpose
    env -i PATH="$SB/bin:/usr/bin:/bin" HOME="$SB" LANG=C.UTF-8 FIX="$fix" \
        NFTBAN_LIB_DIR="$root/cli/lib/nftban" NFTBAN_DATA_DIR="$fix/data" \
        NFTBAN_INSTALLER_BIN="$(if [[ -f "$fix/installer.missing" ]]; then echo "$SB/absent/nftban-installer"; else echo "$SB/bin/nftban-installer"; fi)" \
        bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        # shellcheck source=/dev/null
        source "$NFTBAN_LIB_DIR/core/nftban_firewall_conflicts.sh"
        # shellcheck source=/dev/null
        source "$NFTBAN_LIB_DIR/cli/cmd_health_analysis.sh"
        systemctl() {
            local IFS=" " verb="${1:-}" u="${!#}"
            case "$verb" in
                is-active|is-enabled) grep -qw -- "$u" "$FIX/active" ;;
                *) echo "SYSTEMCTL $*" >> "$FIX/rec" ;;
            esac
        }
        nftban_detect_panel() { echo none; }
        nftban_detect_distro() { echo debian; }
        nftban_detect_all_conflicts() { return 0; }
        nftban_nft_write() {
            # nft joins its argv into one command string: "ip mangle" as one word is valid.
            local IFS=" " v t f n
            echo "WRITE $*" >> "$FIX/rec"
            read -r v t f n <<<"$*"
            if [[ "$v $t" == "delete table" ]]; then rm -f "$FIX/t.$f.$n"; fi
            return 0
        }
        nftban_fw_conflicts() { if grep -qw fail2ban "$FIX/active"; then echo "fail2ban|running+boot|fail2ban"; fi; }
        nftban_fw_conflict_guide() { echo "GUIDE $1"; }
        rc=0
        nftban_health_cmd_conflicts "$@" || rc=$?
        echo "RC=$rc"
    ' _ "$@" 2>&1
}

count() { grep -cF -- "$1" <<<"$2" || true; }

check_suite() {
    local root="$1" d out
    # D1 — Docker host, detect only.
    d="$(mkfix d1 "")"
    out="$(run "$root" "$d")"
    if grep -qx "RC=0" <<<"$out" && [[ "$(count "container-runtime-managed (preserved)" "$out")" == 4 ]] \
       && ! grep -q "Run: nftban health conflicts --fix" <<<"$out" && grep -q "NO CONFLICTS DETECTED" <<<"$out"; then
        ok "D1 Docker host detect-only: rc 0, ip nat/ip filter/ip6 nat/ip6 filter reported Docker-managed, no --fix advice"
    else no "D1: $(tr '\n' '|' <<<"$out" | tail -c 900)"; fi

    # D2 — Docker host, --fix --yes: nothing to disable, nothing deleted.
    d="$(mkfix d2 "")"
    out="$(run "$root" "$d" --fix --yes)"
    if grep -qx "RC=0" <<<"$out" && ! grep -q "^WRITE" "$d/rec" && [[ -f "$d/t.ip.nat" && -f "$d/t.ip6.filter" ]] \
       && [[ "$(count "Cleaning ghost nftables tables..." "$out")" == 1 ]] && grep -q "Result: RESOLVED; exit 0" <<<"$out"; then
        ok "D2 Docker host --fix --yes: rc 0, no write, Docker tables kept, one ghost/hook pass, RESOLVED"
    else no "D2: rec=$(tr '\n' '|' < "$d/rec") out=$(tr '\n' '|' <<<"$out" | tail -c 900)"; fi
}

echo "=== conflicts_fix_exit_code_docker_v1241 (Y1-e) ==="
check_suite "$REPO"

# D3 — Docker host + active fail2ban (v1.242): --fix changes nothing, an empty table included.
d="$(mkfix d3 "docker fail2ban")"; printf '%s\n' "$EMPTY_MANGLE" > "$d/t.ip.mangle"; echo "ip mangle empty" >> "$d/classes"
out="$(run "$REPO" "$d" --fix --yes)"
if grep -qx "RC=1" <<<"$out" && [[ ! -s "$d/rec" && -f "$d/t.ip.mangle" ]] && grep -q "CONFLICTS DETECTED" <<<"$out" \
   && grep -q "Nothing was changed" <<<"$out" && grep -q "Conflicting firewalls: STILL PRESENT: fail2ban" <<<"$out" && grep -q "Result: NOT RESOLVED; exit 1" <<<"$out"; then
    ok "D3 fail2ban active -> no command, the empty table is kept, NOT RESOLVED, rc 1"
else no "D3: rec=$(tr '\n' '|' < "$d/rec") out=$(tr '\n' '|' <<<"$out" | tail -c 900)"; fi

# D4 — an empty ip mangle skeleton is still removed (removal set unchanged); Docker tables kept.
d="$(mkfix d4 "")"; printf '%s\n' "$EMPTY_MANGLE" > "$d/t.ip.mangle"; echo "ip mangle empty" >> "$d/classes"
out="$(run "$REPO" "$d" --fix --yes)"
if grep -qx "RC=0" <<<"$out" && grep -qx "WRITE delete table ip mangle" "$d/rec" \
   && [[ "$(grep -c '^WRITE' "$d/rec")" == 1 ]] && [[ -f "$d/t.ip.nat" && -f "$d/t.ip.filter" ]]; then
    ok "D4 empty ip mangle skeleton deleted (only write), Docker tables untouched, post-fix rc 0"
else no "D4: rec=$(tr '\n' '|' < "$d/rec") out=$(tr '\n' '|' <<<"$out" | tail -c 900)"; fi

# D9 — (v1.242) what 'ufw disable' leaves: jumps to empty chains, class "empty": no conflict, no --fix
# advice, not deleted; the same table with a real rule (class "foreign") stays unresolved.
UFW_LEFT=$'table ip filter {\n\tchain ufw-before-input {\n\t}\n\tchain INPUT {\n\t\ttype filter hook input priority filter; policy accept;\n\t\tcounter packets 1 bytes 1 jump ufw-before-input\n\t}\n}'
d="$(mkfix d9 "")"; printf '%s\n' "$UFW_LEFT" > "$d/t.ip.filter"; sed -i 's/^ip filter .*/ip filter empty/' "$d/classes"
out="$(run "$REPO" "$d")"; out2="$(run "$REPO" "$d" --fix)"; sed -i 's/^ip filter .*/ip filter foreign/' "$d/classes"; out3="$(run "$REPO" "$d")"
if grep -qx "RC=0" <<<"$out" && grep -q "ip filter: empty left-over" <<<"$out" && ! grep -q -- "--fix" <<<"$out" && grep -qx "RC=0" <<<"$out2" \
   && [[ -f "$d/t.ip.filter" ]] && ! grep -q "^WRITE" "$d/rec" && grep -qx "RC=1" <<<"$out3"; then
    ok "D9 the rest of ufw is no conflict and is kept; with a real rule rc 1"
else no "D9: $(tr '\n' '|' <<<"$out$out2" | tail -c 900)"; fi

# D5 — a populated NON-Docker ip filter stays an unresolved ghost.
d="$(mkfix d5 "")"; printf '%s\n' "$OPERATOR_FILTER" > "$d/t.ip.filter"; sed -i 's/^ip filter .*/ip filter foreign/' "$d/classes"
out="$(run "$REPO" "$d")"
out2="$(run "$REPO" "$d" --fix --yes)"
if grep -qx "RC=1" <<<"$out" && grep -q "✗ ip filter" <<<"$out" && grep -qx "RC=1" <<<"$out2" \
   && grep -q "Result: NOT RESOLVED; exit 1" <<<"$out2" && ! grep -q "^WRITE" "$d/rec" && [[ -f "$d/t.ip.filter" ]]; then
    ok "D5 populated operator ip filter: detect rc 1, --fix rc 1 NOT RESOLVED, preserved"
else no "D5: $(tr '\n' '|' <<<"$out2" | tail -c 900)"; fi

# D6 — Docker chains + an INPUT rule in the same table: not attributed.
d="$(mkfix d6 "")"; printf '%s\n' "$MIXED_FILTER" > "$d/t.ip.filter"; sed -i 's/^ip filter .*/ip filter foreign/' "$d/classes"
out="$(run "$REPO" "$d")"
if grep -qx "RC=1" <<<"$out" && grep -q "✗ ip filter" <<<"$out" && [[ "$(count "container-runtime-managed (preserved)" "$out")" == 3 ]]; then
    ok "D6 Docker chains + operator INPUT rule in one table -> not Docker-managed, rc 1"
else no "D6: $(tr '\n' '|' <<<"$out" | tail -c 900)"; fi

# D7 — a Docker table whose content cannot be read: unknown is never attributed (v1.241 C2:
# Detect reports it "unknown"; health says UNKNOWN and the verdict is INCOMPLETE, never clean).
d="$(mkfix d7 "")"; : > "$d/unreadable.ip.nat"; sed -i 's/^ip nat .*/ip nat unknown/' "$d/classes"
out="$(run "$REPO" "$d")"
if grep -qx "RC=1" <<<"$out" && grep -q "? ip nat: UNKNOWN" <<<"$out" && grep -q "CONFLICT CHECK INCOMPLETE" <<<"$out" \
   && ! grep -q "System is clean" <<<"$out"; then
    ok "D7 unreadable table content -> UNKNOWN, never attributed, INCOMPLETE, rc 1"
else no "D7: $(tr '\n' '|' <<<"$out" | tail -c 900)"; fi

# D10 — v1.241 C2: the classification cannot be obtained (installer binary missing, or it fails):
# every candidate table is UNKNOWN, the verdict INCOMPLETE, rc 1; nothing is runtime-managed.
for arm in missing fail; do
    d="$(mkfix "d10$arm" "")"; : > "$d/installer.$arm"
    out="$(run "$REPO" "$d")"
    if grep -qx "RC=1" <<<"$out" && [[ "$(count ": UNKNOWN (not classified)" "$out")" == 4 ]] \
       && [[ "$(count "container-runtime-managed (preserved)" "$out")" == 0 ]] && grep -q "CONFLICT CHECK INCOMPLETE" <<<"$out"; then
        ok "D10 installer classification $arm -> 4 tables UNKNOWN, INCOMPLETE, rc 1"
    else no "D10 $arm: $(tr '\n' '|' <<<"$out" | tail -c 900)"; fi
done

# D8 — the table list cannot be read: never a clean verdict.
d="$(mkfix d8 "")"; : > "$d/tables.fail"
out="$(run "$REPO" "$d")"
if grep -qx "RC=1" <<<"$out" && grep -q "CONFLICT CHECK INCOMPLETE" <<<"$out" && ! grep -q "System is clean" <<<"$out"; then
    ok "D8 nft list tables unreadable -> CONFLICT CHECK INCOMPLETE, rc 1 (not clean)"
else no "D8: $(tr '\n' '|' <<<"$out" | tail -c 900)"; fi

if [[ -n "${CONFLICTS_REF_ROOT:-}" ]]; then
    echo "--- negative control: reference tree $CONFLICTS_REF_ROOT (D1/D2 must FAIL) ---"
    p0=$PASS; f0=$FAIL
    check_suite "$CONFLICTS_REF_ROOT" >/dev/null   # counters only; the reference is EXPECTED to fail
    nf=$((FAIL - f0)); PASS=$p0; FAIL=$f0
    if [[ $nf -eq 2 ]]; then ok "negative control: D1 and D2 fail on the reference tree"
    else no "negative control: only $nf of 2 arms failed on the reference tree"; fi
fi

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
