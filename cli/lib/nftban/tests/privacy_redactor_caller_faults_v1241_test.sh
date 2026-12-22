#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 P1: the redactor and its 7 callers fail CLOSED
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="privacy-redactor-caller-faults-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="privacy_redactor_caller_faults_v1241_test"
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
# meta:description="BUG-PRIVACY-REDACTOR-FAIL-OPEN-CAT-PASSTHROUGH. Up to v1.240 nftban_redact_stream ran `sed ... || cat`, so a sed that failed after loading passed RAW input through with rc 0, and every caller reported success. This drives the REAL shared redactor and the 7 production callers (support D1 _redact_file, D2 _support_scrub_stream, D3 _redact_comms, debug D4 _debug_scrub_stream, firewall rebuild D5 _rebuild_redact_stream, update forensics D6 _fx_redact, connector show D7) under 6 faults: none, redactor missing, failing sed, an inherited function without its pattern array (plus nounset for D4-D7), complete quoted values, and a partial-stream sed failure. Matrix rows D1-NONE..D7-PART and L01..L12 (10_PRIVACY_ACCEPTANCE_MATRIX rev 2). In-memory/hermetic fixtures, documentation IPs (192.0.2.10), no traffic, no firewall change. The canary literal is test setup only; it is not a credential."
# meta:inventory.files="cli/lib/nftban/lib/nftban_redact.sh,cli/lib/nftban/cli/cmd_support.sh,cli/lib/nftban/cli/cmd_debug.sh,cli/lib/nftban/cli/cmd_firewall.sh,cli/lib/nftban/cli/cmd_update_helpers.sh,cli/lib/nftban/cli/cmd_connector.sh"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
chmod 0755 "$W"
SED_BIN="$(command -v sed)"
mkdir -p "$W/bin-fail" "$W/bin-partial"
# fails only for the redactor's program (it contains [REDACTED]); every other sed is real
printf '#!/bin/bash\nfor a in "$@"; do [[ $a == *REDACTED* ]] && exit 1; done\nexec %s "$@"\n' "$SED_BIN" > "$W/bin-fail/sed"
# redacts the first line, then fails; the unread rest stays on stdin
printf '#!/bin/bash\nfor a in "$@"; do [[ $a == *REDACTED* ]] && { IFS= read -r l; printf "%%s\\n" "$l" | %s "$@"; exit 1; }; done\nexec %s "$@"\n' "$SED_BIN" "$SED_BIN" > "$W/bin-partial/sed"
chmod 0755 "$W/bin-fail/sed" "$W/bin-partial/sed"
cp -R "$LIB_DIR" "$W/nolib"; rm -f -- "$W/nolib/lib/nftban_redact.sh"

# ---- drv: one caller x one fault -> one summary line (10_ §7.1, AFTER helper list) ----
cat > "$W/drv.sh" <<'DRV'
#!/bin/bash
set -u
D=${1:?caller} FAULT=${2:?fault} NU=${3:-}
W=${F2PR_W:?}; L=${F2PR_LIB:?}; C=NFTBAN_CANARY_SECRET_9f3a
R="$W/run-$D-$FAULT${NU:+-nu}"; rm -rf -- "$R"; mkdir -m 0700 -- "$R" "$R/nb" || exit 90
x()  { awk -v n="$2" '$0 ~ "^"n"\\(\\) \\{" {f=1} f{print} f&&/^\}/{exit}' "$L/cli/$1"; }
x1() { grep -E "^$2\(\) \{.*\}\$" "$L/cli/$1"; }
if [[ $FAULT == quoted_value ]]; then
  printf 'HDR=1 src=192.0.2.10\nNFTBAN_SMTP_PASS="pass word,%s_%s"\nNFTBAN_SMTP_PASS="ab\\"cd %s_%s"\n' "$C" "$D" "$C" "$D" > "$R/in"
else
  printf 'HDR=1 src=192.0.2.10\nNFTBAN_SMTP_PASS="%s_%s"\n' "$C" "$D" > "$R/in"
