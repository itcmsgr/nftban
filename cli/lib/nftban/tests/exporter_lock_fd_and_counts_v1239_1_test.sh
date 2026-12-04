#!/usr/bin/env bash
# =============================================================================
# NFTBan - unified exporter: lock fd not inherited + kernel-true counts (v1.239.1 B3/O2)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="exporter_lock_fd_and_counts_v1239_1_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="v1.239.1 B3+O2 (v1.239.0 RC: ~36 AVC per exporter run on Rocky 9/10 + RHEL 9.9/10.3 Enforcing, nft in iptables_t denied the inherited /var/cache/nftban/exporter.lock fd; legacy JSON set_elements literal 0 vs 624 in the kernel; nftban_nft_rules_total 132 vs 146). Runs the REAL exporter entrypoint (nftban_unified_exporter.sh, its own set -Eeuo pipefail and ERR trap) with temp config/cache dirs and a fake nft on PATH. A: every nft the run starts has NO open fd on the lock file, AND the lock is held while it runs (flock -n fails from inside nft). B: a run that finds the lock busy (no cache) times out with rc 1 and the timeout message (behaviour kept). C: nftban_nft_rules_total and combined.json rules_total = rule objects in the fake ruleset (all tables), rules_by_table.nftban = nftban rules, set_elements = the fake kernel counts, not 0. Subject-execution guard: the fake nft must have been called. Hermetic: no root, no kernel, no SELinux; the Enforcing AVC count and the real-kernel parity are RC rows (scripts/lab/exporter_kernel_parity_v1239_1.sh)."
# meta:input="cli/lib/nftban/exporters/*.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,flock,jq,readlink"
# meta:ta.id="exporter_lock_fd_and_counts_v1239_1_test"
# meta:ta.owner="metrics"
# meta:ta.module="exporter-lock-counts"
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
PASS=0; FAIL=0
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s%s\n' "$1" "${2:+ — $2}"; FAIL=$((FAIL+1)); }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
EXP="$ROOT/cli/lib/nftban/exporters/nftban_unified_exporter.sh"
for t in flock jq readlink; do command -v "$t" >/dev/null 2>&1 || { echo "  FATAL: $t needed"; exit 2; }; done
[[ -f "$EXP" ]] || { echo "  FATAL: $EXP missing"; exit 2; }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/etc/conf.d" "$W/cache" "$W/run" "$W/log" "$W/data" "$W/bin" "$W/lib"
LOCK="$W/cache/exporter.lock"

