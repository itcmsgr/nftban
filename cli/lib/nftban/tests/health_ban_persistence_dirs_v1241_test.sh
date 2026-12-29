#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - health surfaces an unsafe ban-persistence directory as FAIL
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="health_ban_persistence_dirs_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="GAP-HEALTH-DOES-NOT-REPORT-BLACKLISTD-UNSAFE-PERMS (v1.241). The ban-persistence writer refuses a blacklist.d/whitelist.d/geoban.d whose mode or owner differs from the spec, so a ban is enforced but not saved; `nftban health` must say so, reusing the existing fhs check (nftban_fhs_check_directory). Runs the REAL dispatcher (cli/sbin/nftban) against a sandbox copy of the library with a stub validator and a fixture spec for sandbox directories (no real /etc path is read or changed). P1 all dirs at spec -> no FAIL block, readiness PASS, rc 0. P2 blacklist.d 0770 -> FAIL block naming the path, actual and expected mode, the fix command, readiness FAIL, rc 1, and the directory is NOT repaired (still 0770). P3 blacklist.d absent -> no FAIL block, rc 0. P4 whitelist.d 0770 -> FAIL names whitelist.d. Set BPD_SUBJECT_ROOT to an older tree: P2 and P4 must FAIL there."
# meta:inventory.files="health_ban_persistence_dirs_v1241_test.sh"
# meta:inventory.binaries="bash,cp,jq,mktemp,stat"
# meta:inventory.env_vars="BPD_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="health_ban_persistence_dirs_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="health-truth"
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
ROOT="${BPD_SUBJECT_ROOT:-$REPO}"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

echo "=== v1.241: health surfaces an unsafe ban-persistence directory ==="
for b in jq cp stat; do command -v "$b" >/dev/null || { echo "  NOT_EXECUTED: $b missing"; echo "RESULT: NOT_EXECUTED"; exit 3; }; done
[[ -x "$ROOT/cli/sbin/nftban" && -d "$ROOT/cli/lib/nftban" ]] || { echo "  NOT_EXECUTED: subject missing under $ROOT"; echo "RESULT: NOT_EXECUTED"; exit 3; }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
cp -r "$ROOT/cli/lib/nftban" "$W/lib"
mkdir -p "$W/lib/bin" "$W/etc" "$W/data" "$W/state" "$W/log" "$W/run" "$W/cache" "$W/stub"
printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=UPDATE\n' > "$W/state/install_state"

# Validator stub: a protected document, rc 0 (the verdict input is fixed; only the dirs vary).
cat > "$W/doc.json" <<'DOC'
{"schema_version":"1.84.0","status":"protected","timestamp":"2026-12-22T00:00:00Z",
 "service_state":{"nftband":"RUNNING","nftband_detail":"active","timer_count":11},
 "modules":{"botguard":{"config":"disabled"},"ddos":{"config":"disabled"},"portscan":{"config":"disabled"},
  "loginmon":{"config":"enabled","structural":"present","runtime":"running","effective":"idle"},
  "blacklist":{"manual":{"state":"idle"},"feeds":{"state":"disabled"},"geoban":{"state":"idle"}}},
 "consistency":{"kernel_vs_validator":"ok"},"findings":[],
 "summary":{"total_findings":0,"critical_findings":0,"error_findings":0,"warn_findings":0,"checked_families":2,"protected_families":2,"degraded_families":0}}
DOC
printf '#!/bin/sh\ncat "%s"\nexit 0\n' "$W/doc.json" > "$W/lib/bin/nftban-validate"
chmod 0755 "$W/lib/bin/nftban-validate"
printf '#!/bin/sh\nexit 1\n' > "$W/stub/nft"; chmod 0755 "$W/stub/nft"

# Fixture spec: the sandbox directories with the caller's own owner/group, spec mode 0750.
# Exported so the fhs library uses it instead of the installed /usr/lib/nftban spec.
FX_OWNER="$(id -un)"; FX_GROUP="$(id -gn)"; FX_ETC="$W/etc"
export FX_OWNER FX_GROUP FX_ETC
# shellcheck disable=SC2034,SC2317  # called by the fhs library through export -f; fills its array
nftban_fhs_load_spec() {
    NFTBAN_FHS_DIRECTORIES["$FX_ETC/blacklist.d"]="0750|$FX_OWNER|$FX_GROUP|Blacklist entries"
    NFTBAN_FHS_DIRECTORIES["$FX_ETC/whitelist.d"]="0750|$FX_OWNER|$FX_GROUP|Whitelist entries"
    NFTBAN_FHS_DIRECTORIES["$FX_ETC/geoban.d"]="0750|$FX_OWNER|$FX_GROUP|GeoBan country files"
}
export -f nftban_fhs_load_spec