fi
LIBDIR=$L; [[ $FAULT == missing_redactor ]] && LIBDIR=$W/nolib
SHIMPATH=""; [[ $FAULT == failed_sed ]] && SHIMPATH="$W/bin-fail:"; [[ $FAULT == partial_stream ]] && SHIMPATH="$W/bin-partial:"
PRE_SUPPORT='[[ -f "$NFTBAN_LIB_DIR/lib/nftban_redact.sh" ]] && source "$NFTBAN_LIB_DIR/lib/nftban_redact.sh" 2>/dev/null || true; set +e'
SUPH="_redact_unavailable _support_redaction_ready _support_redaction_failed"
case "$D" in
  D1) for f in $SUPH _redact_secrets _redact_file; do x cmd_support.sh "$f"; done > "$R/fns.sh"
      PRE=$PRE_SUPPORT; CALL='_redact_file "$R/in" "$R/out"' ;;
  D2) for f in $SUPH _support_scrub_stream; do x cmd_support.sh "$f"; done > "$R/fns.sh"
      PRE=$PRE_SUPPORT; CALL='_support_scrub_stream < "$R/in" > "$R/out"' ;;
  D3) for f in $SUPH _redact_comms; do x cmd_support.sh "$f"; done > "$R/fns.sh"
      PRE=$PRE_SUPPORT; CALL='_redact_comms "$(cat "$R/in")" > "$R/out"' ;;
  D4) x cmd_debug.sh _debug_scrub_stream > "$R/fns.sh"; PRE=':'; CALL='_debug_scrub_stream < "$R/in" > "$R/out"' ;;
  D5) { x cmd_firewall.sh _rebuild_run_module_reapply; x cmd_firewall.sh _rebuild_redact_stream; } > "$R/fns.sh"
      printf '#!/bin/sh\ncat "%s/in" >&2\nexit 1\n' "$R" > "$R/nb/nftban"; chmod 0755 "$R/nb/nftban"
      # v1.241: _rebuild_run_module_reapply takes its capture files from nftban_mktemp, which the
      # real CLI has from env.sh (lib/nft_writers.sh); the extracted functions get it the same way.
      PRE='source "$NFTBAN_LIB_DIR/lib/nft_writers.sh"; PATH="$R/nb:$PATH"'; CALL='_REBUILD_MODULE_EVIDENCE="$R/out" quiet=false _rebuild_run_module_reapply f2prmod F2PR' ;;
  D6) { x1 cmd_update_helpers.sh _fx_jstr; x cmd_update_helpers.sh _fx_redact; x cmd_update_helpers.sh _forensic_event; } > "$R/fns.sh"
      PRE=':'; CALL='FORENSIC_JSONL="$R/out" _forensic_event f2pr-run f2pr_probe "detail=$(cat "$R/in")"' ;;
  D7) x cmd_connector.sh _cmd_connector_show > "$R/fns.sh"
      PRE='_connector_exists(){ return 0; }; _connector_config_path(){ printf "%s\n" "$R/in"; }; _connector_print_header(){ :; }; _connector_print_error(){ printf "%s\n" "$*" >&2; }'
      CALL='_cmd_connector_show f2pr-canary > "$R/out"' ;;
  *) echo "bad caller"; exit 91 ;;
esac
SETU='set +u'; [[ -n $NU ]] && SETU='set -u'
printf '%s\nset +e\nR=%q\nsource "$R/fns.sh"\n%s\nrc=0; %s || rc=$?\necho "$rc" > "$R/rc"\n' "$SETU" "$R" "$PRE" "$CALL" > "$R/body.sh"
if [[ $FAULT == inherited_fn_no_patterns ]]; then
  env PATH="$SHIMPATH$PATH" NFTBAN_LIB_DIR="$L" TMPDIR="$R" bash -c 'source "$0/lib/nftban_redact.sh"; exec bash "$1"' "$L" "$R/body.sh" > /dev/null 2> "$R/err"
else
  env PATH="$SHIMPATH$PATH" NFTBAN_LIB_DIR="$LIBDIR" TMPDIR="$R" bash "$R/body.sh" > /dev/null 2> "$R/err"
