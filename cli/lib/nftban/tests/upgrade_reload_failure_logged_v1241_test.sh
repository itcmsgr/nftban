#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: post-upgrade reload failure is written to the installer log
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="upgrade-reload-failure-logged-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="upgrade_reload_failure_logged_v1241_test"
# meta:ta.owner="packaging"
# meta:ta.module="scriptlets"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="BUG-UPGRADE-POST-RELOAD-FAILS-SILENTLY-OUTPUT-DISCARDED (v1.241, diagnosability only). The DEB postinst and RPM %post upgrade reload ran `nftban firewall reload --quiet >/dev/null 2>&1`, so a failure left only a WARN with no cause anywhere. Extracts the REAL reload fragment from packaging/deb/postinst and from the RPM %post text in packaging/build_nftban.sh (spec escapes undone: \\$ -> $, \\\\ -> \\, %% -> %), points the binary and the log at temp paths, and runs it under the DEB scriptlet's set -Eeuo pipefail: a reload failing with rc 3 and a known stderr -> the installer log holds rc=3 and that stderr, the stdout is not logged, the WARN names rc and the log, the scriptlet continues (fragment rc 0); a successful reload -> log line rc=0, no WARN. Static: the call keeps its arguments and stays the first 'nftban firewall reload --quiet' line (row486 E6/E16 anchor). Run against the v1.240 tree the checks FAIL (negative control). Hermetic; no package manager, no nft."
# meta:inventory.files="packaging/deb/postinst,packaging/build_nftban.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

# fragment <file>: from the reload call's preparation to the end of its WARN block
frag() { awk '/firewall reload --quiet/ && !/echo/ && !s {s=1; if (prev ~ /_nftban_rl_rc=0/) print prev}
              {prev=$0} s{print} s && /^[[:space:]]*fi[[:space:]]*$/ {exit}' "$1"; }
frag "$ROOT/packaging/deb/postinst" > "$W/deb.raw"
frag "$ROOT/packaging/build_nftban.sh" | sed -e 's/\\\$/$/g' -e 's/\\\\/\\/g' -e 's/%%/%/g' > "$W/rpm.raw"

cat > "$W/nftban" <<'STUB'
#!/bin/sh
echo "STDOUT-NOISE"
if [ "${RELOAD_FAIL:-0}" = 1 ]; then echo "nft: Error: test reload failure at 192.0.2.7" >&2; exit 3; fi
exit 0
STUB
chmod +x "$W/nftban"

run() {  # run <deb|rpm> <fail 0|1>: prints scriptlet output; log at $W/installer.log
    : > "$W/installer.log"
    sed -e "s|/usr/sbin/nftban|$W/nftban|g" -e "s|/var/log/nftban/installer.log|$W/installer.log|g" "$W/$1.raw" > "$W/$1.sh"
    RELOAD_FAIL="$2" bash -c 'set -Eeuo pipefail
        log_warn() { echo "[NFTBan WARN] $*"; }
        source "$1"
        echo "SCRIPTLET-CONTINUED"' _ "$W/$1.sh" 2>&1
}

for k in deb rpm; do
    echo "[$k] fragment"
    [[ -s "$W/$k.raw" ]] && ok "$k: reload fragment extracted" || { bad "$k: reload fragment not found"; continue; }
    out=$(run "$k" 1)
    grep -q 'rc=3' "$W/installer.log" && ok "$k: failure rc written to the installer log" || bad "$k: no rc in log: $(cat "$W/installer.log")"
    grep -q 'nft: Error: test reload failure' "$W/installer.log" && ok "$k: reload stderr written to the installer log" || bad "$k: stderr not logged"
    grep -q 'STDOUT-NOISE' "$W/installer.log" && bad "$k: stdout leaked into the log" || ok "$k: stdout still discarded"
    [[ "$out" == *"did not complete (rc=3)"*"Details: "*"installer.log"* ]] && ok "$k: WARN names rc and the log" || bad "$k: WARN: $out"
    [[ "$out" == *"previous ruleset retained"* && "$out" == *SCRIPTLET-CONTINUED* ]] && ok "$k: outcome unchanged, scriptlet continues" || bad "$k: flow changed: $out"
    out=$(run "$k" 0)
    grep -q 'rc=0' "$W/installer.log" && ok "$k: success logged as rc=0" || bad "$k: success not logged"
    [[ "$out" != *WARN* && "$out" == *SCRIPTLET-CONTINUED* ]] && ok "$k: no WARN on success" || bad "$k: success output: $out"
done

echo "[static] the call itself is unchanged"
for f in packaging/deb/postinst packaging/build_nftban.sh; do
    l=$(grep -m1 'nftban firewall reload --quiet' "$ROOT/$f")
    [[ "$l" == *'/usr/sbin/nftban firewall reload --quiet 2>&1 >/dev/null'* ]] && ok "$f: first reload line is the call, same arguments" || bad "$f: first reload line: $l"
done

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
