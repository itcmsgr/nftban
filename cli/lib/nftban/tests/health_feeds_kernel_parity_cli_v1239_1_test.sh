#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.239.1 O1 — "feeds enforced, kernel blacklist set empty" is shown by
# `nftban health`, `nftban health check` and `nftban health json`
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_feeds_kernel_parity_cli_v1239_1_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="v1.239.1 O1 (v1.239.0 RC R1/R2: with both feed blacklist sets emptied, no CRITICAL appeared in `nftban health`, `health check` or `health json`; the #1579 judgment lived only in `health diagnostics`, while those three commands run the Go validator). REAL CLI ENTRYPOINT on a lab host as root, inside a network namespace: the host's nftban ruleset is copied into the netns (the host firewall is never changed) and its blacklist_ipv4/6 sets are flushed there; the real dispatcher cli/sbin/nftban (set -Eeuo pipefail, its own IFS) runs with NFTBAN_LIB_DIR = a copy of this tree whose bin/ holds nftban-validate built from this tree and a stub nftban-core answering `feeds effective` with 2 enforced feeds (the validator asks its sibling binary). C1 `nftban health`, C2 `nftban health check`: the finding text and 'nftban sync', non-zero exit; C3 `nftban health json`: a VAL-FEEDS-001 error finding. N1 control: one element in blacklist_ipv4 → no VAL-FEEDS-001. Needs NFTBAN_TEST_GO (go binary) or NFTBAN_TEST_VALIDATOR (prebuilt nftban-validate)."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure, 2 precondition missing"
# meta:depends="bash,ip,nft,jq,go(or prebuilt validator)"
# meta:inventory.files="cli/sbin/nftban,cli/lib/nftban/cli/cmd_health.sh,internal/validator/module_health.go,cmd/nftban-validate/main.go"
# meta:inventory.binaries="ip,nft,jq"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_TEST_GO,NFTBAN_TEST_VALIDATOR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network="netns only"
# meta:inventory.privileges="root"
# meta:ta.id="health_feeds_kernel_parity_cli_v1239_1_test"
# meta:ta.owner="health"
# meta:ta.module="feeds-kernel-parity"
# meta:ta.execution_class="ROOT_LAB"
# meta:ta.gate="lab-manual"
# meta:ta.hermetic="false"
# meta:ta.requires_root="true"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="true"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ printf '  ✓ %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  ✗ %s — %s\n' "$1" "${2:-}"; FAIL=$((FAIL+1)); }
MSG='Feeds are enabled but the kernel blacklist set is empty'

[[ $EUID -eq 0 ]] || { echo "PRECONDITION: needs root (netns)"; exit 2; }
for b in ip nft jq; do command -v "$b" >/dev/null || { echo "PRECONDITION: $b missing"; exit 2; }; done
nft list table ip nftban >/dev/null 2>&1 || { echo "PRECONDITION: host has no ip nftban table to copy"; exit 2; }

W="$(mktemp -d /tmp/nftban-o1.XXXXXX)"; NS="nfbo1$$"
cleanup(){ ip netns del "$NS" 2>/dev/null; rm -rf -- "${W:?}"; }
trap cleanup EXIT

# Sandbox lib = this tree's shell lib + bin/{nftban-validate (built from this tree), nftban-core stub}.
cp -a "$ROOT/cli/lib/nftban" "$W/lib"; mkdir -p "$W/lib/bin"
if [[ -n "${NFTBAN_TEST_VALIDATOR:-}" && -x "${NFTBAN_TEST_VALIDATOR}" ]]; then
    cp "$NFTBAN_TEST_VALIDATOR" "$W/lib/bin/nftban-validate"
elif [[ -n "${NFTBAN_TEST_GO:-}" && -x "${NFTBAN_TEST_GO}" ]]; then
    ( cd "$ROOT" && "$NFTBAN_TEST_GO" build -o "$W/lib/bin/nftban-validate" ./cmd/nftban-validate ) \
        || { echo "PRECONDITION: validator build failed"; exit 2; }
else
    echo "PRECONDITION: set NFTBAN_TEST_GO or NFTBAN_TEST_VALIDATOR"; exit 2
fi
cat > "$W/lib/bin/nftban-core" <<'EOF'
#!/bin/bash
# stub: the feed authority answers "2 feeds enforced"; anything else is not served here
if [[ "${1:-}" == feeds && "${2:-}" == effective ]]; then
  echo '{"enforced":["tor_exits","spamhaus_drop"],"master":true,"state":"CONSISTENT"}'; exit 0
fi
exit 1
EOF
chmod 0755 "$W/lib/bin/nftban-core"

# The host ruleset, copied into a netns; the host firewall is only read.
nft list ruleset > "$W/ruleset.nft" || { echo "PRECONDITION: cannot read host ruleset"; exit 2; }
ip netns add "$NS" || { echo "PRECONDITION: ip netns add failed"; exit 2; }
ip netns exec "$NS" nft -f "$W/ruleset.nft" || { echo "PRECONDITION: ruleset does not load in the netns"; exit 2; }
ip netns exec "$NS" nft flush set ip nftban blacklist_ipv4
ip netns exec "$NS" nft flush set ip6 nftban blacklist_ipv6 2>/dev/null || true

cli(){ ip netns exec "$NS" env NFTBAN_LIB_DIR="$W/lib" bash "$ROOT/cli/sbin/nftban" "$@" 2>&1; }

echo "== O1: real CLI entrypoint, netns copy with both feed sets empty =="
for sub in "" "check"; do
    out="$(cli health ${sub:+"$sub"})"; rc=$?
    if [[ -z "$sub" ]]; then id=C1; else id=C2; fi
    label="nftban health${sub:+ $sub}"
    if [[ "$out" == *"$MSG"* && "$out" == *"nftban sync"* && $rc -ne 0 ]]; then
        ok "$id $label shows the finding and the next command (rc $rc)"
    else no "$id $label" "rc=$rc; finding missing: $(grep -iE 'feed|blacklist' <<<"$out" | head -3)"; fi
done
js="$(cli health json)"
code="$(jq -r '[.findings[]? | select(.code=="VAL-FEEDS-001") | .severity] | first // empty' <<<"$js" 2>/dev/null)"
[[ "$code" == error ]] && ok "C3 nftban health json: VAL-FEEDS-001 severity error" \
    || no "C3 nftban health json" "VAL-FEEDS-001 not found (got '${code}'); codes: $(jq -r '[.findings[]?.code]|join(",")' <<<"$js" 2>/dev/null)"

echo "== N: control — one element in blacklist_ipv4 =="
ip netns exec "$NS" nft add element ip nftban blacklist_ipv4 '{ 192.0.2.1 }'
js="$(cli health json)"
n="$(jq -r '[.findings[]? | select(.code=="VAL-FEEDS-001")] | length' <<<"$js" 2>/dev/null)"
[[ "$n" == 0 ]] && ok "N1 a non-empty feed set gives no VAL-FEEDS-001" || no "N1 false alarm" "count=$n"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