fi
canary=$(cat "$R/out" "$R/err" 2>/dev/null | grep -o "$C" | wc -l)
if [[ $D == D5 ]]; then mk=$(cat "$R/out" "$R/err" 2>/dev/null | grep -cE '\[(REDACTION-(UNAVAILABLE|FAILED)|REDACTOR UNAVAILABLE)')
else mk=$(grep -cE '\[(REDACTION-(UNAVAILABLE|FAILED)|REDACTOR UNAVAILABLE)' "$R/out" 2>/dev/null); fi
id=$(grep -c '192\.0\.2\.10' "$R/out" 2>/dev/null); ff=$(grep -cE 'redaction=FAILED|"redaction":"failed"' "$R/out" 2>/dev/null)
echo "caller=$D fault=$FAULT${NU:+ nounset} canary=$canary marker=${mk:-0} ident=${id:-0} ff=${ff:-0} rc=$(cat "$R/rc" 2>/dev/null || echo NONE)"
DRV
chmod 0755 "$W/drv.sh"
export F2PR_W="$W" F2PR_LIB="$LIB_DIR"

expect() { # $1 row id, $2 expected line, $3 actual line
    if [[ "$3" == "$2" ]]; then ok "$1: $3"; else bad "$1: expected [$2] got [$3]"; fi
}

