#!/usr/bin/env bash
# =============================================================================
# NFTBan - service-alert mail survives the mail module debug footer (v1.240 missing-lib-loads sweep)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="service_alert_mail_debug_footer_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-08"
# meta:description="v1.240 missing-lib-loads sweep: the footer of core/nftban_mail.sh called nftban_module_loaded (core/nftban_output.sh) when NFTBAN_DEBUG_MODE=true, without the type -t guard its sibling report_* footers have. nftban-service-alert (set -Eeuo pipefail) never loads nftban_output.sh, so with debug mode on the source of the mail module returned 127 and the alert ended before the failure mail was sent. This test runs the REAL cli/sbin/nftban-service-alert end to end in a sandbox (config, log, data and share dirs under mktemp; NFTBAN_MAIL_METHOD=emulate writes the delivery to a JSONL sink; systemctl/journalctl are PATH shims) with NFTBAN_DEBUG_MODE=true. Pins: rc 0, no 'command not found', exactly one emulated delivery to the configured recipient. Control: NFTBAN_DEBUG_MODE=false also delivers. With MAIL_REF_SRC=<previous nftban_mail.sh> the debug run must FAIL on that file (negative control: nonzero rc or 'command not found', no delivery). No real mail, no network, no firewall change."
# meta:input="cli/sbin/nftban-service-alert, cli/lib/nftban/core/nftban_mail.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,cp,mkdir,grep,flock"
# meta:inventory.files="cli/sbin/nftban-service-alert,cli/lib/nftban/core/nftban_mail.sh"
# meta:inventory.binaries="bash,mktemp,cp,mkdir,grep,flock"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_LOG_DIR,NFTBAN_DATA_DIR,NFTBAN_SHARE_DIR,MAIL_REF_SRC"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="service_alert_mail_debug_footer_v1240_test"
# meta:ta.owner="mail"
# meta:ta.module="mail"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$HERE/.." && pwd)"
ALERT="$(cd "$LIB/../../sbin" && pwd)/nftban-service-alert"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin"
# Read-only diagnostics the alert collects: shimmed so the test never reads the host units.
printf '#!/bin/sh\necho "shim $0 $*"\nexit 0\n' > "$SB/bin/systemctl"
cp "$SB/bin/systemctl" "$SB/bin/journalctl"
chmod 0755 "$SB/bin/systemctl" "$SB/bin/journalctl"

# mk_tree <dir> <mail src>: lib/ + core/ with the given mail module
mk_tree() {
    mkdir -p "$1"
    cp -r "$LIB/lib" "$1/lib"
    cp -r "$LIB/core" "$1/core"
    cp "$2" "$1/core/nftban_mail.sh"
}

# run_case <lib dir> <debug true|false> <tag>: the REAL nftban-service-alert, sandboxed
run_case() {
    local dir="$1" dbg="$2" tag="$3" rc=0
    mkdir -p "$SB/$tag/etc" "$SB/$tag/log" "$SB/$tag/data" "$SB/$tag/share"
    cat > "$SB/$tag/etc/nftban.conf" <<EOF
NFTBAN_DEBUG_MODE="$dbg"
NFTBAN_MAIL_ENABLED="true"
NFTBAN_MAIL_RECIPIENT="ops@example.invalid"
NFTBAN_MAIL_METHOD="emulate"
NFTBAN_MAIL_EMULATE_SINK="$SB/$tag/sink.jsonl"
EOF
    PATH="$SB/bin:$PATH" NFTBAN_LIB_DIR="$dir" NFTBAN_CONFIG_DIR="$SB/$tag/etc" \
    NFTBAN_LOG_DIR="$SB/$tag/log" NFTBAN_DATA_DIR="$SB/$tag/data" NFTBAN_SHARE_DIR="$SB/$tag/share" \
        bash "$ALERT" nftban-test-unit.service > "$SB/$tag/out" 2>&1 || rc=$?
    local n=0
    [[ -f "$SB/$tag/sink.jsonl" ]] && n="$(grep -c '"recipient":"ops@example.invalid"' "$SB/$tag/sink.jsonl" || true)"
    echo "rc=$rc"
    echo "deliveries=${n:-0}"
    cat "$SB/$tag/out"
}

echo "=== service_alert_mail_debug_footer_v1240 ==="
mk_tree "$SB/full" "$LIB/core/nftban_mail.sh"

out="$(run_case "$SB/full" true dbg)"
if grep -qx "rc=0" <<<"$out" && grep -qx "deliveries=1" <<<"$out" \
   && ! grep -qE "command not found|unbound variable" <<<"$out"; then
    ok "NFTBAN_DEBUG_MODE=true: the real service-alert loads the mail module and delivers (rc 0, one delivery)"
else no "debug run: $(tr '\n' '|' <<<"${out:0:1500}")"; fi

out="$(run_case "$SB/full" false nodbg)"
if grep -qx "rc=0" <<<"$out" && grep -qx "deliveries=1" <<<"$out"; then
    ok "control: NFTBAN_DEBUG_MODE=false delivers (rc 0, one delivery)"
else no "non-debug control: $(tr '\n' '|' <<<"${out:0:1500}")"; fi

if [[ -n "${MAIL_REF_SRC:-}" ]]; then
    mk_tree "$SB/ref" "$MAIL_REF_SRC"
    out="$(run_case "$SB/ref" true refdbg)"
    if { grep -q "command not found" <<<"$out" || ! grep -qx "rc=0" <<<"$out"; } && grep -qx "deliveries=0" <<<"$out"; then
        ok "negative control: the reference mail module ends the alert before delivery in debug mode"
    else no "negative control did not reproduce on the reference file: $(tr '\n' '|' <<<"${out:0:1500}")"; fi
fi

echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
