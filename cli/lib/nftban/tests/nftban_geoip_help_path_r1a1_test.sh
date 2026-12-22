#!/usr/bin/env bash
# =============================================================================
# NFTBan - Tests for v1.198 R1a-1 GeoIP help-path correction
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_geoip_help_path_r1a1_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-06-21"
# meta:description="Guard for R1a-1: cmd_geoip.sh / cmd_geoban.sh help text must not advertise the stale /var/cache/nftban/geoban country-IP path and must name the real paths: /var/lib/nftban/geoip/ in cmd_geoip.sh (authority: nftban_geoip_download.sh + Go GeoIPDir = DataDir/geoip), /etc/nftban/geoban.d/ in cmd_geoban.sh (authority: internal/geoban)."
# meta:input="None (greps the two CLI help files)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,grep"
# meta:inventory.files=""
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="nftban_geoip_help_path_r1a1_test"
# meta:ta.owner="geoip"
# meta:ta.module="geoip"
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

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../../../.." && pwd)
LIB="${REPO_ROOT}/cli/lib/nftban"
GEOIP="${LIB}/cli/cmd_geoip.sh"
GEOBAN="${LIB}/cli/cmd_geoban.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  PASS: %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL: %s\n' "$1"; }

echo "R1a-1 GeoIP help-path — guard tests"

# 1. stale country-IP cache path must be gone from both surfaces
if grep -qF '/var/cache/nftban/geoban' "$GEOIP"; then bad "cmd_geoip.sh still advertises stale /var/cache/nftban/geoban"; else ok "cmd_geoip.sh: no stale /var/cache/nftban/geoban"; fi
if grep -qF '/var/cache/nftban/geoban' "$GEOBAN"; then bad "cmd_geoban.sh still advertises stale /var/cache/nftban/geoban"; else ok "cmd_geoban.sh: no stale /var/cache/nftban/geoban"; fi

# 2. corrected surfaces reference the real runtime path
if grep -qF '/var/lib/nftban/geoip/' "$GEOIP"; then ok "cmd_geoip.sh references /var/lib/nftban/geoip/"; else bad "cmd_geoip.sh missing /var/lib/nftban/geoip/"; fi
# v1.241: the blocked countries are read from geoban.d (internal/geoban), not from the geoip directory
if grep -qF '/var/lib/nftban/geoip/' "$GEOBAN"; then bad "cmd_geoban.sh names /var/lib/nftban/geoip/ for the country lists"; else ok "cmd_geoban.sh does not name the geoip directory"; fi

# 3. the corrected "Country IP" lines specifically use the geoip dir
if grep -qE 'Country IP.*/var/lib/nftban/geoip/' "$GEOIP"; then ok "cmd_geoip.sh 'Country IPs' line uses geoip dir"; else bad "cmd_geoip.sh 'Country IPs' line not corrected"; fi
if grep -qE 'Country address lists.*/etc/nftban/geoban\.d/' "$GEOBAN"; then ok "cmd_geoban.sh 'Country address lists' line uses geoban.d"; else bad "cmd_geoban.sh 'Country address lists' line does not name /etc/nftban/geoban.d/"; fi
if grep -qF '/etc/nftban/geoban.d/50-ban-' "${REPO_ROOT}/internal/geoban/geoban.go"; then ok "authority: the Go reader uses geoban.d"; else bad "authority: internal/geoban reads another path"; fi

# 4. authority sanity: the runtime path matches the downloader/Go target (not a new invention)
if grep -qF '${NFTBAN_DATA_DIR:-/var/lib/nftban}/geoip' "${LIB}/core/nftban_geoip_download.sh"; then ok "authority: downloader target is DataDir/geoip (matches corrected help)"; else bad "authority: downloader target unexpected — re-verify path"; fi

echo "-----------------------------------------------"
printf 'R1a-1 help-path tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