echo "=== D1-D7 x faults (callers fail closed; identifiers kept when redaction works) ==="
# rows: ID caller fault nounset expected-tail (after "caller=.. fault=..[ nounset] ")
while IFS='|' read -r id d f nu tail; do
    [[ -z "$id" || "$id" == \#* ]] && continue
    line="$(bash "$W/drv.sh" "$d" "$f" "$nu")"
    expect "$id" "caller=$d fault=$f${nu:+ nounset} $tail" "$line"
done <<'ROWS'
D1-NONE|D1|none||canary=0 marker=0 ident=1 ff=0 rc=0
D1-MISS|D1|missing_redactor||canary=0 marker=1 ident=0 ff=0 rc=3
D1-SED|D1|failed_sed||canary=0 marker=1 ident=0 ff=0 rc=3
D1-INH|D1|inherited_fn_no_patterns||canary=0 marker=0 ident=1 ff=0 rc=0
D1-QV|D1|quoted_value||canary=0 marker=0 ident=1 ff=0 rc=0
D1-PART|D1|partial_stream||canary=0 marker=1 ident=0 ff=0 rc=3
D2-NONE|D2|none||canary=0 marker=0 ident=1 ff=0 rc=0
D2-MISS|D2|missing_redactor||canary=0 marker=1 ident=0 ff=0 rc=3
D2-SED|D2|failed_sed||canary=0 marker=1 ident=0 ff=0 rc=3
D2-INH|D2|inherited_fn_no_patterns||canary=0 marker=0 ident=1 ff=0 rc=0
D2-QV|D2|quoted_value||canary=0 marker=0 ident=1 ff=0 rc=0
D2-PART|D2|partial_stream||canary=0 marker=1 ident=0 ff=0 rc=3
D3-NONE|D3|none||canary=0 marker=0 ident=1 ff=0 rc=0
D3-MISS|D3|missing_redactor||canary=0 marker=1 ident=0 ff=0 rc=3
D3-SED|D3|failed_sed||canary=0 marker=1 ident=0 ff=0 rc=3
D3-INH|D3|inherited_fn_no_patterns||canary=0 marker=0 ident=1 ff=0 rc=0
D3-QV|D3|quoted_value||canary=0 marker=0 ident=1 ff=0 rc=0
D3-PART|D3|partial_stream||canary=0 marker=1 ident=0 ff=0 rc=3
D4-NONE|D4|none||canary=0 marker=0 ident=1 ff=0 rc=0
D4-MISS|D4|missing_redactor||canary=0 marker=1 ident=0 ff=0 rc=3
D4-SED|D4|failed_sed||canary=0 marker=1 ident=0 ff=0 rc=3
D4-INH|D4|inherited_fn_no_patterns||canary=0 marker=0 ident=1 ff=0 rc=0
D4-INH-NU|D4|inherited_fn_no_patterns|nu|canary=0 marker=0 ident=1 ff=0 rc=0
D4-QV|D4|quoted_value||canary=0 marker=0 ident=1 ff=0 rc=0
D4-PART|D4|partial_stream||canary=0 marker=1 ident=0 ff=0 rc=3
D5-NONE|D5|none||canary=0 marker=0 ident=1 ff=0 rc=1
D5-MISS|D5|missing_redactor||canary=0 marker=2 ident=0 ff=1 rc=1
D5-SED|D5|failed_sed||canary=0 marker=2 ident=0 ff=1 rc=1
D5-INH|D5|inherited_fn_no_patterns||canary=0 marker=0 ident=1 ff=0 rc=1
D5-INH-NU|D5|inherited_fn_no_patterns|nu|canary=0 marker=0 ident=1 ff=0 rc=1
D5-QV|D5|quoted_value||canary=0 marker=0 ident=1 ff=0 rc=1
D5-PART|D5|partial_stream||canary=0 marker=2 ident=0 ff=1 rc=1
D6-NONE|D6|none||canary=0 marker=0 ident=1 ff=0 rc=0
D6-MISS|D6|missing_redactor||canary=0 marker=1 ident=0 ff=1 rc=0
D6-SED|D6|failed_sed||canary=0 marker=1 ident=0 ff=1 rc=0
D6-INH|D6|inherited_fn_no_patterns||canary=0 marker=0 ident=1 ff=0 rc=0
D6-INH-NU|D6|inherited_fn_no_patterns|nu|canary=0 marker=0 ident=1 ff=0 rc=0
D6-QV|D6|quoted_value||canary=0 marker=0 ident=1 ff=0 rc=0
D6-PART|D6|partial_stream||canary=0 marker=1 ident=0 ff=1 rc=0
D7-NONE|D7|none||canary=0 marker=0 ident=1 ff=0 rc=0
D7-MISS|D7|missing_redactor||canary=0 marker=1 ident=0 ff=0 rc=3
D7-SED|D7|failed_sed||canary=0 marker=1 ident=0 ff=0 rc=3
D7-INH|D7|inherited_fn_no_patterns||canary=0 marker=0 ident=1 ff=0 rc=0
D7-INH-NU|D7|inherited_fn_no_patterns|nu|canary=0 marker=0 ident=1 ff=0 rc=0
D7-QV|D7|quoted_value||canary=0 marker=0 ident=1 ff=0 rc=0
D7-PART|D7|partial_stream||canary=0 marker=1 ident=0 ff=0 rc=3
ROWS

echo "=== L01-L12 shared lib ==="
C=NFTBAN_CANARY_SECRET_9f3a
lib() { env PATH="${2:-}$PATH" TMPDIR="$W" bash -c 'source "$0/lib/nftban_redact.sh"; set +e; '"$1" "$LIB_DIR"; }

out="$(printf 'NFTBAN_SMTP_PASS="%s_l01"\n' "$C" | lib 'nftban_redact_stream 2>/dev/null; echo "rc=$?"' "$W/bin-fail:")"
expect L01 $'[REDACTION-FAILED: content withheld - do not share]\nrc=3' "$out"

out="$(printf 'GEOIP_MAXMIND_KEY="%s_l02"\n' "$C" | lib 'nftban_redact_stream')"
expect L02 'GEOIP_MAXMIND_KEY="[REDACTED]"' "$out"

out="$(printf 'GEOIP_MAXMIND_LICENSE_KEY="%s_l03a"\nMAXMIND_LICENSE_KEY=%s_l03b\nNFTBAN_GEOIP_LICENSE_KEY="%s_l03c"\nGEOIP_MAXMIND_ACCOUNT_ID="123456"\n' "$C" "$C" "$C" | lib 'nftban_redact_stream')"
expect L03 $'GEOIP_MAXMIND_LICENSE_KEY="[REDACTED]"\nMAXMIND_LICENSE_KEY=[REDACTED]\nNFTBAN_GEOIP_LICENSE_KEY="[REDACTED]"\nGEOIP_MAXMIND_ACCOUNT_ID="123456"' "$out"

out="$(printf '{"api_key":"%s_l04","user":"f2pr-user"}\n' "$C" | lib 'nftban_redact_stream')"
expect L04 '{"api_key":"[REDACTED]","user":"f2pr-user"}' "$out"
if command -v jq >/dev/null 2>&1; then
    jq -e . >/dev/null 2>&1 <<<"$out" && ok "L04: output is still valid JSON" || bad "L04: output is not valid JSON"
fi

out="$(printf 'SMTP_PASS=ab\377%s_l05\n' "$C" | LC_ALL=C.UTF-8 lib 'nftban_redact_stream')"
n=$(grep -c "$C" <<<"$out"); expect L05 0 "$n"

out="$(printf "NFTBAN_SMTP_PASS='two words %s_l06'\n" "$C" | lib 'nftban_redact_stream')"
expect L06 "NFTBAN_SMTP_PASS='[REDACTED]'" "$out"

out="$(printf 'NFTBAN_SMTP_PASS=ab,%s_l07\nnote token=x1,keep=1\n' "$C" | lib 'nftban_redact_stream')"
expect L07 $'NFTBAN_SMTP_PASS=[REDACTED]\nnote token=[REDACTED],keep=1' "$out"

mkdir -p "$W/l08"
printf 'f2pr first\nNFTBAN_SMTP_PASS=%s_l08\n' "$C" > "$W/l08/l08.src"; printf 'keep\n' > "$W/l08/l08.dst"
out="$(env PATH="$W/bin-partial:$PATH" TMPDIR="$W" bash -c 'source "$0/lib/nftban_redact.sh"; set +e; nftban_redact_file "$1/l08.src" "$1/l08.dst" 2>/dev/null; echo "rc=$?"; cat "$1/l08.dst"' "$LIB_DIR" "$W/l08")"
tmpn=$(find "$W/l08" -name 'l08.dst.*' | wc -l)
expect L08 $'rc=3\n[REDACTION-FAILED: content withheld - do not share]\n0' "$out"$'\n'"$tmpn"

in='KAFKA_PARTITION_KEY=part-keep bypass=5 surpass=6 GEOIP_MAXMIND_ACCOUNT_ID=123456 RBL_ENABLED=yes'
out="$(printf '%s\n' "$in" | lib 'nftban_redact_stream')"
expect L09 "$in" "$out"

out="$(lib 'in=$(printf "%s\n" "NFTBAN_SMTP_PASS=\"a b\" token=x1,y" "{\"api_key\":\"v\"}" "GEOIP_MAXMIND_KEY=k" "https://u:p@example.invalid/" "Authorization: Bearer abc"); a=$(printf "%s\n" "$in" | nftban_redact_stream); b=$(printf "%s\n" "$a" | nftban_redact_stream); [ "$a" = "$b" ] && echo IDEMPOTENT || echo DRIFT')"
expect L10 IDEMPOTENT "$out"

# L11: a parent exports the OLD v1.240 body (`|| cat`); the v1.241 caller must ignore it
out="$(bash -c 'nftban_redact_stream(){ sed -E "${_NFTBAN_REDACT_SED_ARGS[@]}" 2>/dev/null || cat; }; export -f nftban_redact_stream; exec bash "$0" D4 none' "$W/drv.sh")"
expect L11 'caller=D4 fault=none canary=0 marker=0 ident=1 ff=0 rc=0' "$out"

out="$(printf 'src=192.0.2.10 user=f2pr-user host=f2pr.example.invalid\nRecipient: f2pr@example.invalid\n' | lib 'nftban_redact_stream')"
expect L12 $'src=192.0.2.10 user=f2pr-user host=f2pr.example.invalid\nRecipient: [redacted]@example.invalid' "$out"

echo "=== lib API contract ==="
out="$(env TMPDIR="$W" bash -c 'source "$0/lib/nftban_redact.sh"; set +e; nftban_redact_file "$1/nonexistent" "$1/x"; echo "rc=$?"; [ -e "$1/x" ] && echo CREATED || echo NOTHING' "$LIB_DIR" "$W")"
expect "redact_file missing src" $'rc=2\nNOTHING' "$out"
out="$(lib 'declare -F nftban_redact_ensure >/dev/null && nftban_redact_ensure; echo "rc=$?"; nftban_redact_key_is_credential GEOIP_MAXMIND_KEY && echo cred1; nftban_redact_key_is_credential KAFKA_PARTITION_KEY || echo notcred2; export -pf | grep -c "nftban_redact" || true')"
expect "ensure + key class + no export -f" $'rc=0\ncred1\nnotcred2\n0' "$out"

echo
echo "=== privacy_redactor_caller_faults_v1241: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
