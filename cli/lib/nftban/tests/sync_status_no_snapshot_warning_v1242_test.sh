#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - sync status does not warn about snapshots
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="sync_status_no_snapshot_warning_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="SYNC-STATUS-SNAPSHOT-WARNING. Runs the real status function on a host with both tables, with an empty snapshots directory, with statistics snapshots in it and without the directory. No [WARN] line and no snapshot text may appear, and the exit is 0. nft is a stub; no firewall change."
#
# meta:inventory.files="cli/lib/nftban/core/nftban_sync.sh"
# meta:inventory.binaries="bash"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="sync_status_no_snapshot_warning_v1242_test"
# meta:ta.owner="sync"
# meta:ta.module="sync"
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
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HBS_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
echo "subject: $REPO"
PASS=0; FAIL=0
eq(){ if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- want '$2', got '$1'"; fi; }
has(){ if [[ "$1" == *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is not in: ${1:0:400}"; fi; }
hasnt(){ if [[ "$1" != *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is in: ${1:0:400}"; fi; }
SB=$(mktemp -d); trap 'rm -rf "${SB:?}"' EXIT

mkdir -p "$SB/bin" "$SB/data"
cat > "$SB/bin/nft" <<'EOF'
#!/usr/bin/env bash
case "$*" in *"list tables"*) printf 'table ip nftban\ntable ip6 nftban\n' ;; *) printf 'table ip nftban {\n\tset whitelist_ipv4 {\n\t\ttype ipv4_addr\n\t}\n}\n' ;; esac
EOF
chmod 755 "$SB/bin/nft"
st(){ PATH="$SB/bin:$PATH" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_LOG_DIR="$SB" NFTBAN_RUN_DIR="$SB" bash -c '
    source "$NFTBAN_LIB_DIR/lib/env.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/core/nftban_sync.sh" >/dev/null 2>&1; set +eu; trap - ERR
    nftban_nft_count_set(){ echo 1; }; nftban_count_is_known(){ return 0; }
    nftban_sync_status' 2>&1; echo "rc=$?"; }
for k in absent empty stats; do
    rm -rf "$SB/data/snapshots"; [[ "$k" == absent ]] || mkdir "$SB/data/snapshots"; [[ "$k" == stats ]] && echo '{}' > "$SB/data/snapshots/snapshot-20261224-100000.json"
    o=$(st); has "$o" "whitelist_ipv4" "$k: the set list is printed"; hasnt "$o" "napshot" "$k: no snapshot text"; hasnt "$o" "WARN" "$k: no warning"; has "$o" "rc=0" "$k: exit 0"
done

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
