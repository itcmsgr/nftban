#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 P1: every support-bundle surface is redacted; no archive on failure
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="privacy-support-bundle-surfaces-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="privacy_support_bundle_surfaces_v1241_test"
# meta:ta.owner="security"
# meta:ta.module="privacy-redaction"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="180"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="BUG-PRIVACY-SUPPORT-BUNDLE-RAW-SURFACES-BYPASS-REDACTOR + BUG-SUPPORT-EMAIL-REPORTS-SENT-ARCHIVE-NOT-ATTACHED. Up to v1.240 nftban support copied conf.d/geoip/main.conf (GEOIP_MAXMIND_KEY), journal/log error lines, module status, mail.conf, cron, suricata and the module re-apply records into the archive WITHOUT the shared redactor, and still produced an archive when redaction failed. This drives the REAL collectors (S01-S07), the MANIFEST census (S08), support --quick (S09) and the publication decision _support_finalize (S10 failure: rc 3, nothing in the output dir, staging removed, the owner's five-line block; S11 success: one archive, mode 0600 under umask 022). Static rows: W01 (no delivery or public-attachment claim left in cmd_support.sh), W02 (.github docs), E01 (help EXIT CODES name rc 3 for support/config/debug/connector). In-memory/hermetic fixtures, PATH shims for journalctl/nftban/crontab/mailq/nft, documentation IPs (192.0.2.10), no traffic, no firewall change. The canary literal is test setup only; it is not a credential."
# meta:inventory.files="cli/lib/nftban/cli/cmd_support.sh,cli/lib/nftban/lib/nftban_redact.sh,.github/SUPPORT.md,.github/ISSUE_TEMPLATE/bug_report.yml,cli/lib/nftban/cli/cmd_config.sh,cli/lib/nftban/cli/cmd_debug.sh,cli/lib/nftban/cli/cmd_connector.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "${LIB_DIR}/../../.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
expect() { if [[ "$3" == "$2" ]]; then ok "$1: $3"; else bad "$1: expected [$2] got [$3]"; fi; }

W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
export F2PR_W="$W" F2PR_LIB="$LIB_DIR"

# ---- sdrv: one support surface -> one summary line (10_ §7.1, AFTER helper list) ----
cat > "$W/sdrv.sh" <<'SDRV'
#!/bin/bash
set -u
S=${1:?surface}; W=${F2PR_W:?}; L=${F2PR_LIB:?}; C=NFTBAN_CANARY_SECRET_9f3a
R="$W/srun-$S"; rm -rf -- "$R"; mkdir -m 0700 -- "$R" "$R/b" "$R/etc" "$R/log" "$R/data" "$R/shim" || exit 90
x() { awk -v n="$2" '$0 ~ "^"n"\\(\\) \\{" {f=1} f{print} f&&/^\}/{exit}' "$L/cli/$1"; }
shim() { printf '#!/bin/sh\nprintf "%%s\\n" "%s"\n' "$2" > "$R/shim/$1"; chmod 0755 "$R/shim/$1"; }
FN="_support_log _redact_unavailable _support_redaction_ready _support_redaction_failed _support_scrub_stream _support_redact_tree _support_redaction_census"
EXTRA=""
case "$S" in
  S01) CALL=_collect_geoip; mkdir -p "$R/etc/conf.d/geoip"
       printf 'GEOIP_PROVIDER="dbip"\nGEOIP_MAXMIND_KEY="%s_s01"\n' "$C" > "$R/etc/conf.d/geoip/main.conf" ;;
  S02) CALL=_collect_recent_errors; printf 'f2pr first line\nf2pr ERROR SMTP_PASS=%s_s02a\n' "$C" > "$R/log/f2pr.log"
       shim journalctl "f2pr ERROR token=${C}_s02b" ;;
  S03) CALL=_collect_recent_activity; shim journalctl "f2pr ban 192.0.2.10 api_key=${C}_s03" ;;
  S04) CALL=_collect_module_status; shim nftban "f2pr status api_key=${C}_s04"; mkdir -p "$R/etc/patterns.d/botscan"
       printf '# f2pr api_key=%s_s04o\n' "$C" > "$R/etc/patterns.d/botscan/override.local" ;;
  S05) CALL=_collect_mail_status; mkdir -p "$R/etc/conf.d"
       printf 'NFTBAN_SMTP_APIKEY="%s_s05a"\nnftban_smtp_pass="%s_s05b"\n' "$C" "$C" > "$R/etc/conf.d/mail.conf"
       shim mailq "F2PRQID 1024 f2pr@example.invalid api_key=${C}_s05c" ;;
  S06) CALL=_collect_cron_jobs; shim crontab "0 3 * * * /usr/sbin/nftban f2pr --token=${C}_s06" ;;
  S07) CALL=_support_redact_tree; mkdir -p "$R/b/misc"; printf 'f2pr\nSMTP_PASS=%s_s07\n' "$C" > "$R/b/misc/f2pr-unknown.txt" ;;
  S08) CALL=_support_write_manifest; printf '[REDACTION-UNAVAILABLE: do not share]\n' > "$R/b/f2pr-sec.txt"; printf 'Bundle ID: f2pr\n' > "$R/b/MANIFEST.txt" ;;
  S09) CALL=_f2pr_quick; FN="$FN _support_banner _cmd_support_quick"
       shim journalctl "f2pr ERROR token=${C}_s09"; shim nftban "f2pr"; shim nft "f2pr"
       EXTRA='declare -F _cmd_support_quick >/dev/null && _f2pr_quick(){ _cmd_support_quick > "$1/quick.out" 2>&1; }' ;;
  S10|S11) CALL=_f2pr_fin; FN="$FN _support_failed_block _support_finalize"
       mkdir -m 0700 -- "$R/out" "$R/st" "$R/st/nftban-support-f2pr"; printf 'f2pr\n' > "$R/st/nftban-support-f2pr/version.txt"
       [[ $S == S10 ]] && printf 'logs/f2pr.log\tsed rc=1\n' > "$R/st/.redaction-failures"
       EXTRA='declare -F _support_finalize >/dev/null && _f2pr_fin(){ local r=${1%/b}; _support_finalize "$r/st" nftban-support-f2pr "$r/out" "${EPOCHREALTIME:-0}" > "$r/fin.out" 2>&1; }' ;;
  *) echo "bad surface"; exit 91 ;;
