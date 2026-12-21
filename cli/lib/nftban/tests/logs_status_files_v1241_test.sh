#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: `nftban logs status` lists the NFTBan log files (read-only)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="logs-status-files-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="logs_status_files_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="logs"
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
# meta:description="UX-LOGS-COMMAND-ONLY-RETENTION-NO-STATUS-NO-BANNER (HANDLES 1219). Up to v1.240 `nftban logs status` was 'Unknown logs subcommand: status' (rc 2) and bare `nftban logs` printed the usage only. Sources the REAL cmd_logs.sh with NFTBAN_LOG_DIR pointing at a sandbox (two active logs, one in a subdirectory, plus rotated .1 / -YYYYMMDD / .gz copies): `logs status` and bare `logs` list the active files with size and last write, count the rotated copies, name `nftban logs retention status`, rc 0, and write nothing (directory listing and mtimes identical before/after); a missing directory is UNKNOWN with rc 1; an unreadable one is UNKNOWN (non-root only). NFTBAN_TEST_SUBJECT can point at another copy of cmd_logs.sh (BEFORE run). Hermetic sandbox."
# meta:inventory.files="cli/lib/nftban/cli/cmd_logs.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUBJECT="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/cli/cmd_logs.sh}"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'chmod -R u+rwx "$W" 2>/dev/null; rm -rf -- "$W"' EXIT

L="$W/log"; mkdir -p "$L/suricata"
printf '%2048s' x > "$L/nftban.log"
printf 'eve\n' > "$L/suricata/eve.json"
printf 'old\n' > "$L/nftban.log.1"
printf 'old\n' > "$L/nftban.log-20261201"
printf 'old\n' > "$L/nftban.log.2.gz"

run_logs() {  # $1 = log dir, rest = args
    local d="$1"; shift
    ( export NFTBAN_LOG_DIR="$d"
      # shellcheck source=/dev/null
      source "$SUBJECT" >/dev/null 2>&1 || exit 97
      set +e
      nftban_cmd_logs "$@"; echo "rc=$?" ) 2>&1
}
snap() { find "$L" -printf '%P %s %T@\n' | LC_ALL=C sort; }

echo "=== logs status ==="
before=$(snap)
out=$(run_logs "$L" status)
[[ "$out" == *"rc=0"* ]] && ok "S1 logs status rc 0" || bad "S1 rc: $(tail -1 <<<"$out")"
grep -qE '^  nftban\.log +2\.0 KiB  last write [0-9]{4}-[0-9]{2}-[0-9]{2} ' <<<"$out" \
    && grep -qE '^  suricata/eve\.json +4 B  last write ' <<<"$out" \
    && ok "S2 active files listed with size and last write (subdirectory included)" || bad "S2 listing: $out"
grep -q '2 active file(s)' <<<"$out" && grep -q '3 rotated/compressed copies' <<<"$out" \
    && ok "S3 rotated copies counted, not listed" || bad "S3 totals: $(grep 'active file' <<<"$out")"
grep -q 'Retention policy: nftban logs retention status' <<<"$out" && ok "S4 names the retention command" \
    || bad "S4 no retention pointer"
[[ "$(snap)" == "$before" ]] && ok "S5 read-only: nothing in the log dir changed" || bad "S5 the log dir changed"
out=$(run_logs "$L")
grep -q '2 active file(s)' <<<"$out" && [[ "$out" == *"rc=0"* ]] && ok "B1 bare logs runs status" || bad "B1 bare logs: $out"
out=$(run_logs "$W/absent" status)
grep -q 'UNKNOWN: .* does not exist' <<<"$out" && [[ "$out" == *"rc=1"* ]] \
    && ok "M1 missing directory: UNKNOWN, rc 1" || bad "M1: $out"
if [[ $EUID -ne 0 ]]; then
    chmod 000 "$L"
    out=$(run_logs "$L" status)
    chmod 755 "$L"
    grep -q 'UNKNOWN: .* cannot be read' <<<"$out" && ok "U1 unreadable directory: UNKNOWN" || bad "U1: $out"
else
    echo "  [INFO] U1 skipped as root (root reads a mode-000 directory)"
fi

echo "=== logs_status_files: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
