#!/usr/bin/env bash
# =============================================================================
# NFTBan - `nftban version` shows the build commit, component consistency and the
# Latest verdict with its time (v1.241 row 1318)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="version_build_commit_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-20"
# meta:description="v1.241 row 1318 UX-VERSION-NO-BUILD-COMMIT-LATEST-NOT-CHECKED. The REAL lib/version.sh and cli/cmd_version.sh run against stub nftban-core/nftband binaries that print the embedded-provenance --version line. V1 injected build -> 'Build commit: <12 hex> (source <src>)' + 'Components: consistent'; V2 uninjected (git dev) -> 'Build commit: unknown (uninjected build)'; V3 no binary -> unknown with the reason, Components UNKNOWN; V4 daemon version differs -> MISMATCH; V5 core/daemon commits differ -> MISMATCH; L1 a cache in the shape `update check --cache` writes ('latest', no 'latest_version') -> Latest shows the version, the verdict and the check time; L2 latest = installed -> up to date; L3 failed check -> check failed; L4 no cache -> not checked yet / never; J1 --json carries build, consistency and update. No network, no daemon, no root."
# meta:ta.id="version_build_commit_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-dispatch"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="120"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:inventory.files="cli/lib/nftban/lib/version.sh,cli/lib/nftban/cli/cmd_version.sh"
# meta:inventory.binaries="bash,jq,mktemp"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CORE_BIN,NFTBAN_DAEMON_BIN,NFTBAN_CACHE_DIR,NFTBAN_NO_BANNER"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO="$(cd "$LIBROOT/../../.." && pwd)"
VLIB="$LIBROOT/lib/version.sh"; VCMD="$LIBROOT/cli/cmd_version.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; bad(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }
for f in "$VLIB" "$VCMD" "$REPO/VERSION"; do [[ -r "$f" ]] || { echo "::error::SUBJECT_NOT_FOUND: $f"; exit 1; }; done
VER="$(tr -d '[:space:]' < "$REPO/VERSION")"

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
C40=0123456789abcdef0123456789abcdef01234567
D40=fedcba9876543210fedcba9876543210fedcba98
# stub <path> <component> <version> <commit> <source>: prints the pkg/version Line format.
stub() {
    printf '#!/usr/bin/env bash\n[[ "${1:-}" == --version ]] && echo "%s v%s (git %s, build 2026-12-20T00:00:00Z, source %s)"\n' \
        "$2" "$3" "$4" "$5" > "$1"
    chmod 0755 "$1"
}
mkdir -p "$T/ok" "$T/dev" "$T/vmis" "$T/cmis" "$T/none" "$T/cache-none"
stub "$T/ok/core" nftban-core "$VER" "$C40" "tag:v$VER";   stub "$T/ok/daemon" nftband "$VER" "$C40" "tag:v$VER"
stub "$T/dev/core" nftban-core dev dev unknown;            stub "$T/dev/daemon" nftband dev dev unknown
stub "$T/vmis/core" nftban-core "$VER" "$C40" main;        stub "$T/vmis/daemon" nftband 0.0.1 "$C40" main
stub "$T/cmis/core" nftban-core "$VER" "$C40" main;        stub "$T/cmis/daemon" nftband "$VER" "$D40" main

# info <bindir> <cachedir>: the text view, as `nftban version` prints it (no banner).
info() {
    env -u NFTBAN_VERSION_LOADED NFTBAN_LIB_DIR="$LIBROOT" NFTBAN_NO_BANNER=1 \
        NFTBAN_CORE_BIN="$1/core" NFTBAN_DAEMON_BIN="$1/daemon" NFTBAN_CACHE_DIR="$2" \
        bash -c 'source "$NFTBAN_LIB_DIR/lib/version.sh"; nftban_version_info' 2>&1 || echo "SUBJECT_EXIT_NONZERO"
}
json() {
    env -u NFTBAN_VERSION_LOADED NFTBAN_LIB_DIR="$LIBROOT" NFTBAN_NO_BANNER=1 \
        NFTBAN_CORE_BIN="$1/core" NFTBAN_DAEMON_BIN="$1/daemon" NFTBAN_CACHE_DIR="$2" \
        bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_version.sh"; nftban_cmd_version --json' 2>/dev/null || echo "SUBJECT_EXIT_NONZERO"
}
has()  { [[ "$2" == *"$3"* ]] && ok "$1" || { bad "$1 (missing: $3)"; printf '%s\n' "$2" | sed 's/^/      | /'; }; }
hasnt(){ [[ "$2" != *"$3"* ]] && ok "$1" || { bad "$1 (present: $3)"; printf '%s\n' "$2" | sed 's/^/      | /'; }; }