esac
for f in $FN $CALL; do x cmd_support.sh "$f"; done > "$R/fns.sh"
[[ -n $EXTRA ]] && printf '%s\n' "$EXTRA" >> "$R/fns.sh"
env PATH="$R/shim:$PATH" NFTBAN_CONFIG_DIR="$R/etc" NFTBAN_LOG_DIR="$R/log" NFTBAN_DATA_DIR="$R/data" NFTBAN_LIB_DIR="$L" TMPDIR="$R" bash -c '
  umask 022; source "$NFTBAN_LIB_DIR/lib/nftban_redact.sh" 2>/dev/null; set +eu; source "$1/fns.sh"
  if declare -F "$2" >/dev/null; then rc=0; "$2" "$1/b" >/dev/null 2>&1 || rc=$?; echo "$rc" > "$1/rc"; else echo ABSENT > "$1/rc"; fi' _ "$R" "$CALL"
if [[ $S == S10 || $S == S11 ]]; then
  oe=$(find "$R/out" -mindepth 1 | wc -l); se=0; [[ -e $R/st ]] && se=1
  bl=$(grep -xcE 'Support bundle: FAILED|Reason: Sensitive-data redaction failed|Archive created: NO|Email sent: NO|Execution time: [0-9]+\.[0-9]s' "$R/fin.out" 2>/dev/null)
  md=$(stat -c %a -- "$R/out/nftban-support-f2pr.tar.gz" 2>/dev/null || echo NONE)
  echo "surface=$S rc=$(cat "$R/rc") out_entries=$oe stage_left=$se block_lines=${bl:-0} archive_mode=$md"; exit 0
fi
n=$(grep -rao "$C" "$R/b" | wc -l); fl=$(grep -ral "$C" "$R/b" | sed "s|^$R/b/||" | sort | paste -sd, -)
m=$(grep -cE 'REDACTION' "$R/b/MANIFEST.txt" 2>/dev/null)
echo "surface=$S canary=$n files=$fl rc=$(cat "$R/rc") manifest_redaction_lines=${m:-0}"
SDRV
chmod 0755 "$W/sdrv.sh"

echo "=== S01-S11 support surfaces ==="
while IFS='|' read -r id exp; do
    [[ -z "$id" ]] && continue
    expect "$id" "$exp" "$(bash "$W/sdrv.sh" "$id")"
done <<'ROWS'
S01|surface=S01 canary=0 files= rc=0 manifest_redaction_lines=0
S02|surface=S02 canary=0 files= rc=0 manifest_redaction_lines=0
S03|surface=S03 canary=0 files= rc=0 manifest_redaction_lines=0
S04|surface=S04 canary=0 files= rc=0 manifest_redaction_lines=0
S05|surface=S05 canary=0 files= rc=0 manifest_redaction_lines=0
S06|surface=S06 canary=0 files= rc=0 manifest_redaction_lines=0
S07|surface=S07 canary=0 files= rc=0 manifest_redaction_lines=0
S09|surface=S09 canary=0 files= rc=0 manifest_redaction_lines=0
S10|surface=S10 rc=3 out_entries=0 stage_left=0 block_lines=5 archive_mode=NONE
S11|surface=S11 rc=0 out_entries=1 stage_left=0 block_lines=0 archive_mode=600
ROWS
# S01 detail: the key line survives as [REDACTED]; S03 detail: the identifier is kept
grep -q '^GEOIP_MAXMIND_KEY="\[REDACTED\]"$' "$W/srun-S01/b/geoip/geoip-info.txt" \
    && ok "S01: geoip-info.txt keeps GEOIP_MAXMIND_KEY=\"[REDACTED]\"" || bad "S01: redacted key line missing"
