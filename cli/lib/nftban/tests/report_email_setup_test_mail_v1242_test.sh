#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - the test mail of report email-setup is sent
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="report_email_setup_test_mail_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BUG-REPORT-EMAIL-SETUP-TEST-MAIL-WRONG-ARGUMENT-ORDER. Runs the real email-setup dialogue with the real mail library and a stub sendmail program that stores the mail. The mail must go to the address that was typed, with the test text. A sendmail failure must be said. The manual configuration hint names the keys that NFTBan reads."
#
# meta:inventory.files="cli/lib/nftban/cli/cmd_report.sh,cli/lib/nftban/core/nftban_mail.sh"
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="report_email_setup_test_mail_v1242_test"
# meta:ta.owner="reporting"
# meta:ta.module="report"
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

mkdir -p "$SB/bin" "$SB/etc/conf.d"
cp "$REPO/etc/nftban/conf.d/mail.conf" "$SB/etc/conf.d/"
printf '#!/bin/sh\n[ "$1" = -bv ] && exit 0\ncat > "%s/mail"\nexit "${SENDMAIL_RC:-0}"\n' "$SB" > "$SB/bin/sendmail"; chmod 755 "$SB/bin/sendmail"
setup(){ rm -f "$SB/mail"
    printf 'admin@host.example\n1\ny\n' | PATH="$SB/bin:$PATH" NFTBAN_SENDMAIL_BIN="$SB/bin/sendmail" NFTBAN_POSTFIX_BIN=/nonexistent NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" \
    NFTBAN_DATA_DIR="$SB" NFTBAN_LOG_DIR="$SB" NFTBAN_RUN_DIR="$SB" bash -c 'source "$NFTBAN_LIB_DIR/lib/env.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/core/nftban_mail.sh"; source "$NFTBAN_LIB_DIR/cli/cmd_report.sh" >/dev/null 2>&1; set +eu; trap - ERR
        nftban_panel_get_admin_email(){ :; }; nftban_report_cmd_email_setup' 2>&1; }
o=$(setup); hasnt "$o" "Test email failed" "the dialogue does not report a failure"; hasnt "$o" "Invalid email address" "the address is given as the address"
m=$(cat "$SB/mail" 2>/dev/null); has "$m" "To: admin@host.example" "the mail goes to the typed address"; has "$m" "This is a test email" "the mail has the test text"
o=$(SENDMAIL_RC=75 setup); has "$o" "Test email failed" "a failed sendmail is said"
h=$(grep -E '^ *echo "  [123]\. (Edit|Set):' "$LIB/cli/cmd_report.sh")
has "$h" 'NFTBAN_MAIL_RECIPIENT=' "the hint names NFTBAN_MAIL_RECIPIENT"; has "$h" 'NFTBAN_MAIL_ENABLED=' "the hint names NFTBAN_MAIL_ENABLED"; has "$h" 'mail.conf.local' "the hint names the override file"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
