#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 P1: the config CLI never prints credential values
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="privacy-config-cli-redaction-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="privacy_config_cli_redaction_v1241_test"
# meta:ta.owner="security"
# meta:ta.module="privacy-redaction"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="300"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:description="BUG-PRIVACY-CONFIG-CLI-PRINTS-CREDENTIAL-VALUES. Up to v1.240 nftban config show printed MaxMind keys (GEOIP_MAXMIND_KEY in geoip/main.conf, GEOIP_MAXMIND_LICENSE_KEY in main.conf.local) and NFTBAN_CONNECTOR_WEBHOOK_PASS/TOKEN raw, and config get/defaults/overrides/diff printed every credential with no redaction at all. This drives the REAL nftban_cmd_config over a planted config tree (6 canary-bearing keys, 6 benign keys): show text/--json (C01/C02), get geoip (C03), get mail --json (C04), defaults connectors (C05), overrides mail (C06), diff (C07), the redactor missing (C08) and the classifier jq call failing (C09) both fail CLOSED with rc 3 and no values, and C10 pins ONE classification: the shared lib key class and the schema classifier agree on every schema key and a fixed corpus except exactly the 4 explicit sensitive:false exemptions. Needs jq. Hermetic: no host config is read; documentation-only values. The canary literal is test setup only; it is not a credential."
# meta:inventory.files="cli/lib/nftban/cli/cmd_config.sh,cli/lib/nftban/core/nftban_config_schema.sh,cli/lib/nftban/data/config-schema.json,cli/lib/nftban/lib/nftban_redact.sh"
# meta:inventory.binaries="jq"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
expect() { if [[ "$3" == "$2" ]]; then ok "$1: $3"; else bad "$1: expected [$2] got [$3]"; fi; }
command -v jq >/dev/null 2>&1 || { echo "  [FAIL] jq is required (the config CLI depends on it)"; exit 1; }

W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
JQ_BIN="$(command -v jq)"
mkdir -p "$W/bin-jqfail"
# fails only the classifier call (it binds --argjson sens)
printf '#!/bin/bash\nfor a in "$@"; do [[ $a == sens ]] && exit 5; done\nexec %s "$@"\n' "$JQ_BIN" > "$W/bin-jqfail/jq"
chmod 0755 "$W/bin-jqfail/jq"
cp -R "$LIB_DIR" "$W/nolib"; rm -f -- "$W/nolib/lib/nftban_redact.sh"
export F2PR_W="$W" F2PR_LIB="$LIB_DIR"

cat > "$W/cdrv.sh" <<'CDRV'
#!/bin/bash
set -u
V=${1:?verb}; FAULT=${2:-none}; W=${F2PR_W:?}; L=${F2PR_LIB:?}; C=NFTBAN_CANARY_SECRET_9f3a
R="$W/crun-$V-$FAULT"; rm -rf -- "$R"; mkdir -m 0700 -- "$R" "$R/etc" "$R/etc/conf.d" "$R/etc/conf.d/geoip" || exit 90
printf 'NFTBAN_COLLECT_LOG_SINGLE_PASS="f2pr-keep-1"\n' > "$R/etc/nftban.conf"
printf '# --- MAIL Configuration ---\nNFTBAN_SMTP_PASS="%s_c5"\n' "$C" > "$R/etc/nftban.conf.local"
printf 'NFTBAN_SMTP_HOST="f2pr-keep-6"\nNFTBAN_SMTP_PASS="%s_c4"\n' "$C" > "$R/etc/conf.d/mail.conf"
printf 'NFTBAN_CONNECTOR_WEBHOOK_AUTH="f2pr-keep-2"\nNFTBAN_CONNECTOR_ELASTICSEARCH_AUTH="f2pr-keep-3"\nNFTBAN_CONNECTOR_WEBHOOK_API_KEY_HEADER="f2pr-keep-4"\nNFTBAN_CONNECTOR_WEBHOOK_PASS="%s_c3a"\nNFTBAN_CONNECTOR_WEBHOOK_TOKEN="%s_c3b"\n' "$C" "$C" > "$R/etc/conf.d/connectors.conf"
printf 'GEOIP_PROVIDER="dbip"\nGEOIP_MAXMIND_ACCOUNT_ID="f2pr-keep-5"\nGEOIP_MAXMIND_KEY="%s_c1"\n' "$C" > "$R/etc/conf.d/geoip/main.conf"
printf 'GEOIP_MAXMIND_LICENSE_KEY="%s_c2"\n' "$C" > "$R/etc/conf.d/geoip/main.conf.local"
case "$V" in
  show) A=(show) ;; show-json) A=(show --json) ;; get-geoip) A=(get geoip) ;; get-mail-json) A=(get mail --json) ;;
  defaults-connectors) A=(defaults connectors) ;; overrides-mail) A=(overrides mail) ;; diff) A=(diff) ;;
  *) echo "bad verb"; exit 91 ;;
