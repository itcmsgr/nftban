#!/usr/bin/env bash
# =============================================================================
# NFTBan - the rebuild check of a large feed list (UPDATE-13)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="dsr-large-list-v1242-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="v1.242 UPDATE-13: the rebuild said 'feeds: UNAVAILABLE' on hosts with more than about 11,900 feed entries, because the list was one command argument (limit 128 KiB), and the comparison was quadratic (11,300 entries took 69 s). Runs the REAL nftban_dsr_verify with 0, 1, 11,300 and 100,000 entries, IPv4 and IPv6, against a generated kernel document (nft stub): full, one missing, none. Also: a file of a feed that is not enforced is not intended; a whitelisted entry is not missing; an undecidable authority is UNKNOWN. In-memory only, no firewall change."
# meta:ta.id="dsr_large_list_v1242_test"
# meta:ta.owner="firewall"
# meta:ta.module="derived-state-effective-intent"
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
# meta:inventory.files="cli/lib/nftban/lib/derived_state_reconcile.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/var/feeds" "$T/live"
export NFTBAN_LIB_DIR="$LIB_DIR" NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_DATA_DIR="$T/var"
export NFTBAN_CORE_BIN="$T/bin/nftban-core" T PATH="$T/bin:$PATH"

# nft: one file per set; no file = an empty set, "deny" = unreadable.
cat > "$T/bin/nft" <<'EOS'
#!/usr/bin/env bash
[[ "$*" == "-j list set "* ]] || exit 1
[[ -e "$T/live/deny" ]] && exit 1
if [[ -s "$T/live/$6" ]]; then cat "$T/live/$6"
else printf '{"nftables":[{"set":{"family":"%s","name":"%s","table":"nftban"}}]}\n' "$4" "$6"; fi
EOS
cat > "$T/bin/nftban-core" <<'EOS'
#!/usr/bin/env bash
[[ "$*" == "feeds effective" && ! -e "$T/undecidable" ]] || exit 1
echo '{"master":true,"enforced":["big"],"not_enabled":["old"]}'
EOS
chmod +x "$T/bin/nft" "$T/bin/nftban-core"

# gen <family> <entries> <missing in the kernel>: the feed file and the kernel set.
# Every second address, so nothing merges. All addresses are public; no traffic is sent.
gen() {
    python3 - "$T" "$1" "$2" "$3" <<'EOS'
import ipaddress, json, sys
t, fam, n, miss = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
base = int(ipaddress.ip_address("45.0.0.0" if fam == "4" else "2a00:1450::"))
ips = [str(ipaddress.ip_address(base + 2 * i)) for i in range(n)]
name = "blacklist_ipv" + fam
open(t + "/var/feeds/big.txt", "w").write("# test list\n" + "".join(i + "\n" for i in ips))
json.dump({"nftables": [{"metainfo": {}}, {"set": {"family": "ip" if fam == "4" else "ip6",
          "name": name, "table": "nftban", "elem": ips[miss:]}}]}, open(t + "/live/" + name, "w"))
EOS
}
# shellcheck source=/dev/null
source "${LIB_DIR}/lib/derived_state_reconcile.sh"
set +e
PLAN="producer=feeds
planned_state=RECONCILED"
expect() { # <label> <wanted state>
    local got t0=$SECONDS
    got="$(nftban_dsr_verify "$PLAN" 2>"$T/err")"
    [[ "$got" == "$2" ]] && ok "$1 -> $got ($((SECONDS-t0)) s; $(tail -n1 "$T/err"))" || bad "$1 -> '$got', expected $2 ($((SECONDS-t0)) s)"
    [[ $((SECONDS-t0)) -le 15 ]] || bad "$1 took $((SECONDS-t0)) s, more than 15 s"
}

for fam in 4 6; do
    rm -f "$T"/live/*
    echo "=== IPv$fam ==="
    gen "$fam" 0 0;          expect "0 entries" EMPTY
    gen "$fam" 1 0;          expect "1 entry, present" RECONCILED
    gen "$fam" 1 1;          expect "1 entry, absent" FAILED
    for n in 11300 100000; do
        gen "$fam" "$n" 0;    expect "$n entries, all present" RECONCILED
        gen "$fam" "$n" 1;    expect "$n entries, one absent" PARTIAL
        gen "$fam" "$n" "$n"; expect "$n entries, none present" FAILED
    done
done

echo "=== what is intended ==="
rm -f "$T"/live/*; gen 4 3 0
printf '45.9.9.9\n' > "$T/var/feeds/old.txt"
expect "the file of a feed that is not enforced does not count" RECONCILED
gen 4 3 1
printf '{"nftables":[{"set":{"family":"ip","name":"whitelist_ipv4","table":"nftban","elem":["45.0.0.0"]}}]}\n' > "$T/live/whitelist_ipv4"
expect "a whitelisted entry is not missing" RECONCILED
gen 4 3 2
expect "one whitelisted, one really missing" PARTIAL
echo garbage > "$T/live/whitelist_ipv4"
expect "entries missing and the whitelist unreadable" UNKNOWN
rm -f "$T/live/whitelist_ipv4"
printf '{"nftables":[{"set":{"family":"ip","name":"blacklist_ipv4","table":"nftban","elem":[{"elem":{"val":{"range":["45.0.0.0","45.0.0.9"]}}}]}}]}\n' > "$T/live/blacklist_ipv4"
expect "entries inside a wider kernel range" RECONCILED
: > "$T/undecidable"; expect "the feed authority cannot be decided" UNKNOWN; rm -f "$T/undecidable"
: > "$T/live/deny";   expect "the kernel cannot be read" UNKNOWN

echo
echo "=== dsr_large_list_v1242: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
