#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 FS-NOFOLLOW (D13 C): the stats display cache is the nftban account's own
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="stats_cache_owner_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 FS-NOFOLLOW-001 site cli/lib/nftban/core/nftban_stats.sh:134 (D13 C, owner GO 2026-12-22). Before, nftban_stats_set_cache wrote <key>.cache.tmp by name with a shell redirect and renamed it, in /var/cache/nftban/stats (nftban:nftban), for root callers too: a link planted at the temp name made root write through it, and root read back whatever the nftban account had left in the cache. Runs the REAL nftban_stats_get_cache / nftban_stats_set_cache (extracted from the library) with the REAL nftban_atomic_write. R (root): set_cache writes nothing and does not follow a link planted at the cache or temp name; get_cache ignores a fresh planted cache (a root caller computes the value itself). N (an unprivileged account standing in for nftban, own directory): set_cache writes the cache through the safe writer (no temp left) and get_cache returns it; a link planted at the cache name is refused, its target untouched. Set SCO_SUBJECT_ROOT to an older tree: R must FAIL there. Sandbox only."
# meta:input="cli/lib/nftban/core/nftban_stats.sh,cli/lib/nftban/core/nftban_file_ops.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,awk,runuser"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,awk,runuser"
# meta:inventory.env_vars="SCO_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none (the R arm runs only as root; N runs as nobody when started as root)"
# meta:ta.id="stats_cache_owner_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="stats"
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
LIBDIR="${SCO_SUBJECT_ROOT:-$(cd "$HERE/.." && pwd)}"
PASS=0; FAIL=0; SKIP=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ — $2}"; }; sk(){ SKIP=$((SKIP+1)); echo "  [SKIP] $1"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
chmod 755 "$W"
FNS=$(awk '/^nftban_stats_(get|set)_cache\(\) \{/{f=1} f{print} f&&/^\}/{f=0}' "$LIBDIR/core/nftban_stats.sh")
[[ $(grep -c '^nftban_stats_' <<<"$FNS") -eq 2 ]] || { echo "NOT_EXECUTED: cache functions not found (precondition, not a verdict)"; exit 2; }
# cache <dir> <snippet>: the REAL functions; freshness is not under test (always fresh).
cache() {
    NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_STATS_CACHE_DIR="$1" STATS_CACHE_ENABLED=true STATS_CACHE_TTL=300 FNS="$FNS" SNIP="$2" \
        bash -c 'nftban_file_is_fresh(){ return 0; }; eval "$FNS"; eval "$SNIP"' 2>/dev/null
}

echo "=== R. a root caller does not use the nftban-owned cache ==="
if [[ $EUID -eq 0 ]]; then
    D="$W/r"; mkdir -p "$D"; echo victim > "$W/victim"
    ln -s ../victim "$D/k1.cache.tmp"; ln -s ../victim "$D/k1.cache"
    cache "$D" 'nftban_stats_set_cache k1 FORGED' >/dev/null
    [[ "$(cat "$W/victim")" == victim ]] && ok "R set_cache does not write through a link planted at the cache or temp name" \
        || no "R the link target was written: $(cat "$W/victim")"
    rm -f "$D/k1.cache.tmp" "$D/k1.cache"
    cache "$D" 'nftban_stats_set_cache k2 VALUE' >/dev/null
    [[ -z "$(ls -A "$D")" ]] && ok "R set_cache writes nothing as root" || no "R files written: $(ls -A "$D" | tr '\n' ' ')"
    echo 999999 > "$D/k3.cache"
    out=$(cache "$D" 'nftban_stats_get_cache k3; echo "rc=$?"')
    [[ "$out" == "rc=1" ]] && ok "R get_cache ignores a planted fresh cache (miss)" || no "R get_cache returned: $(tr '\n' '|' <<<"$out")"
else
    sk "R needs root"
fi

echo "=== N. the nftban account (stand-in) uses its own cache through the safe writer ==="
D="$W/n"; mkdir -p "$D"
RUN=(); [[ $EUID -eq 0 ]] && { chown nobody "$D"; RUN=(runuser -u nobody --); }
ncache() { "${RUN[@]}" env NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_STATS_CACHE_DIR="$D" STATS_CACHE_ENABLED=true STATS_CACHE_TTL=300 FNS="$FNS" SNIP="$1" \
    bash -c 'nftban_file_is_fresh(){ return 0; }; eval "$FNS"; eval "$SNIP"' 2>/dev/null; }
ncache 'nftban_stats_set_cache k4 4242' >/dev/null
out=$(ncache 'nftban_stats_get_cache k4')
if [[ "$out" == 4242 && -z "$(find "$D" -name '*.tmp*' -o -name '.*' -type f)" ]]; then
    ok "N set_cache then get_cache round-trips, no temp left"
else
    no "N got '$out', files: $(ls -A "$D" | tr '\n' ' ')"
fi
echo keep > "$W/victim2"; chmod 666 "$W/victim2"
"${RUN[@]}" ln -s ../victim2 "$D/k5.cache"
ncache 'nftban_stats_set_cache k5 FORGED' >/dev/null
[[ "$(cat "$W/victim2")" == keep ]] && ok "N a link at the cache name is refused, its target untouched" || no "N link target written"

echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[[ $FAIL -eq 0 ]]
