#!/usr/bin/env bash
# =============================================================================
# NFTBan - health conflicts: rootful Podman's inet netavark table is not a ghost (v1.241 F3)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="conflicts_health_netavark_table_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-14"
# meta:description="v1.241 F3 (owner GO QP3 2026-12-14). `nftban health conflicts` listed rootful Podman's `inet netavark` table as a GHOST table, printed CONFLICTS DETECTED with --fix advice and returned 1 on every Podman host. The table is now recognised by CONTENT (nftban_table_netavark_associated, the Y1-e Docker pattern) and reported as a Podman/Netavark-associated table (preserved), not counted in the verdict; deletion behaviour is unchanged. Sources the REAL cli/cmd_health_analysis.sh + core/nftban_firewall_conflicts.sh + core/nftban_table_classify.sh in a child bash under set -Eeuo pipefail and IFS=$'\\n\\t'. Stubs: a PATH `nft` serving per-table text fixtures taken from a real Podman 5.7.0 / netavark 1.16.1 host (documentation addresses 198.51.100.0/24 and 2001:db8:a1::/64 only), systemctl from an ACTIVE list, nftban_nft_write that RECORDS and removes the fixture, backup and removers recording only. Arms: P1 Podman host detect-only rc 0, table reported associated, no --fix advice; P2 --fix --yes rc 0, no write, table kept; P3 an extra INPUT drop rule -> unattributed, rc 1, 'Unattributed foreign nft tables found'; P4 --fix on P3 -> NOT RESOLVED rc 1, no write (no expanded deletion); P5 table content unreadable -> not attributed; P6 an extra non-netavark chain; P7 a set; P8 an INPUT chain with policy drop; P9 the same content as `ip netavark` (family check) -> all not attributed, rc 1; P10 Docker + netavark tables together -> both preserved, rc 0. With NETAVARK_REF_ROOT=<older tree> P1/P2 must FAIL there (negative control). In-memory/hermetic, documentation IPs, no traffic/firewall change."
# meta:input="cli/lib/nftban/cli/cmd_health_analysis.sh, cli/lib/nftban/core/nftban_firewall_conflicts.sh, cli/lib/nftban/core/nftban_table_classify.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,cp,mkdir,grep,sed"
# meta:inventory.files="cli/lib/nftban/cli/cmd_health_analysis.sh,cli/lib/nftban/core/nftban_firewall_conflicts.sh,cli/lib/nftban/core/nftban_table_classify.sh"
# meta:inventory.binaries="bash,mktemp,cp,mkdir,grep,sed"
# meta:inventory.env_vars="NETAVARK_REF_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="conflicts_health_netavark_table_v1241_test"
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

# v1.241 C2 (merged with F3): tables other than `inet netavark` are classified by
# `nftban-installer --detect-external --json` (extfw.Detect). Stub as in the Y1-e test: the classes
# are the lines "<family> <name> <class>" of $FIX/classes.
cat > "$SB/bin/nftban-installer" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == "--detect-external" ]] || exit 2
printf '{"verdict":"coexistence","result":{"tables":['
sep=""
while read -r f n c; do
    [[ -n "${f:-}" ]] || continue
    printf '%s{"table":"%s %s","class":"%s"}' "$sep" "$f" "$n" "$c"; sep=","
done < "$FIX/classes"
printf ']}}\n'
STUB
chmod 0755 "$SB/bin/nftban-installer"

