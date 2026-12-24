#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - update_record_and_summary_v1242_test
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_record_and_summary_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="update"
# meta:ta.id="update_record_and_summary_v1242_test"
# meta:ta.owner="update"
# meta:ta.module="update-report-truth"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_systemd="false"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="UPDATE-01 run record and UPDATE-02/-07 summary: with redaction unavailable the fixed harmless fields survive, everything else is withheld and the record says incomplete. Security, redaction, step errors, an unknown feeds state and a pending restart are counted and shown with effect and next action; no Action needed NONE beside them; one summary."
# meta:inventory.files="cli/lib/nftban/cli/cmd_update_helpers.sh,cli/lib/nftban/cli/cmd_update.sh"
# meta:inventory.binaries="bash,mktemp,grep,sort,python3"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
set -Eeuo pipefail
LIBROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
P=0; F=0
ok(){ P=$((P+1)); echo "  PASS $1"; }
no(){ F=$((F+1)); echo "  FAIL $1"; [[ -z "${2:-}" ]] || printf '%s\n' "$2" | sed 's/^/      | /'; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT

export NFTBAN_LIB_DIR="$W/nolib" NFTBAN_LOG_DIR="$W/log" UPDATE_LOG_FILE="$W/update.log"
mkdir -p "$W/bin" "$W/boot"; printf '#!/bin/sh\nexit 0\n' > "$W/bin/systemctl"
printf '#!/bin/sh\necho 6.8.0-49-generic\n' > "$W/bin/uname"; chmod +x "$W/bin/systemctl" "$W/bin/uname"
export PATH="$W/bin:$PATH" _NFTBAN_BOOT_DIR="$W/boot" _NFTBAN_REBOOT_MARKER="$W/reboot-required"
# shellcheck source=/dev/null
NFTBAN_LIB_DIR="$LIBROOT" source "$LIBROOT/core/nftban_output.sh"
export NFTBAN_LIB_DIR="$W/nolib"; unset -f nftban_redact_stream 2>/dev/null || true
# shellcheck source=/dev/null
source "$LIBROOT/cli/cmd_update_helpers.sh"
set +e
export FORENSIC_JSONL="$W/run.jsonl"

echo "== A: redaction unavailable (no redactor library) =="
_forensic_event R1 run_start "mode=update" "from=1.240.0" "to=1.241.1; password=SYNTHCANARY42" "pid=123" 2>/dev/null
_forensic_event R1 run_end "state=COMMITTED" "new_version=1.242.0" "rc=0" 2>/dev/null
rec=$(<"$W/run.jsonl"); end=$(tail -n 1 "$W/run.jsonl")
[[ "$end" == *'"state":"COMMITTED"'* && "$end" == *'"new_version":"1.242.0"'* && "$end" == *'"rc":"0"'* ]] \
    && ok "A run_end keeps state, new_version, rc" || no "A run_end" "$end"
[[ "$end" == *'"redaction":"failed"'* && "$end" == *'"record":"incomplete"'* && "$end" == *'"withheld_values":"2"'* ]] \
    && ok "A record marked incomplete with the number" || no "A mark" "$end"
[[ "$rec" != *SYNTHCANARY42* ]] && ok "A no unredacted value" || no "A LEAK" "$rec"
_forensic_event R1 x "state=token SYNTHCANARY42" "rc=1 SYNTHCANARY42" "to=1.2.3-SYNTHCANARY42" 2>/dev/null
[[ "$(<"$W/run.jsonl")" != *SYNTHCANARY42* ]] && ok "A a changed form under a safe key is withheld" || no "A LEAK under a safe key"
python3 -c 'import json,sys; [json.loads(l) for l in open(sys.argv[1])]' "$W/run.jsonl" && ok "A valid JSON" || no "A JSON"

echo "== B: findings are counted and explained =="
printf '%s\n' '2026-12-24T10:00:00Z [INFO] ok' \
  '[SECURITY][ERROR] redaction failed (temp file) - content suppressed' \
  '  feeds: UNAVAILABLE — result could not be established (rc=1); this is NOT a clean result' \
  '2026-12-24T10:00:01Z [ERROR] step broke' '2026-12-24T10:00:02Z [WARN] plain warning' > "$W/i.log"
: > "$W/boot/vmlinuz-6.8.0-49-generic"; : > "$W/boot/vmlinuz-6.8.0-101-generic"; : > "$W/boot/vmlinuz-9.9.9-1-rescue-x"
_NFTBAN_RUN_ERROR_LINES=()
n=$(grep -c '"redaction":"failed"' "$W/run.jsonl")
_update_log ERROR "backup step failed" 2>/dev/null
_update_classify_warnings "$W/i.log" 0; _update_collect_findings
[[ "$_NFTBAN_WARN_REAL" -eq 7 ]] && ok "B 7 items counted" || no "B count=$_NFTBAN_WARN_REAL" "$(printf '%s\n' "${_NFTBAN_WARN_REAL_LINES[@]}")"
out=$(_update_render_actionable_warnings "$W/run" "$W/i.log")
for s in "run record incomplete: redaction failed in $n event(s)" "running 6.8.0-49-generic, installed 6.8.0-101-generic" "redaction failed (temp file)" \
         "feeds: UNAVAILABLE" "nftban feeds status" "step broke" "backup step failed" "plain warning" "plan a restart"; do
    [[ "$out" == *"$s"* ]] && ok "B shows: $s" || no "B lacks: $s" "$out"
done
[[ "$(grep -c 'effect:' <<<"$out")" -eq 6 && "$(grep -c 'next:' <<<"$out")" -eq 6 ]] && ok "B effect and next action for each finding" || no "B advice" "$out"

echo "== C: a clean run stays clean =="
rm -f "$W/boot/vmlinuz-6.8.0-101-generic"; [[ "$(_update_final_summary COMMITTED 1 2 3 0 PASS)" == *"Run record:"*"INCOMPLETE (redaction failed in $n event(s))"* ]] && ok "B the summary says that the record is incomplete" || no "B Run record line"
: > "$W/run.jsonl"; _NFTBAN_RECORD_WITHHELD=0; _NFTBAN_RUN_ERROR_LINES=()
echo '2026-12-24T10:00:00Z [INFO] ok' > "$W/i.log"
_update_classify_warnings "$W/i.log" 0; _update_collect_findings
[[ "$_NFTBAN_WARN_REAL" -eq 0 && -z "$(_update_render_actionable_warnings "$W/run" "$W/i.log")" ]] && ok "C nothing counted, nothing shown" || no "C" "$_NFTBAN_WARN_REAL"
: > "$W/reboot-required"; _update_pending_restart >/dev/null && ok "C restart marker is seen" || no "C marker"
rm -f "$W/reboot-required"

echo "== D: one summary, never NONE beside a finding =="
eval "$(sed -n '/^_update_finalize_verdict() {/,/^}/p' "$LIBROOT/cli/cmd_update.sh")"
nftban_install_state_classify() { echo COMMITTED; }
_update_record_is_current() { return 0; }
_update_write_history() { :; }; _update_render_module_off_info() { :; }; _update_session_whitelist_hint() { :; }
# shellcheck disable=SC2034  # read by _update_finalize_verdict through dynamic scope
verdict() (
    _install_state_file="$W/install_state"; echo INSTALL_STATE=COMMITTED > "$_install_state_file"
    _installer_state=COMMITTED current_version=1.240.0 new_version=1.242.0 install_type=deb _update_duration=5
    _summary_warnings=0 health_status=0 _ilog_file="$W/i.log" _ilog_before_lines=0 source=github NFTBAN_DATA_DIR="$W/data"
    _update_classify_warnings "$W/i.log" 0; _update_collect_findings; _update_finalize_verdict 2>&1 )
out=$(verdict)
[[ "$(grep -c 'Action needed:' <<<"$out")" -eq 1 && "$out" == *"Action needed:"*NONE* ]] && ok "D clean: one line, NONE" || no "D clean" "$out"
[[ "$(grep -c 'Update summary' <<<"$out")" -eq 1 && "$(grep -c 'Upgrade readiness:' <<<"$out")" -eq 1 && "$(grep -c 'Log: ' <<<"$out")" -eq 1 ]] && ok "D one summary" || no "D summaries" "$out"
echo '[SECURITY][ERROR] redaction failed (temp file) - content suppressed' > "$W/i.log"
out=$(verdict)
[[ "$out" == *"Action needed:"*"review 1 item(s)"* && "$out" != *NONE* && "$out" == *PASS_WITH_WARN* ]] && ok "D error: never NONE" || no "D error" "$out"
rm -f "$W/i.log"; out=$(verdict)
[[ "$out" != *NONE* && "$out" == *"could not be read"* ]] && ok "D unreadable log: never NONE" || no "D unreadable" "$out"

echo "update_record_and_summary_v1242: PASS=$P FAIL=$F"
[[ $F -eq 0 ]]