esac
LIBDIR=$L; [[ $FAULT == missing_redactor ]] && LIBDIR=$W/nolib
SHIM=""; [[ $FAULT == jq_fail ]] && SHIM="$W/bin-jqfail:"
env PATH="$SHIM$PATH" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_CONFIG_DIR="$R/etc" NFTBAN_CONFD_DIR="$R/etc/conf.d" \
    NFTBAN_LOCAL_CONF="$R/etc/nftban.conf.local" TMPDIR="$R" bash -c '
  R=$1; shift; set +eu; source "$NFTBAN_LIB_DIR/cli/cmd_config.sh" >/dev/null 2>&1; set +eu
  rc=0; nftban_cmd_config "$@" > "$R/out" 2> "$R/err" || rc=$?; echo "$rc" > "$R/rc"' _ "$R" "${A[@]}"
n=$(cat "$R/out" "$R/err" 2>/dev/null | grep -o "$C" | wc -l); red=$(grep -o '\[REDACTED\]' "$R/out" 2>/dev/null | wc -l)
keep=$(grep -oE 'f2pr-keep-[0-9]' "$R/out" 2>/dev/null | sort -u | wc -l)
echo "verb=$V fault=$FAULT canary=$n redacted=$red keep=$keep rc=$(cat "$R/rc" 2>/dev/null || echo NONE)"
CDRV
chmod 0755 "$W/cdrv.sh"

echo "=== C01-C09 config verbs ==="
while IFS='|' read -r id verb fault exp; do
    [[ -z "$id" ]] && continue
    expect "$id" "verb=$verb fault=$fault $exp" "$(bash "$W/cdrv.sh" "$verb" "$fault")"
done <<'ROWS'
C01|show|none|canary=0 redacted=5 keep=6 rc=0
C02|show-json|none|canary=0 redacted=5 keep=6 rc=0
C03|get-geoip|none|canary=0 redacted=1 keep=1 rc=0
C04|get-mail-json|none|canary=0 redacted=3 keep=1 rc=0
C05|defaults-connectors|none|canary=0 redacted=2 keep=3 rc=0
C06|overrides-mail|none|canary=0 redacted=1 keep=0 rc=0
C07|diff|none|canary=0 redacted=2 keep=0 rc=0
C08|show|missing_redactor|canary=0 redacted=0 keep=0 rc=3
C09|show|jq_fail|canary=0 redacted=0 keep=0 rc=3
ROWS
# the dispatcher prints its banner before every sub-command (pre-existing, also on --json): judge the JSON body
sed -n '/^{/,$p' "$W/crun-show-json-none/out" | jq -e . >/dev/null 2>&1 && ok "C02: --json body is valid JSON" || bad "C02: --json output is not JSON"
sed -n '/^{/,$p' "$W/crun-get-mail-json-none/out" | jq -e '.success == true' >/dev/null 2>&1 && ok "C04: JSON envelope valid" || bad "C04: JSON envelope broken"
n=$(grep -c '<not in defaults>' "$W/crun-diff-none/out"); [[ $n -ge 1 ]] && ok "C07: '<not in defaults>' placeholder kept" || bad "C07: placeholder lost"
n=$(grep -c 'Config values withheld' "$W/crun-show-missing_redactor/out"); expect "C08: withheld notice on stdout" 1 "$n"

echo "=== C10 one classification: lib key class == schema classifier (except explicit exemptions) ==="
out="$(env NFTBAN_LIB_DIR="$LIB_DIR" TMPDIR="$W" bash -c 'set +eu; export NFTBAN_LIB_DIR; source "$NFTBAN_LIB_DIR/core/nftban_config_schema.sh" >/dev/null 2>&1; set +eu
  declare -F nftban_redact_key_is_credential >/dev/null || _nftban_config_redactor_ready
  declare -F nftban_redact_key_is_credential >/dev/null || { echo ABSENT; exit 0; }
  S=$NFTBAN_LIB_DIR/data/config-schema.json; m=0; e=0
  while IFS= read -r k; do a=0; b=0; nftban_redact_key_is_credential "$k" && a=1; nftban_config_key_is_sensitive "$k" && b=1; [ $a = $b ] && continue
    if [ $a = 1 ] && [ "$(jq -r --arg k "$k" ".properties[\$k].sensitive" "$S")" = false ]; then e=$((e+1)); else m=$((m+1)); echo "MISMATCH $k"; fi
  done < <(jq -r ".properties|keys[]" "$S"; printf "%s\n" GEOIP_MAXMIND_KEY GEOIP_MAXMIND_LICENSE_KEY MAXMIND_LICENSE_KEY FOO_TOKEN f2pr_api_key KAFKA_PARTITION_KEY bypass surpass)
  echo "mismatch=$m exemptions=$e"')"
expect C10 "mismatch=0 exemptions=4" "$out"

echo
echo "=== privacy_config_cli_redaction_v1241: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