# --- fixture: `nft list table inet netavark` from a real Podman 5.7.0 / netavark 1.16.1 host ----
# (network 198.51.100.0/24 + 2001:db8:a1::/64, one container publishing 8090 -> 80)
read -r -d '' NETAVARK <<'NV' || true
table inet netavark {
	chain INPUT {
		type filter hook input priority filter; policy accept;
		ip saddr 198.51.100.0/24 meta l4proto { tcp, udp } th dport 53 accept
		ip6 saddr 2001:db8:a1::/64 meta l4proto { tcp, udp } th dport 53 accept
	}

	chain FORWARD {
		type filter hook forward priority filter; policy accept;
		ct state invalid drop
		jump NETAVARK-ISOLATION-1
		ip daddr 198.51.100.0/24 ct state established,related accept
		ip saddr 198.51.100.0/24 accept
		ip6 daddr 2001:db8:a1::/64 ct state established,related accept
		ip6 saddr 2001:db8:a1::/64 accept
	}

	chain POSTROUTING {
		type nat hook postrouting priority srcnat; policy accept;
		meta mark & 0x00002000 == 0x00002000 masquerade
		ip saddr 198.51.100.0/24 jump nv_c1e78134_198_51_100_0_nm24
		ip6 saddr 2001:db8:a1::/64 jump nv_c1e78134_2001-db8-a1--_nm64
	}

	chain PREROUTING {
		type nat hook prerouting priority dstnat; policy accept;
		fib daddr type local jump NETAVARK-HOSTPORT-DNAT
	}

	chain OUTPUT {
		type nat hook output priority dstnat; policy accept;
		fib daddr type local jump NETAVARK-HOSTPORT-DNAT
	}

	chain NETAVARK-HOSTPORT-DNAT {
		tcp dport 8090 jump nv_c1e78134_198_51_100_0_nm24_dnat
		tcp dport 8090 jump nv_c1e78134_2001-db8-a1--_nm64_dnat
	}

	chain NETAVARK-HOSTPORT-SETMARK {
		meta mark set meta mark | 0x00002000
	}

	chain NETAVARK-ISOLATION-1 {
	}

	chain NETAVARK-ISOLATION-2 {
	}

	chain NETAVARK-ISOLATION-3 {
		oifname "podman1" drop
		jump NETAVARK-ISOLATION-2
	}

	chain nv_c1e78134_198_51_100_0_nm24 {
		ip daddr 198.51.100.0/24 accept
		ip daddr != 224.0.0.0/4 masquerade
	}

	chain nv_c1e78134_2001-db8-a1--_nm64 {
		ip6 daddr 2001:db8:a1::/64 accept
		ip6 daddr != ::/8 masquerade
	}

	chain nv_c1e78134_198_51_100_0_nm24_dnat {
		ip saddr 198.51.100.0/24 tcp dport 8090 jump NETAVARK-HOSTPORT-SETMARK
		ip saddr 127.0.0.1 tcp dport 8090 jump NETAVARK-HOSTPORT-SETMARK
		tcp dport 8090 dnat ip to 198.51.100.2:80
	}

	chain nv_c1e78134_2001-db8-a1--_nm64_dnat {
		ip6 saddr 2001:db8:a1::/64 tcp dport 8090 jump NETAVARK-HOSTPORT-SETMARK
		tcp dport 8090 dnat ip6 to [2001:db8:a1::2]:80
	}
}
NV
NFTBAN_T=$'table ip nftban {\n\tchain input {\n\t\ttype filter hook input priority filter; policy drop;\n\t\ttcp dport 22 accept\n\t}\n}'
# a Docker iptables-nft ip nat table (for P10), shaped as in the Y1-e test
IP_NAT=$'table ip nat {\n\tchain DOCKER {\n\t\tiifname != "br-0123456789ab" tcp dport 8080 counter packets 0 bytes 0 dnat to 192.0.2.5:80\n\t}\n\n\tchain PREROUTING {\n\t\ttype nat hook prerouting priority dstnat; policy accept;\n\t\tfib daddr type local counter packets 8 bytes 480 jump DOCKER\n\t}\n}'

# variants: an operator rule in netavark's INPUT; a foreign chain; a set; INPUT policy drop
NV_INPUT_RULE="$(sed 's|^\t\tip6 saddr 2001:db8:a1::/64 meta l4proto { tcp, udp } th dport 53 accept$|&\n\t\ttcp dport 22 drop|' <<<"$NETAVARK")"
NV_FOREIGN_CHAIN="${NETAVARK%\}}"$'\tchain OPERATOR-BLOCK {\n\t\tip saddr 192.0.2.9 drop\n\t}\n}'
NV_SET="$(sed 's|^table inet netavark {$|&\n\tset blocked {\n\t\ttype ipv4_addr\n\t}\n|' <<<"$NETAVARK")"
NV_POLICY_DROP="$(sed '0,/type filter hook input priority filter; policy accept;/s//type filter hook input priority filter; policy drop;/' <<<"$NETAVARK")"

