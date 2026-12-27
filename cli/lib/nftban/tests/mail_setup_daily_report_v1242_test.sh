#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - mail setup promises only the email that is sent
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="mail_setup_daily_report_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BUG-MAIL-SETUP-NOTIFICATION-TRIGGERS-HAVE-NO-READER. mail setup --all switches on the daily report email (its real settings and timer) and no longer writes keys that nothing reads; the status shows the state of the real settings; old files with these keys are accepted. Recorded systemctl, reserved example addresses, no mail."
#
# meta:inventory.files="install/systemd/nftban-report-daily.service,cli/lib/nftban/cli/cmd_mail.sh,cli/lib/nftban/cli/cmd_report.sh,etc/nftban/conf.d/mail.conf"
# meta:inventory.binaries="bash"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="mail_setup_daily_report_v1242_test"
# meta:ta.owner="mail"
# meta:ta.module="mail"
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

mkdir -p "$SB/bin" "$SB/etc/conf.d"; C="$SB/etc/conf.d"
cp "$REPO/etc/nftban/conf.d/mail.conf" "$REPO/etc/nftban/conf.d/stats.conf" "$C/"; : > "$SB/etc/nftban.conf"
cat > "$SB/bin/systemctl" <<EOF
#!/bin/sh
case "\$*" in
  *enable*--now*nftban-report-daily.timer*) echo "\$*" >> "$SB/sc"; : > "$SB/on" ;;
  *is-active*nftban-report-daily.timer*) if [ -e "$SB/on" ]; then echo active; else echo inactive; exit 3; fi ;;
esac
EOF
chmod 755 "$SB/bin/systemctl"
# The old version has fixed paths below /etc/nftban: it runs on a copy with the test directory.
cp -r "$LIB" "$SB/lib"; sed -i "s|=\"/etc/nftban/conf.d/|=\"$C/|" "$SB/lib/cli/cmd_mail.sh"
mail(){ PATH="$SB/bin:$PATH" NFTBAN_LIB_DIR="$SB/lib" NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB" NFTBAN_LOG_DIR="$SB" NFTBAN_RUN_DIR="$SB" bash -c 'source "$NFTBAN_LIB_DIR/lib/env.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/lib/cmd_common.sh" >/dev/null 2>&1; source "$NFTBAN_LIB_DIR/cli/cmd_mail.sh" >/dev/null 2>&1; set +e; nftban_cmd_mail "$@"' _ "$@" 2>&1; }
val(){ ( set +u; source "$1"; printf '%s' "${!2:-}" ); }
o=$(mail setup --show); has "$o" "Daily report: off" "before: the daily report is off"
hasnt "$o" "On Ban:" "no line for an email at each ban"; hasnt "$o" "Health Critical:" "no line for an email at critical health"
o=$(mail setup ops@host.example --all --dry-run); has "$o" "daily report email to ops@host.example" "--dry-run says what --all does"; [[ ! -e "$C/stats.conf.local" ]]; eq $? 0 "--dry-run writes nothing"
o=$(mail setup ops@host.example --all)
eq "$(val "$C/stats.conf.local" STATS_EMAIL_ENABLED)/$(val "$C/stats.conf.local" STATS_EMAIL_RECIPIENTS)" "true/ops@host.example" "--all writes the settings that the report reads"
has "$(cat "$SB/sc" 2>/dev/null)" "nftban-report-daily.timer" "--all switches the timer on"
has "$o" "Daily report: on" "the result shows the real state"; hasnt "$o" "All enabled" "it does not say that everything is on"
eq "$(grep -cE 'NFTBAN_MAIL_(ON_|DAILY)' "$C/mail.conf.local")" 0 "no key is written that nothing reads"
has "$(mail setup --show)" "to ops@host.example" "status: on, with the address"
printf 'STATS_EMAIL_ENABLED="true"\nSTATS_EMAIL_RECIPIENTS="reports@host.example"\n' > "$C/stats.conf.local"
mail setup ops@host.example --all >/dev/null; eq "$(val "$C/stats.conf.local" STATS_EMAIL_RECIPIENTS)" "reports@host.example" "an own report recipient stays"
rm -f "$SB/on"; has "$(mail setup --show)" "timer is not active" "settings without the timer are not shown as on"
rm -f "$C/stats.conf.local"; printf 'NFTBAN_MAIL_ENABLED="YES"\nNFTBAN_MAIL_RECIPIENT="ops@host.example"\nNFTBAN_MAIL_ON_BAN="YES"\n' > "$C/mail.conf.local"
o=$(mail setup --show); has "$o" "Not applied:" "an old file with the keys: said that they do nothing"; has "$o" "Recipient: ops@host.example" "and the file still works"
mail setup ops@host.example >/dev/null; [[ ! -e "$C/stats.conf.local" ]]; eq $? 0 "without --all the daily report is not touched"

# B1-045: the unit of the daily report can hand a mail to the mail server of this host; no other unit can.
U="$REPO/install/systemd"; box(){ grep -hE '^ReadWritePaths=' "$1" | tr ' =' '\n\n' | sed 's/^-//' | grep -E '^/var/(spool|mail|log/exim)' | LC_ALL=C sort -u | tr '\n' ' '; }
eq "$(box "$U/nftban-report-daily.service")" "/var/log/exim /var/log/exim4 /var/mail /var/spool/clientmqueue /var/spool/exim /var/spool/exim4 /var/spool/mail /var/spool/mqueue /var/spool/postfix " "the daily report opens the mail folders, and only these"
eq "$(grep -hE '^ReadWritePaths=' "$U/nftban-report-daily.service" | grep -cE '(^|[ =])/var/(spool|mail|log/exim)')" 0 "a mail folder that does not exist does not stop the unit"
has "$(cat "$U/nftban-report-daily.service")" "ProtectSystem=strict" "the rest stays closed"
o=""; for f in "$U"/*.service; do [[ "$f" == */nftban-report-daily.service ]] || [[ -z "$(box "$f")" ]] || o+="${f##*/} "; done
eq "$o" "" "no other unit has them"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