# Fake nft: records each call, whether it holds an fd on the lock file, and whether the
# lock is held by someone else at that moment. Serves a fixed ruleset:
#   ip nftban: 3 rules (one starts with "tcp", which the old text heuristic missed);
#   ip6 nftban: 1 rule; inet foreign: 2 rules  → total 6, nftban 4.
#   set blacklist_ipv4: 7 elements, whitelist_ipv4: 2, others 0.
cat > "$W/bin/nft" <<'EOF'
#!/bin/bash
echo "$*" >> "$FAKE_DIR/nft.calls"
for f in /proc/$$/fd/*; do
  [[ "$(readlink "$f" 2>/dev/null)" == "$FAKE_LOCK" ]] && echo "LEAK pid=$$ args=$*" >> "$FAKE_DIR/nft.leak"
done
if flock -n "$FAKE_LOCK" true 2>/dev/null; then echo "FREE $*" >> "$FAKE_DIR/nft.lockstate"; else echo "HELD $*" >> "$FAKE_DIR/nft.lockstate"; fi
case "$*" in
  *"list ruleset"*)
    [[ -n "${FAKE_RULESET_FAIL:-}" ]] && exit 1
    cat <<'J'
{"nftables":[{"metainfo":{"json_schema_version":1}},
{"table":{"family":"ip","name":"nftban","handle":1}},
{"rule":{"family":"ip","table":"nftban","chain":"input","handle":2,"expr":[{"match":{"op":"==","left":{"payload":{"protocol":"tcp","field":"dport"}},"right":22}},{"accept":null}]}},
{"rule":{"family":"ip","table":"nftban","chain":"input","handle":3,"expr":[{"counter":{"packets":0,"bytes":0}},{"drop":null}]}},
{"rule":{"family":"ip","table":"nftban","chain":"input","handle":4,"expr":[{"jump":{"target":"x"}}]}},
{"rule":{"family":"ip6","table":"nftban","chain":"input6","handle":5,"expr":[{"drop":null}]}},
{"rule":{"family":"inet","table":"foreign","chain":"c","handle":6,"expr":[{"accept":null}]}},
{"rule":{"family":"inet","table":"foreign","chain":"c","handle":7,"expr":[{"accept":null}]}}]}
J
    ;;
  *"list set"*blacklist_ipv4*) printf '{"nftables":[{"set":{"family":"ip","name":"blacklist_ipv4","table":"nftban","elem":["192.0.2.1","192.0.2.2","192.0.2.3","192.0.2.4","192.0.2.5","192.0.2.6","192.0.2.7"]}}]}\n' ;;
  *"list set"*whitelist_ipv4*) printf '{"nftables":[{"set":{"family":"ip","name":"whitelist_ipv4","table":"nftban","elem":["198.51.100.1","198.51.100.2"]}}]}\n' ;;
  *"list set"*) printf '{"nftables":[{"set":{"family":"ip","name":"x","table":"nftban"}}]}\n' ;;
  *"list table"*) printf 'table ip nftban {\n\tchain input {\n\t\ttcp dport 22 accept\n\t\tcounter packets 0 bytes 0 drop\n\t\tjump x\n\t}\n}\n' ;;
  *) : ;;
esac
exit 0
EOF
for b in ip hostname; do
  printf '#!/bin/bash\nfor f in /proc/$$/fd/*; do [[ "$(readlink "$f" 2>/dev/null)" == "$FAKE_LOCK" ]] && echo "LEAK %s" >> "$FAKE_DIR/nft.leak"; done\n[[ "%s" == hostname ]] && echo testhost\nexit 0\n' "$b" "$b" > "$W/bin/$b"
done
chmod 0755 "$W/bin"/*

# _NFTBAN_LIB_DIR: the exporter helpers source the logger from it (default /usr/lib/nftban);
# without it the test passed only on hosts with nftban installed (CI runner: log_info rc 127).
run_exporter() {  # extra env as args; JSON export only (default), every other target off
  env -i PATH="$W/bin:/usr/bin:/bin" HOME="$W" FAKE_DIR="$W" FAKE_LOCK="$LOCK" \
      NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" _NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" \
      NFTBAN_RUN_DIR="$W/run" \
      NFTBAN_LOG_DIR="$W/log" NFTBAN_CACHE_DIR="$W/cache" NFTBAN_DATA_DIR="$W/data" \
      NFTBAN_JSON_CACHE_DIR="$W/cache/metrics" NFTBAN_EXPORT_PROMETHEUS=false \
      NFTBAN_PROMETHEUS_TEXTFILE_DIR="$W/prom" NFTBAN_COLLECT_JITTER_ENABLED=false \
      "$@" bash "$EXP" > "$W/run.out" 2>&1
}

echo "--- A. the lock fd never reaches nft/ip/hostname; the lock is held while they run ---"
run_exporter; rc=$?
cp "$W/cache/metrics.cache" "$W/A.metrics.cache" 2>/dev/null || true
calls=$(wc -l < "$W/nft.calls" 2>/dev/null || echo 0)
if [[ "${calls:-0}" -gt 0 ]]; then ok "A0 subject executed: the real exporter ran nft $calls time(s) (rc=$rc)"
else no "A0 exporter never ran nft — subject not executed" "rc=$rc; $(tail -3 "$W/run.out" | tr '\n' ' ')"; fi
if [[ ! -s "$W/nft.leak" ]]; then ok "A1 no nft/ip/hostname child holds an fd on exporter.lock"
else no "A1 lock fd inherited by a child (SELinux denies it after the domain transition)" "$(head -2 "$W/nft.leak" | tr '\n' ' ')"; fi
if [[ -s "$W/nft.lockstate" ]] && ! grep -q '^FREE' "$W/nft.lockstate"; then
  ok "A2 the lock is HELD during every nft call (exclusion kept)"
else no "A2 lock free while the run's nft executed" "$(grep -c '^FREE' "$W/nft.lockstate" 2>/dev/null) free"; fi

echo "--- B. busy lock, no cache → timeout, rc 1 (behaviour kept) ---"
rm -f "$W/cache/metrics.cache"
( flock "$LOCK" sleep 4 ) & holder=$!
sleep 0.5
run_exporter NFTBAN_COLLECT_LOCK_TIMEOUT=1 NFTBAN_COLLECT_USE_STALE_CACHE=false; brc=$?
wait "$holder" 2>/dev/null
if [[ $brc -eq 1 ]] && grep -q 'Lock acquisition timed out after 1s' "$W/run.out"; then
  ok "B1 busy lock → 'Lock acquisition timed out after 1s', rc 1"
else no "B1 busy-lock path changed" "rc=$brc; $(grep -m2 -iE 'lock|error' "$W/run.out" | tr '\n' ' ')"; fi

echo "--- C. counts equal the kernel's objects (fake ruleset), never a literal 0 ---"
J="$W/cache/metrics/combined.json"
for f in dynamic combined; do
  if jq empty "$W/cache/metrics/$f.json" 2>/dev/null; then ok "C0 $f.json is valid JSON"
  else err=$(jq empty "$W/cache/metrics/$f.json" 2>&1); no "C0 $f.json invalid" "${err%%$'\n'*}"; fi
done
# jq first(...) instead of `| head -1`: no short-circuit consumer under pipefail (EPIPE gate).
jf(){ jq -r "first(.. | objects | select(has(\"$1\")) | $2) // empty" "$J" 2>/dev/null; }
if [[ -f "$J" ]]; then
  rt=$(jf rules_by_table .rules_total)
  rn=$(jf rules_by_table .rules_by_table.nftban)
  b4=$(jf set_elements .set_elements.blacklist_ipv4)
  w4=$(jf set_elements .set_elements.whitelist_ipv4)
  [[ "$rt" == 6 ]] && ok "C1 combined.json rules_total = 6 (every rule object, all tables)" || no "C1 rules_total" "got $rt want 6"
  [[ "$rn" == 4 ]] && ok "C2 rules_by_table.nftban = 4 (ip+ip6 nftban; 'tcp dport 22 accept' counted)" || no "C2 rules_by_table.nftban" "got $rn want 4"
  [[ "$b4" == 7 && "$w4" == 2 ]] && ok "C3 set_elements blacklist_ipv4=7 whitelist_ipv4=2 (kernel counts, not literal 0)" \
    || no "C3 set_elements" "blacklist_ipv4=$b4 whitelist_ipv4=$w4 want 7/2"
else
  no "C0 combined.json not produced" "$(tail -3 "$W/run.out" | tr '\n' ' ')"
fi
M="$W/A.metrics.cache"
if [[ -f "$M" ]] && grep -q '^nftban_nft_rules_total ' "$M"; then
  v=$(awk '/^nftban_nft_rules_total /{print $2}' "$M")
  [[ "$v" == 6 ]] && ok "C4 nftban_nft_rules_total 6 (same meaning as the watchdog gauge)" || no "C4 nftban_nft_rules_total" "got $v want 6"
else
  no "C4 nftban_nft_rules_total not emitted by the live group"
fi

echo "--- D. the kernel rule read fails: no false 'aborted' line, no sample, JSON null ---"
# RHEL 10.3 Enforcing (#1608 owner check): a non-zero return inside the process substitution
# fired the inherited ERR trap: "nftban-unified-exporter aborted rc=1" while the run went on.
run_exporter FAKE_RULESET_FAIL=1; drc=$?
if grep -q 'aborted rc=' "$W/run.out"; then no "D1 false 'aborted' line logged" "$(grep -m1 'aborted rc=' "$W/run.out")"
else ok "D1 no 'aborted' line when the rule read fails (rc=$drc)"; fi
grep -q '^nftban_nft_rules_total ' "$W/cache/metrics.cache" 2>/dev/null \
  && no "D2 nftban_nft_rules_total emitted although the kernel read failed" || ok "D2 no nftban_nft_rules_total sample (absent, not 0)"
d_rt=$(jf rules_by_table .rules_total)
[[ -z "$d_rt" ]] && ok "D3 combined.json rules_total is null (unknown, not 0)" || no "D3 rules_total" "got '$d_rt' want null"

echo "--- E. after the locked run, the outer process does not clean temp files without the lock ---"
# RHEL 10.3 sampling (#1608 owner check): the lock is free for the last ~0.4 s of a cycle while
# the outer process ran its EXIT trap (cleanup_temp_files); a next run that took the lock in that
# window could lose its .tmp files. Harness = the main script's trap + the REAL helper; the locked
# child leaves "${METRICS_CACHE}.tmp" (standing in for the next run's temp file) and exits 0.
E="$W/e"; mkdir -p "$E/cache"
cat > "$E/child.sh" <<'EOF'
#!/bin/bash
touch "$METRICS_CACHE.tmp"
exit 0
EOF
env -i PATH="/usr/bin:/bin" E="$E" NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" _NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" \
    NFTBAN_LOG_DIR="$E/log" \
    HS="$ROOT/cli/lib/nftban/exporters/nftban_unified_exporter_helpers.sh" bash -c '
  export METRICS_LOCK="$E/cache/exporter.lock" METRICS_CACHE="$E/cache/metrics.cache" BANDWIDTH_STATE="$E/cache/bandwidth_state.dat"
  export NFTBAN_CACHE_DIR="$E/cache" NFTBAN_JSON_CACHE_DIR="$E/cache/metrics" NFTBAN_PROMETHEUS_TEXTFILE_DIR="$E/prom"
  log_error(){ :; }; log_warn(){ :; }; log_info(){ :; }
  source "$HS" >/dev/null 2>&1
  trap cleanup_temp_files EXIT INT TERM HUP      # the same trap nftban_unified_exporter.sh sets
  run_under_exporter_lock "$E/child.sh"' >/dev/null 2>&1; erc=$?
[[ $erc -eq 0 && -f "$E/cache/metrics.cache.tmp" ]] \
  && ok "E1 temp file left by the locked run survives the outer exit (no unlocked cleanup)" \
  || no "E1 outer process ran cleanup_temp_files after releasing the lock" "rc=$erc tmp=$([[ -f "$E/cache/metrics.cache.tmp" ]] && echo kept || echo DELETED)"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