# mkfix <name> <netavark table text> [family] -> fixture dir: nftban tables + the given table
mkfix() {
    local d="$SB/fx.$1" fam="${3:-inet}"; mkdir -p "$d"
    printf '%s\n' "$NFTBAN_T" > "$d/t.ip.nftban"
    printf '%s\n' "$NFTBAN_T" | sed 's/table ip nftban/table ip6 nftban/' > "$d/t.ip6.nftban"
    printf '%s\n' "$2" | sed "s/^table inet netavark/table $fam netavark/" > "$d/t.$fam.netavark"
    : > "$d/active"; : > "$d/rec"; : > "$d/classes"
    printf '%s' "$d"
}
# run <lib root> <fixture dir> <args...> -> combined output + "RC=<n>"
run() {
    local root="$1" fix="$2"; shift 2
    # shellcheck disable=SC2016  # the child script is single-quoted on purpose
    env -i PATH="$SB/bin:/usr/bin:/bin" HOME="$SB" LANG=C.UTF-8 FIX="$fix" \
        NFTBAN_LIB_DIR="$root/cli/lib/nftban" NFTBAN_DATA_DIR="$fix/data" NFTBAN_INSTALLER_BIN="$SB/bin/nftban-installer" \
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
                *) return 0 ;;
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
        _nftban_conflicts_backup() {
            if [[ -f "$FIX/backup.fail" ]]; then echo "backup refused (test)" >&2; return 1; fi
            echo "BACKUP $*" >> "$FIX/rec"; return 0
        }
        nftban_remove_fail2ban() {
            echo "DISABLE fail2ban" >> "$FIX/rec"
            sed -i "s/\bfail2ban\b//" "$FIX/active"
            return 0
        }
        rc=0
        nftban_health_cmd_conflicts "$@" || rc=$?
        echo "RC=$rc"
    ' _ "$@" 2>&1
}

count() { grep -cF -- "$1" <<<"$2" || true; }

ASSOC="Podman/Netavark-associated table (preserved)"

check_suite() {
    local root="$1" d out
    # P1 — Podman host, detect only.
    d="$(mkfix p1 "$NETAVARK")"
    out="$(run "$root" "$d")"
    if grep -qx "RC=0" <<<"$out" && [[ "$(count "$ASSOC" "$out")" == 1 ]] && grep -q "● inet netavark" <<<"$out" \
       && ! grep -q "Run: nftban health conflicts --fix" <<<"$out" && grep -q "NO CONFLICTS DETECTED" <<<"$out" \
       && grep -q "Podman/Netavark-associated tables: 1 (preserved)" <<<"$out"; then
        ok "P1 Podman host detect-only: rc 0, inet netavark reported associated (preserved), no --fix advice"
    else no "P1: $(tr '\n' '|' <<<"$out" | tail -c 900)"; fi

    # P2 — Podman host, --fix --yes: nothing deleted.
    d="$(mkfix p2 "$NETAVARK")"
    out="$(run "$root" "$d" --fix --yes)"
    if grep -qx "RC=0" <<<"$out" && ! grep -q "^WRITE" "$d/rec" && [[ -f "$d/t.inet.netavark" ]] \
       && grep -q "Result: RESOLVED; exit 0" <<<"$out" \
       && grep -q "Podman/Netavark-associated tables: 1 (netavark's own NAT/filter rules; preserved, not a conflict)" <<<"$out"; then
        ok "P2 Podman host --fix --yes: rc 0, no write, inet netavark kept, RESOLVED"
    else no "P2: rec=$(tr '\n' '|' < "$d/rec") out=$(tr '\n' '|' <<<"$out" | tail -c 900)"; fi
}

