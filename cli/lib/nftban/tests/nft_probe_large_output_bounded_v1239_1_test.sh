#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.239.1 PERF — nft probe empty-output test is bounded on large output
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nft_probe_large_output_bounded_v1239_1_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="PERF-NFT-PROBE-WHITESPACE-SUBSTITUTION-17S-PER-MAINTENANCE-RUN (v1.239.1 candidate). lib/nft_probe.sh tested 'did nft print anything' with [[ -z ${_out//[[:space:]]/} ]], which builds a whitespace-stripped copy of the WHOLE nft listing (cost grows super-linearly with size). Now the bounded predicate nftban_has_non_whitespace (lib/shell_predicates.sh) is used, loaded by the soft-source + byte-identical fallback pair. Drives the REAL entries nftban_nft_probe_set and nftban_nft_probe_table under the CLI's set -Eeuo pipefail and IFS=$'\\n\\t', with a fake nft on PATH that prints a GENERATED listing of >= 250 KB (documentation addresses only; nft's own tab/newline layout). Asserts the verdict (PRESENT for a set at the end of the listing, ABSENT for a missing set, PRESENT table) AND a time bound per call (< 5 s default, NFT_PROBE_BOUND_MS; prints the measured ms). Empty and whitespace-only output stay fail-closed: CANNOT_READ / EMPTY_OUTPUT_NO_ABSENCE_PROOF. Also run with the lib file absent (fallback definition): same verdicts. Hermetic: no real nft, no root."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,date"
# meta:inventory.files="cli/lib/nftban/lib/nft_probe.sh,cli/lib/nftban/lib/shell_predicates.sh"
# meta:inventory.binaries=""
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="nft_probe_large_output_bounded_v1239_1_test"
# meta:ta.owner="firewall"
# meta:ta.module="nft-probe"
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
LIBDIR="$ROOT/cli/lib/nftban"
PASS=0; FAIL=0
ok(){ printf '  ✓ %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  ✗ %s — %s\n' "$1" "${2:-}"; FAIL=$((FAIL+1)); }
# Per-call bound. Measured on lab4 (2 vCPU) with this fixture: fixed code 132–285 ms per call,
# v1.239.0 / origin/main 9544de95 ~30 s for ONE set probe. 5 s keeps a wide margin on a busy CI
# runner (a tight wall-clock budget is itself a flake source) while still failing the old code.
BOUND_MS="${NFT_PROBE_BOUND_MS:-5000}"

[[ -f "$LIBDIR/lib/nft_probe.sh" ]] || { echo "PRECONDITION: nft_probe.sh missing"; exit 2; }
W="$(mktemp -d)"; trap 'rm -rf -- "${W:?}"' EXIT
mkdir -p "$W/bin"

# Generated `nft list sets ip` listing, >= 250 KB, documentation addresses only, with nft's
# layout (tabs, element lines wrapped). The set the probe looks for is LAST.
gen_sets(){
    local s i a
    printf 'table ip nftban {\n'
    for ((s = 0; s < 40; s++)); do
        printf '\tset fixture_%03d {\n\t\ttype ipv4_addr\n\t\tflags interval\n\t\telements = { ' "$s"
        for a in 192.0.2 198.51.100 203.0.113; do
            for ((i = 1; i < 255; i++)); do
                printf '%s.%d, ' "$a" "$i"
                (( i % 6 == 0 )) && printf '\n\t\t\t     '
            done
        done
        printf '192.0.2.255 }\n\t}\n'
    done
    printf '\tset blacklist_ipv4 {\n\t\ttype ipv4_addr\n\t\tflags interval\n\t\telements = { 192.0.2.1 }\n\t}\n}\n'
}
gen_tables(){ local i; for ((i = 0; i < 12000; i++)); do printf 'table ip fixture_%05d\n' "$i"; done; printf 'table ip nftban\n'; }
gen_sets > "$W/sets.txt"; gen_tables > "$W/tables.txt"
printf '' > "$W/empty.txt"; printf ' \n\t\n   \n' > "$W/ws.txt"
sz=$(wc -c < "$W/sets.txt"); tz=$(wc -c < "$W/tables.txt")
(( sz >= 250000 && tz >= 250000 )) && ok "F0 fixtures: list sets $sz bytes, list tables $tz bytes (>= 250 KB, documentation IPs)" \
    || no "F0 fixture size" "sets=$sz tables=$tz"

