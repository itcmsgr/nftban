#!/usr/bin/env bash
# =============================================================================
# NFTBan - exporter vs kernel parity + exporter AVC check (v1.239.1 B3/O2, RC row)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="exporter_kernel_parity_v1239_1"
# meta:type="tool"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="RC row for v1.239.1 B3+O2 (owner 2026-12-03: one scheduled exporter cycle on SELinux Enforcing must produce fresh metrics that match an independent read of the same kernel sets and rules, and the exporter lock-fd AVC flood must stop). Runs on a host with the INSTALLED package: starts the real nftban-unified-exporter.service once (the unit the timer starts), waits for it, then compares /var/cache/nftban/metrics.cache and metrics/combined.json with its own nft -j reads (rule objects of the whole ruleset, rules of the nftban tables, elements of blacklist/whitelist ipv4/ipv6), and counts AVC records since the start that name exporter.lock or nft_writers.lock or come from comm=nft/ip/hostname. A set count may move between the exporter's read and this one on a busy host: a mismatch is re-read once and reported with both values. Read-only except starting the exporter unit once."
# meta:input="installed nftban package; root"
# meta:output="PASS/FAIL lines; exit 0 all-pass, 1 any FAIL, 2 precondition"
# meta:depends="bash,systemctl,nft,jq,ausearch(EL; optional elsewhere)"
# meta:inventory.files="/var/cache/nftban/metrics.cache,/var/cache/nftban/metrics/combined.json"
# meta:inventory.binaries="systemctl,nft,jq,ausearch"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units="nftban-unified-exporter.service"
# meta:inventory.network=""
# meta:inventory.privileges="root"
set -uo pipefail
PASS=0; FAIL=0
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s%s\n' "$1" "${2:+ — $2}"; FAIL=$((FAIL+1)); }
[[ $EUID -eq 0 ]] || { echo "PRECONDITION: run as root"; exit 2; }
for t in systemctl nft jq; do command -v "$t" >/dev/null || { echo "PRECONDITION: $t missing"; exit 2; }; done

CACHE=/var/cache/nftban/metrics.cache
JSON=/var/cache/nftban/metrics/combined.json
UNIT=nftban-unified-exporter.service

echo "== host: $(hostname) | $(. /etc/os-release; echo "$PRETTY_NAME") | kernel $(uname -r)"
command -v getenforce >/dev/null && echo "== SELinux: $(getenforce); module: $(semodule -l 2>/dev/null | awk '$1=="nftban"{print $2}')"
echo "== package: $(rpm -q nftban-core 2>/dev/null || dpkg-query -W -f='${Package} ${Version}\n' nftban-core 2>/dev/null)"

T0_EPOCH=$(date +%s); T0=$(date '+%m/%d/%Y %H:%M:%S')
sleep 1
echo "== starting $UNIT once (the unit the timer starts)"
systemctl start "$UNIT"; src=$?
for _ in $(seq 1 120); do [[ "$(systemctl show -p ActiveState --value "$UNIT")" =~ ^(inactive|failed)$ ]] && break; sleep 1; done
res=$(systemctl show -p Result --value "$UNIT"); nnp=$(systemctl show -p NoNewPrivileges --value "$UNIT")
[[ $src -eq 0 && "$res" == success ]] && ok "E1 $UNIT run: Result=success (NoNewPrivileges=$nnp)" || no "E1 exporter run" "start rc=$src Result=$res"
c_age=$(( $(date +%s) - $(stat -c %Y "$CACHE" 2>/dev/null || echo 0) ))
[[ -f "$CACHE" && $(stat -c %Y "$CACHE") -ge $T0_EPOCH ]] && ok "E2 metrics.cache fresh (written by this run, age ${c_age}s)" || no "E2 metrics.cache not written by this run" "age ${c_age}s"
if [[ -f "$JSON" ]] && jq empty "$JSON" 2>/dev/null; then ok "E3 combined.json valid JSON"; else no "E3 combined.json missing/invalid"; fi

# ---- independent kernel reads ----
kernel_rules(){ nft -j -t list ruleset 2>/dev/null | jq -r '[.nftables[]? | select(has("rule")) | .rule] as $r | "\($r|length) \([$r[]|select(.table=="nftban")]|length)"'; }
kernel_set(){ nft -j list set "$1" nftban "$2" 2>/dev/null | jq -r '[.nftables[]? | select(has("set")) | .set.elem // [] | length] | add // 0'; }
prom(){ awk -v k="$1" '$1==k{print $2}' "$CACHE" 2>/dev/null | head -1; }