echo "=== conflicts_health_netavark_table_v1241 (F3) ==="
check_suite "$REPO"

# P3 — an operator rule in netavark's INPUT chain: an enforcement change, not attributed.
d="$(mkfix p3 "$NV_INPUT_RULE")"
out="$(run "$REPO" "$d")"
if grep -qx "RC=1" <<<"$out" && grep -q "✗ inet netavark" <<<"$out" && [[ "$(count "$ASSOC" "$out")" == 0 ]] \
   && grep -q "Unattributed foreign nft tables found." <<<"$out" && grep -q "Run: nftban health conflicts --fix" <<<"$out"; then
    ok "P3 netavark + operator INPUT drop rule -> unattributed, rc 1, 'Unattributed foreign nft tables found'"
else no "P3: $(tr '\n' '|' <<<"$out" | tail -c 900)"; fi

# P4 — --fix on P3: no expanded deletion; the table stays and the verdict stays NOT RESOLVED.
out="$(run "$REPO" "$d" --fix --yes)"
if grep -qx "RC=1" <<<"$out" && grep -q "Result: NOT RESOLVED; exit 1" <<<"$out" && ! grep -q "^WRITE" "$d/rec" \
   && [[ -f "$d/t.inet.netavark" ]]; then
    ok "P4 --fix on an unattributed netavark table: rc 1 NOT RESOLVED, no write, table kept"
else no "P4: rec=$(tr '\n' '|' < "$d/rec") out=$(tr '\n' '|' <<<"$out" | tail -c 900)"; fi

# P5..P9 — never attributed.
p_not() {
    local id="$1" what="$2" d out; d="$3"
    out="$(run "$REPO" "$d")"
    if grep -qx "RC=1" <<<"$out" && grep -q "✗ $4 netavark" <<<"$out" && [[ "$(count "$ASSOC" "$out")" == 0 ]]; then
        ok "$id $what -> not attributed, rc 1"
    else no "$id: $(tr '\n' '|' <<<"$out" | tail -c 900)"; fi
}
d="$(mkfix p5 "$NETAVARK")"; : > "$d/unreadable.inet.netavark"
p_not P5 "table content unreadable" "$d" inet
p_not P6 "extra non-netavark chain" "$(mkfix p6 "$NV_FOREIGN_CHAIN")" inet
p_not P7 "a set in the table" "$(mkfix p7 "$NV_SET")" inet
p_not P8 "INPUT base chain with policy drop" "$(mkfix p8 "$NV_POLICY_DROP")" inet
p_not P9 "same content as ip netavark (family)" "$(mkfix p9 "$NETAVARK" ip)" ip

# P10 — Docker and Podman tables together: both preserved.
d="$(mkfix p10 "$NETAVARK")"; printf '%s\n' "$IP_NAT" > "$d/t.ip.nat"; echo "ip nat runtime:docker" > "$d/classes"
out="$(run "$REPO" "$d")"
if grep -qx "RC=0" <<<"$out" && [[ "$(count "$ASSOC" "$out")" == 1 ]] && [[ "$(count "container-runtime-managed (preserved)" "$out")" == 1 ]] \
   && grep -q "Docker/Podman tables: not a conflict" <<<"$out"; then
    ok "P10 Docker ip nat + inet netavark -> both preserved, rc 0"
else no "P10: $(tr '\n' '|' <<<"$out" | tail -c 900)"; fi

if [[ -n "${NETAVARK_REF_ROOT:-}" ]]; then
    echo "--- negative control: reference tree $NETAVARK_REF_ROOT (P1/P2 must FAIL) ---"
    p0=$PASS; f0=$FAIL
    check_suite "$NETAVARK_REF_ROOT" >/dev/null   # counters only; the reference is EXPECTED to fail
    nf=$((FAIL - f0)); PASS=$p0; FAIL=$f0
    if [[ $nf -eq 2 ]]; then ok "negative control: P1 and P2 fail on the reference tree"
    else no "negative control: only $nf of 2 arms failed on the reference tree"; fi
fi

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
