#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240: sourcing lib/version.sh does not run rpm (build date resolved when shown)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="version_build_date_lazy_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-05"
# meta:description="BUG-VERSION-BUILD-DATE-RPM-QUERY-DENIED-UNDER-NNP-INITRC: lib/version.sh ran rpm -q --qf %{BUILDTIME} nftban-core at SOURCE time, so every script sourcing it (also NoNewPrivileges units, where SELinux denies the initrc_t -> rpm_t transition: one AVC per run) queried rpm although only nftban version shows the build date. With an rpm() stub that records each call: (1) sourcing version.sh makes NO rpm call; (2) nftban_build_date resolves the rpm BUILDTIME when asked; (3) a caller-set NFTBAN_BUILD_DATE is returned as given, without rpm; (4) nftban_version_info prints the Build Date line. Hermetic: temp NFTBAN_LIB_DIR, function stub; no host/nft/IPC."
# meta:input="None (self-contained)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,date,grep"
# meta:inventory.files="cli/lib/nftban/lib/version.sh"
# meta:inventory.binaries="bash,date"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_BUILD_DATE"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="version_build_date_lazy_v1240_test"
# meta:ta.owner="release"
# meta:ta.module="version-build-date"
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
VS="$TEST_DIR/../lib/version.sh"

PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "  ✓ $1"; }
no() { FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
EPOCH=1717286400
EXP="$(date -u -d "@$EPOCH" '+%Y-%m-%d %H:%M:%S UTC')"

# run <after-source snippet>: sources version.sh with a recording rpm() stub, then runs the snippet.
run() {
    : > "$W/rpm_calls"
    env -u NFTBAN_BUILD_DATE NFTBAN_LIB_DIR="$W" NFTBAN_CACHE_DIR="$W" CALLS="$W/rpm_calls" EPOCH="$EPOCH" PRESET="${PRESET:-}" bash -c '
        set +e
        rpm() { echo call >> "$CALLS"; echo "$EPOCH"; }
        [[ -n "$PRESET" ]] && NFTBAN_BUILD_DATE="$PRESET"
        # shellcheck source=/dev/null
        source "$1" >/dev/null 2>&1
        set +e +u   # version.sh turns strict mode on
        echo "sourced"
        eval "$2"
    ' _ "$VS" "$1"
}

echo "=== 1. sourcing version.sh makes no rpm call ==="
out="$(run 'true')" || true
[[ "$out" == *sourced* ]] && ok "version.sh sourced" || no "source failed" "$out"
n=$(wc -l < "$W/rpm_calls")
[[ "$n" -eq 0 ]] && ok "0 rpm calls at source time" || no "rpm called $n time(s) while sourcing"

echo "=== 2. nftban_build_date resolves on demand ==="
out="$(run 'nftban_build_date')" || true
[[ "$out" == *"$EXP"* ]] && ok "rpm BUILDTIME shown ($EXP)" || no "build date" "$out"
n=$(wc -l < "$W/rpm_calls")
[[ "$n" -eq 1 ]] && ok "exactly 1 rpm call, when asked" || no "rpm calls: $n"

echo "=== 3. a caller-set NFTBAN_BUILD_DATE is kept, no rpm call ==="
out="$(PRESET="2026-01-02 03:04:05 UTC" run 'nftban_build_date')" || true
[[ "$out" == *"2026-01-02 03:04:05 UTC"* ]] && ok "preset value returned" || no "preset" "$out"
n=$(wc -l < "$W/rpm_calls")
[[ "$n" -eq 0 ]] && ok "0 rpm calls with a preset" || no "rpm calls with preset: $n"

echo "=== 4. the version text still shows Build Date ==="
out="$(run 'NFTBAN_NO_BANNER=1 nftban_version_info 2>/dev/null')" || true
[[ "$out" == *"Build Date:     $EXP"* ]] && ok "Build Date line rendered" || no "Build Date line" "$out"

echo "=== 5. the exported version text works in a child shell (v1.242, capture mode of the CLI) ==="
out="$(run 'export -f rpm; export CALLS EPOCH; NFTBAN_NO_BANNER=1 bash -c nftban_version_info 2>&1')" || true
[[ "$out" == *"Build Date:     $EXP"* && "$out" != *"command not found"* ]] && ok "Build Date line rendered, no missing function" || no "child shell" "$out"

echo ""
echo "version_build_date_lazy_v1240: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