read -r k_total k_nftban < <(kernel_rules)
p_total=$(prom nftban_nft_rules_total)
j_total=$(jq -r '.. | objects | select(has("rules_by_table")) | .rules_total' "$JSON" 2>/dev/null | head -1)
j_nftban=$(jq -r '.. | objects | select(has("rules_by_table")) | .rules_by_table.nftban' "$JSON" 2>/dev/null | head -1)
[[ "$p_total" == "$k_total" ]] && ok "R1 nftban_nft_rules_total $p_total == kernel rule objects $k_total" || no "R1 nftban_nft_rules_total" "exporter=$p_total kernel=$k_total"
[[ "$j_total" == "$k_total" ]] && ok "R2 combined.json rules_total $j_total == kernel $k_total" || no "R2 combined.json rules_total" "exporter=$j_total kernel=$k_total"
[[ "$j_nftban" == "$k_nftban" ]] && ok "R3 combined.json rules_by_table.nftban $j_nftban == kernel nftban rules $k_nftban" || no "R3 rules_by_table.nftban" "exporter=$j_nftban kernel=$k_nftban"

for s in blacklist_ipv4:ip whitelist_ipv4:ip blacklist_ipv6:ip6 whitelist_ipv6:ip6; do
  name=${s%%:*}; fam=${s##*:}
  k=$(kernel_set "$fam" "$name"); pv=$(prom "nftban_nftables_set_elements{set=\"$name\"}")
  jv=$(jq -r --arg n "$name" '.. | objects | select(has("set_elements")) | .set_elements[$n]' "$JSON" 2>/dev/null | head -1)
  if [[ "$pv" == "$k" && "$jv" == "$k" ]]; then ok "S $name: prom $pv, json $jv == kernel $k"
  else k2=$(kernel_set "$fam" "$name")
       [[ "$pv" == "$k2" && "$jv" == "$k2" ]] && ok "S $name: prom $pv, json $jv == kernel $k2 (set moved during read: $k → $k2)" \
         || no "S $name" "prom=$pv json=$jv kernel=$k then $k2"
  fi
done

# ---- AVC since T0 ----
# Raw audit.log by record epoch: on RHEL 10.3 (audit 4.2.1) `ausearch -ts "<date time>"`
# returned 0 records while audit.log held 104 matching denials — a false PASS. ausearch is
# only the fallback when audit.log cannot be read.
AUDIT_LOG=/var/log/audit/audit.log
if [[ -r "$AUDIT_LOG" ]]; then
  avc=$(awk -v t0="$T0_EPOCH" '/type=(USER_)?AVC/ { if (match($0, /audit\(([0-9]+)\./, m) && m[1] >= t0) print }' "$AUDIT_LOG" 2>/dev/null || true)
  src="audit.log since epoch $T0_EPOCH"
elif command -v ausearch >/dev/null 2>&1; then
  avc=$(ausearch -m AVC,USER_AVC -ts "$T0" -i 2>/dev/null || true); src="ausearch (fallback)"
else
  avc=""; src=""
fi
if [[ -n "$src" ]]; then
  n_lock=$(grep -cE 'exporter\.lock|nft_writers\.lock' <<<"$avc" || true)
  n_comm=$(grep -cE 'comm="?(nft|ip|hostname)"? ' <<<"$avc" || true)
  [[ "${n_lock:-0}" -eq 0 ]] && ok "A1 0 AVC naming exporter.lock / nft_writers.lock since the run started ($src)" || no "A1 lock-fd AVC present" "$n_lock record(s) ($src)"
  echo "  (info) AVC from comm=nft/ip/hostname since start: ${n_comm:-0}"
  [[ "${n_comm:-0}" -gt 0 ]] && grep -E 'comm="?(nft|ip|hostname)"? ' <<<"$avc" | sed -E 's/.*avc: +denied +(\{[^}]*\}).*comm="?([a-z]+)"?.*scontext=([^ ]+) tcontext=([^ ]+) tclass=([a-z_]+).*/    \1 comm=\2 \3 -> \4 \5/' | sort | uniq -c | head -5
else
  echo "  (info) no audit source readable: AVC row not applicable on this host"
fi

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