reset_dirs(){ rm -rf "$W/etc/blacklist.d" "$W/etc/whitelist.d" "$W/etc/geoban.d"; mkdir -m 0750 "$W/etc/blacklist.d" "$W/etc/whitelist.d" "$W/etc/geoban.d"; }
run(){ # <out-prefix> <args...>
    local o="$1"; shift
    local rc=0
    PATH="$W/stub:$PATH" NFTBAN_LIB_DIR="$W/lib" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DATA_DIR="$W/data" \
        NFTBAN_STATE_DIR="$W/state" NFTBAN_LOG_DIR="$W/log" NFTBAN_RUN_DIR="$W/run" NFTBAN_CACHE_DIR="$W/cache" \
        NFTBAN_ENABLE_ERROR_LOGGING=0 timeout 120 "$ROOT/cli/sbin/nftban" "$@" >"$W/$o.out" 2>"$W/$o.err" </dev/null || rc=$?
    echo "$rc" > "$W/$o.rc"
}
banner(){ grep -qsE 'ERROR: Script failed|unbound variable|command not found' "$W/$1.out" "$W/$1.err"; }
has(){ grep -qsF -- "$2" "$W/$1.out"; }

reset_dirs; run p1 health
if ! has p1 "Ban persistence directories" && grep -qsE 'Upgrade readiness:[[:space:]]+PASS' "$W/p1.out" && [[ "$(cat "$W/p1.rc")" == 0 ]] && ! banner p1; then
    ok "P1 dirs at spec -> no FAIL block, readiness PASS, rc 0"
else
    no "P1 clean host" "rc=$(cat "$W/p1.rc") $(grep -hm2 -E 'readiness|Ban persistence' "$W/p1.out" | tr '\n' ' ')"
fi

reset_dirs; chmod 0770 "$W/etc/blacklist.d"; run p2 health
if has p2 "Ban persistence directories (FAIL):" && has p2 "[FAIL] $W/etc/blacklist.d: perms (is 770" \
   && has p2 "expected 0750" && has p2 "FIX: nftban permissions enforce" \
   && grep -qsE 'Upgrade readiness:[[:space:]]+FAIL' "$W/p2.out" && [[ "$(cat "$W/p2.rc")" == 1 ]] \
   && [[ "$(stat -c %a "$W/etc/blacklist.d")" == 770 ]] && ! banner p2; then
    ok "P2 blacklist.d 0770 -> FAIL with path, actual/expected mode and fix command; readiness FAIL; rc 1; not repaired"
else
    no "P2 group-writable blacklist.d not surfaced" "rc=$(cat "$W/p2.rc") mode=$(stat -c %a "$W/etc/blacklist.d") $(grep -hm3 -E 'readiness|FAIL' "$W/p2.out" | tr '\n' ' ')"
fi

reset_dirs; rm -rf "$W/etc/blacklist.d"; run p3 health
if ! has p3 "Ban persistence directories" && [[ "$(cat "$W/p3.rc")" == 0 ]] && ! banner p3; then
    ok "P3 blacklist.d absent -> no FAIL (the writer creates it at spec), rc 0"
else
    no "P3 absent directory reported as FAIL" "rc=$(cat "$W/p3.rc")"
fi

reset_dirs; chmod 0770 "$W/etc/whitelist.d"; run p4 health
if has p4 "[FAIL] $W/etc/whitelist.d: perms" && ! has p4 "[FAIL] $W/etc/blacklist.d" && [[ "$(cat "$W/p4.rc")" == 1 ]] && ! banner p4; then
    ok "P4 whitelist.d 0770 -> FAIL names whitelist.d only, rc 1"
else
    no "P4 whitelist.d not surfaced" "rc=$(cat "$W/p4.rc") $(grep -hm2 FAIL "$W/p4.out" | tr '\n' ' ')"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -eq 0 ]]; then echo "RESULT: PASS"; exit 0; fi
echo "RESULT: FAIL"; exit 1
