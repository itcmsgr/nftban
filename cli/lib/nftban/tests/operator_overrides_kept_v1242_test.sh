#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - mail setup and update auto enable keep the settings of the administrator
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="operator_overrides_kept_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="BUG-MAIL-SETUP-REPLACES-OVERRIDE-FILE. nftban mail setup and nftban update auto enable change only the keys they ask about; every other line of mail.conf.local and update.conf.local stays, comments and order included. A file that the shell cannot read is refused and stays as it was. Recorded systemctl, reserved example addresses, no mail, no root."
#
# meta:inventory.files="cli/lib/nftban/cli/cmd_mail.sh,cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/lib/nftban_config_kv.sh"
# meta:inventory.binaries="bash,jq"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="operator_overrides_kept_v1242_test"
# meta:ta.owner="mail"
# meta:ta.module="mail"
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
# =============================================================================
# shellcheck disable=SC1090  # the sourced files are written by this test
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HBS_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
echo "subject: $REPO"
PASS=0; FAIL=0
# A locale that is not installed prints a warning in every program: use C then.
[[ -z "$(bash -c : 2>&1)" ]] || export LC_ALL=C
eq(){ if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- want '$2', got '$1'"; fi; }
SB=$(mktemp -d); trap 'rm -rf "${SB:?}"' EXIT

mkdir -p "$SB/bin" "$SB/etc/conf.d"; C="$SB/etc/conf.d"
cp "$REPO/etc/nftban/conf.d/mail.conf" "$REPO/etc/nftban/conf.d/stats.conf" "$C/"; : > "$SB/etc/nftban.conf"; : > "$C/update.conf"
printf '#!/bin/sh\necho "$*" >> "%s/sc"\nexit 0\n' "$SB" > "$SB/bin/systemctl"; chmod 755 "$SB/bin/systemctl"
# A copy: fixed paths of older versions point to the test directory, and the root check of
# update auto enable is passed for a normal user. Both apply to every version under test.
cp -r "$LIB" "$SB/lib"; sed -i "s|=\"/etc/nftban/conf.d/|=\"$C/|" "$SB/lib/cli/cmd_mail.sh"
sed -i 's/\[\[ \$EUID -ne 0 \]\]/[[ 0 -ne 0 ]]/' "$SB/lib/cli/cmd_update.sh"
run(){ # <file> <function> <args>
    PATH="$SB/bin:$PATH" NFTBAN_LIB_DIR="$SB/lib" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB" NFTBAN_LOG_DIR="$SB" NFTBAN_RUN_DIR="$SB" bash -c 'source "$NFTBAN_LIB_DIR/lib/env.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/lib/cmd_common.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/$1" >/dev/null 2>&1; set +e; shift; "$@"' _ "$@" > "$SB/out" 2>&1; }
mail(){ run cmd_mail.sh nftban_cmd_mail setup "$@"; }
auto(){ run cmd_update.sh _update_auto_enable "$@"; }

echo "== mail setup"
f="$C/mail.conf.local"
printf '%s\n' '# my relay' 'NFTBAN_MAIL_SYSTEM="smtp"' 'NFTBAN_SMTP_HOST="relay.host.example"   # do not change' 'NFTBAN_MAIL_RECIPIENT="old@host.example"' '' "NFTBAN_SMTP_PASS='kept-1'" '# end' > "$f"; chmod 640 "$f"
printf '%s\n' '# my relay' 'NFTBAN_MAIL_SYSTEM="smtp"' 'NFTBAN_SMTP_HOST="relay.host.example"   # do not change' 'NFTBAN_MAIL_RECIPIENT="ops@host.example"' '' "NFTBAN_SMTP_PASS='kept-1'" '# end' 'NFTBAN_MAIL_ENABLED="YES"' > "$SB/want"
before=$(cat "$f"); mail ops@host.example --dry-run; eq "$(cat "$f")" "$before" "--dry-run changes nothing"
mail ops@host.example; eq "$?" 0 "mail setup: exit code 0"
eq "$(cat "$f")" "$(cat "$SB/want")" "only the two keys changed; SMTP settings and comments are kept"
eq "$(stat -c %a "$f")" 640 "mode 0640"
mail ops@host.example; eq "$(cat "$f")" "$(cat "$SB/want")" "a second run changes nothing"
printf '%s\n' 'NFTBAN_MAIL_RECIPIENT="a@host.example"' 'NFTBAN_SMTP_PORT="587"' 'NFTBAN_MAIL_RECIPIENT="b@host.example"' > "$f"
mail ops@host.example; eq "$?/$(source "$f"; echo "$NFTBAN_MAIL_RECIPIENT/$NFTBAN_SMTP_PORT")" "0/ops@host.example/587" "a key written twice: the new address is in effect"
printf '%s\n' 'NFTBAN_SMTP_HOST="relay.host.example' > "$f"; before=$(cat "$f")
mail ops@host.example; rc=$?; eq "$((rc != 0))/$(cat "$f")" "1/$before" "a file the shell cannot read: refused, not replaced"
rm -f "$f"; mail ops@host.example; eq "$?/$(source "$f"; echo "$NFTBAN_MAIL_ENABLED/$NFTBAN_MAIL_RECIPIENT")/$(stat -c %a "$f")" "0/YES/ops@host.example/640" "no file yet: created"

echo "== update auto enable"
f="$C/update.conf.local"
printf '%s\n' '# my window' 'NFTBAN_UPDATE_AUTO_ENABLED="false"' 'NFTBAN_UPDATE_CHANNEL="stable"' '# end' > "$f"; chmod 640 "$f"
printf '%s\n' '# my window' 'NFTBAN_UPDATE_AUTO_ENABLED="true"' 'NFTBAN_UPDATE_CHANNEL="stable"' '# end' 'NFTBAN_UPDATE_NOTIFY_EMAIL="ops@host.example"' > "$SB/want"
auto ops@host.example; eq "$?" 0 "update auto enable: exit code 0"
eq "$(cat "$f")" "$(cat "$SB/want")" "only the two keys changed; other settings and comments are kept"
eq "$(stat -c %a "$f")" 640 "mode stays"
printf '%s\n' 'NFTBAN_UPDATE_CHANNEL="stable' > "$f"; before=$(cat "$f"); : > "$SB/sc"
auto ops@host.example; rc=$?; eq "$((rc != 0))/$(cat "$f")/$(grep -c 'enable --now' "$SB/sc")" "1/$before/0" "a file the shell cannot read: refused, not replaced, timers not switched"
rm -f "$f"; auto ops@host.example; eq "$?/$(source "$f"; echo "$NFTBAN_UPDATE_AUTO_ENABLED/$NFTBAN_UPDATE_NOTIFY_EMAIL")/$(stat -c %a "$f")" "0/true/ops@host.example/640" "no file yet: created"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