echo "[V] build commit and component consistency"
out=$(info "$T/ok" "$T/cache-none")
has   "V1 injected: 12-hex commit + source" "$out" "Build commit:   ${C40:0:12} (source tag:v$VER)"
has   "V1 injected: components consistent" "$out" "Components:     consistent"
has   "V1 nftband version shown" "$out" "nftband:      $VER"
hasnt "V1 subject exits 0" "$out" "SUBJECT_EXIT_NONZERO"
out=$(info "$T/dev" "$T/cache-none")
has   "V2 uninjected: named, not empty" "$out" "Build commit:   unknown (uninjected build)"
has   "V2 uninjected dev versions differ from the CLI: MISMATCH" "$out" "Components:     MISMATCH"
out=$(info "$T/none" "$T/cache-none")
has   "V3 no binary: unknown with the reason" "$out" "Build commit:   unknown (nftban-core did not answer --version"
has   "V3 no binary: components UNKNOWN" "$out" "Components:     UNKNOWN (nftban-core version unreadable; nftband version unreadable)"
out=$(info "$T/vmis" "$T/cache-none")
has   "V4 daemon version differs: MISMATCH with detail" "$out" "MISMATCH (CLI $VER; nftband 0.0.1)"
out=$(info "$T/cmis" "$T/cache-none")
has   "V5 core/daemon commits differ: MISMATCH" "$out" "nftband commit ${D40:0:12} != nftban-core ${C40:0:12}"

echo "[L] Latest verdict from the update-check cache"
mkdir -p "$T/c-avail" "$T/c-same" "$T/c-fail"
# The exact shape cmd_update.sh _cmd_update_check --cache writes.
printf '{"timestamp":"2026-12-19T08:00:00Z","current":"%s","latest":"9.9.9","available":true,"channel":"stable","eligible":false,"reason":"blocked_major_on_stable"}\n' "$VER" > "$T/c-avail/update_available.json"
printf '{"timestamp":"2026-12-19T09:00:00Z","current":"%s","latest":"%s","available":false,"channel":"stable","eligible":false,"reason":"blocked_same_version"}\n' "$VER" "$VER" > "$T/c-same/update_available.json"
printf '{"timestamp":"2026-12-19T10:00:00Z","current":"%s","latest":"unknown","available":false,"channel":"stable","eligible":false,"reason":"blocked_check_failed"}\n' "$VER" > "$T/c-fail/update_available.json"
out=$(info "$T/ok" "$T/c-avail")
has   "L1 writer-shaped cache: version, verdict and time" "$out" "Latest:       v9.9.9 (update available: blocked_major_on_stable, checked 2026-12-19T08:00:00Z)"
hasnt "L1 writer-shaped cache is not 'not checked yet'" "$out" "not checked yet"
has   "L1 Last checked = the cache timestamp" "$out" "Last checked: 2026-12-19T08:00:00Z"
out=$(info "$T/ok" "$T/c-same")
has   "L2 latest = installed: up to date" "$out" "(up to date, checked 2026-12-19T09:00:00Z)"
out=$(info "$T/ok" "$T/c-fail")
has   "L3 failed check: named" "$out" "Latest:       unknown (check failed: blocked_check_failed, checked 2026-12-19T10:00:00Z)"
out=$(info "$T/ok" "$T/cache-none")
has   "L4 no cache: not checked yet" "$out" "Latest:       not checked yet"
has   "L4 no cache: never" "$out" "Last checked: never (run: nftban update check --cache)"

echo "[J] --json carries the same fields"
if command -v jq >/dev/null 2>&1; then
    j=$(json "$T/ok" "$T/c-avail")
    if jq -e . >/dev/null 2>&1 <<<"$j"; then ok "J1 valid JSON"; else bad "J1 valid JSON"; printf '%s\n' "$j" | sed 's/^/      | /'; fi
    [[ "$(jq -r '.build.commit' <<<"$j" 2>/dev/null)" == "$C40" ]] && ok "J1 build.commit" || bad "J1 build.commit"
    [[ "$(jq -r '.components.consistency' <<<"$j" 2>/dev/null)" == consistent ]] && ok "J1 components.consistency" || bad "J1 components.consistency"
    [[ "$(jq -r '.update.latest + "|" + .update.checked' <<<"$j" 2>/dev/null)" == "v9.9.9|2026-12-19T08:00:00Z" ]] && ok "J1 update.latest + checked" || bad "J1 update.latest + checked"
    j=$(json "$T/dev" "$T/cache-none")
    [[ "$(jq -r '.build.commit_display' <<<"$j" 2>/dev/null)" == "unknown (uninjected build)" ]] && ok "J2 uninjected build named in JSON" || bad "J2 uninjected build named in JSON"
else
    bad "J jq required"
fi

echo ""
echo "version_build_commit_v1241_test: PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
