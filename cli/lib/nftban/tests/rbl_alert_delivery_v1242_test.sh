#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - RBL alerts are sent
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="rbl_alert_delivery_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BUG-RBL-ALERTS-NEVER-DELIVERED-FROM-CLI. The RBL alert loads the mail library and the mail goes out; the test command says so only then, uses the same recipient rule as the real alert, and names the reason when it does not send. Emulated transport, reserved documentation address, no network."
#
# meta:inventory.files="cli/lib/nftban/core/nftban_rbl.sh,cli/lib/nftban/cli/cmd_rbl.sh,install/systemd/nftban-rbl-check.service"
# meta:inventory.binaries="bash"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="rbl_alert_delivery_v1242_test"
# meta:ta.owner="rbl"
# meta:ta.module="rbl"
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

go(){ local d="$SB/$1"; shift; mkdir -p "$d/etc/conf.d/rbl" "$d/data/state" "$d/run" "$d/log" "$d/cache"
    OUT="$(env NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$d/etc" NFTBAN_DATA_DIR="$d/data" NFTBAN_RUN_DIR="$d/run" NFTBAN_LOG_DIR="$d/log" NFTBAN_CACHE_DIR="$d/cache" \
        NFTBAN_MAIL_METHOD=emulate NFTBAN_MAIL_EMULATE_SINK="$d/sink" NFTBAN_MAIL_RETRY_BACKOFF=0,0,0 TMPDIR="$SB" "$@" timeout 60 bash -c '
        source "$NFTBAN_LIB_DIR/lib/env.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/cmd_rbl.sh" >/dev/null 2>&1; set +e
        nftban_cmd_rbl_alert test --ip 192.0.2.10' 2>&1)"; RC=$?; SENT="$(cat "$d/sink" 2>/dev/null)"; }
go a NFTBAN_RBL_ALERT_EMAIL=rbl@prot.example.test
has "$SENT" '"recipient":"rbl@prot.example.test"' "the alert reaches the mail transport"
eq "$RC" 0 "exit code 0"; has "$OUT" "handed to the mail system for: rbl@prot.example.test" "the command says it"
go a NFTBAN_RBL_ALERT_EMAIL=rbl@prot.example.test
eq "$(grep -c . <<< "$SENT")" 1 "the same alert again within 12 hours is not sent"; eq "$RC" 1 "exit code 1"
has "$OUT" "in the last 12 hours" "the reason is named"; hasnt "$OUT" "✅" "no success text"
go b NFTBAN_MAIL_RECIPIENT=admin@prot.example.test
has "$SENT" '"recipient":"admin@prot.example.test"' "without an RBL address the general recipient is used, as in the real alert"
go c NFTBAN_MAIL_RECIPIENT=
eq "$RC" 1 "no recipient: exit code 1"; has "$OUT" "no mail recipient configured" "the reason is named"; eq "$SENT" "" "nothing is sent"
go d NFTBAN_RBL_ALERT_EMAIL=rbl@prot.example.test NFTBAN_MAIL_METHOD=sendmail NFTBAN_SENDMAIL_BIN=/bin/false
eq "$RC" 1 "transport fails: exit code 1"; hasnt "$OUT" "✅" "no success text"
go d NFTBAN_RBL_ALERT_EMAIL=rbl@prot.example.test
has "$SENT" "rbl@prot.example.test" "after a failure the next try is not held back"
u="$(grep '^ReadWritePaths=' "$REPO/install/systemd/nftban-rbl-check.service")"
has "$u" "/var/lib/nftban" "the RBL unit can store a mail that cannot be sent now"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