cat > "$W/bin/nft" <<'EOF'
#!/bin/bash
# fake nft: serves the fixture named in FAKE_NFT_MODE (sets|tables|empty|ws) and exits 0
case "${FAKE_NFT_MODE:-sets}" in
  empty) f=empty.txt ;; ws) f=ws.txt ;;
  *) case "$*" in *"list tables"*) f=tables.txt ;; *) f=sets.txt ;; esac ;;
esac
cat "$FAKE_NFT_DIR/$f"
EOF
chmod 0755 "$W/bin/nft"

# One probe call through the real library, under the CLI's strict mode and IFS.
# Prints "<verdict>|<class>|<rc>|<ms>".
probe(){  # probe <libdir> <mode> <kind: set|table> [set-name]
    env PATH="$W/bin:$PATH" FAKE_NFT_DIR="$W" FAKE_NFT_MODE="$2" NFTBAN_LIB_DIR="$1" \
        NFTBAN_PROBE_LIB="$LIBDIR/lib/nft_probe.sh" KIND="$3" SETNAME="${4:-blacklist_ipv4}" \
        bash -c 'set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'
            source "$NFTBAN_PROBE_LIB"
            t0=$(date +%s%N); rc=0
            if [[ "$KIND" == set ]]; then nftban_nft_probe_set ip nftban "$SETNAME" test || rc=$?
            else nftban_nft_probe_table ip nftban test || rc=$?; fi
            t1=$(date +%s%N)
            printf "%s|%s|%s|%s\n" "$NFTBAN_NFT_PROBE_VERDICT" "$NFTBAN_NFT_PROBE_CLASS" "$rc" "$(( (t1 - t0) / 1000000 ))"' 2>&1 | tail -1
}
check(){  # check <id> <result> <want verdict> [<want class>] [timed]
    local id="$1" r="$2" wv="$3" wc="${4:-}" timed="${5:-}" v c rc ms
    IFS='|' read -r v c rc ms <<<"$r"
    if [[ "$v" == "$wv" && ( -z "$wc" || "$c" == "$wc" ) ]]; then
        if [[ -n "$timed" ]]; then
            (( ms < BOUND_MS )) && ok "$id verdict $v in ${ms} ms (< ${BOUND_MS} ms)" \
                || no "$id time bound" "verdict $v correct but took ${ms} ms (>= ${BOUND_MS} ms)"
        else ok "$id verdict $v${c:+ / $c} (rc $rc)"; fi
    else no "$id verdict" "got '$r', want $wv${wc:+/$wc}"; fi
}

for variant in lib fallback; do
    if [[ $variant == lib ]]; then L="$LIBDIR"; label="shell_predicates.sh loaded"
    else L="$W/nolib"; label="lib absent → fallback definition"; fi
    echo "== $label =="
    check "P1[$variant] set at the end of a large listing" "$(probe "$L" sets set blacklist_ipv4)" PRESENT "" timed
    check "P2[$variant] set missing from a large listing"  "$(probe "$L" sets set no_such_set)"   ABSENT  "" timed
    check "P3[$variant] table in a large listing"          "$(probe "$L" sets table)"             PRESENT "" timed
    check "E1[$variant] set probe, empty output"           "$(probe "$L" empty set)"  CANNOT_READ EMPTY_OUTPUT_NO_ABSENCE_PROOF
    check "E2[$variant] set probe, whitespace-only output" "$(probe "$L" ws set)"     CANNOT_READ EMPTY_OUTPUT_NO_ABSENCE_PROOF
    check "E3[$variant] table probe, empty output"         "$(probe "$L" empty table)" CANNOT_READ EMPTY_OUTPUT_NO_ABSENCE_PROOF
    check "E4[$variant] table probe, whitespace-only"      "$(probe "$L" ws table)"    CANNOT_READ EMPTY_OUTPUT_NO_ABSENCE_PROOF
done

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