n=$(grep -c '192\.0\.2\.10' "$W/srun-S03/b/activity/recent-bans.txt"); [[ $n -ge 1 ]] \
    && ok "S03: identifier 192.0.2.10 kept ($n line(s))" || bad "S03: identifier lost"
n=$(grep -c '=== Version ===\|=== Health ===' "$W/srun-S09/b/quick.out"); [[ $n -eq 2 ]] \
    && ok "S09: the other --quick sections still print" || bad "S09: other sections missing ($n)"

# S08: a marker anywhere is a recorded failure in the MANIFEST census
line="$(bash "$W/sdrv.sh" S08)"
m=$(sed -n 's/.*manifest_redaction_lines=\([0-9]*\).*/\1/p' <<<"$line")
if [[ ${m:-0} -ge 2 ]] && grep -qxF "$(printf 'REDACTION-UNAVAILABLE\tf2pr-sec.txt')" "$W/srun-S08/b/MANIFEST.txt" \
   && grep -qx 'redaction_status=FAILED' "$W/srun-S08/b/MANIFEST.txt"; then
    ok "S08: $line (MANIFEST names f2pr-sec.txt, status FAILED)"
else
    bad "S08: $line"
fi
# S10: causes on stderr by path and cause only, never content
grep -qx '\[SECURITY\]\[ERROR\] redaction failed: logs/f2pr.log: sed rc=1' "$W/srun-S10/fin.out" \
    && ok "S10: failure cause reported by path and cause" || bad "S10: cause line missing"
# S10 with a marker but no ledger entry still blocks publication
R="$W/srun-S12"; rm -rf -- "$R"; mkdir -m 0700 -- "$R" "$R/out" "$R/st" "$R/st/b"
printf '[REDACTION-FAILED: content withheld - do not share]\n' > "$R/st/b/x.txt"
out="$(env TMPDIR="$R" bash -c 'set +eu; for f in _support_failed_block _support_finalize; do awk -v n="$f" '"'"'$0 ~ "^"n"\\(\\) \\{" {f=1} f{print} f&&/^\}/{exit}'"'"' "$0/cli/cmd_support.sh"; done > "$1/fns.sh"; source "$1/fns.sh"; _support_finalize "$1/st" b "$1/out" "" >/dev/null 2>&1; echo "rc=$? out=$(find "$1/out" -mindepth 1 | wc -l) st=$([ -e "$1/st" ] && echo 1 || echo 0)"' "$LIB_DIR" "$R")"
expect "S10b marker-only failure blocks publication" "rc=3 out=0 st=0" "$out"

echo "=== W01 / W02 wording, E01 exit codes ==="
f="$LIB_DIR/cli/cmd_support.sh"
a=$(grep -cE "GitHub issue|Bundle sent to|attached bundle|supports attachments|to have NFTBan send it|base64 > bundle" "$f")
b=$(grep -cE "The archive is NOT attached|Share (it|this bundle|the bundle|the archive) privately" "$f")
[[ $a -eq 0 && $b -ge 3 ]] && ok "W01: no delivery/public-attachment claim ($a), honest text present ($b)" || bad "W01: claims=$a honest=$b"
n=$(grep -rhiE 'attach.*(tar\.gz|support bundle|this file to your)|attach your support bundle' "$REPO_ROOT/.github" 2>/dev/null | grep -viEc 'do not attach|never attach')
expect W02 0 "$n"
for c in cmd_support.sh cmd_config.sh cmd_debug.sh cmd_connector.sh; do
    n=$(grep -cE "^ +3 +.*[Rr]edaction" "$LIB_DIR/cli/$c")
    [[ $n -ge 1 ]] && ok "E01: $c documents rc 3 ($n)" || bad "E01: $c has no rc 3 line"
done
# --email never claims an attachment; the support code stops passing $3 to nftban_mail_send
n=$(grep -cE 'nftban_mail_send "\$email_body" "\$email_recipient" "' "$f")
expect "Q1 nftban_mail_send gets no attachment argument" 0 "$n"

echo
echo "=== privacy_support_bundle_surfaces_v1241: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
