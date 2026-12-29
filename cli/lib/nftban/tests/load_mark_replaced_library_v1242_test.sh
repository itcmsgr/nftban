#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - load_mark_replaced_library_v1242_test
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="load_mark_replaced_library_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="update"
# meta:ta.id="load_mark_replaced_library_v1242_test"
# meta:ta.owner="update"
# meta:ta.module="update-library-replacement"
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
# meta:description="UPDATE-01 class: a package update replaces the libraries under a running process. A library whose load mark is set but which lacks a function that other files load on demand must load again, keep a held lock descriptor and not fail on readonly names. Also: the redactor works after the swap from the v1.240 writers library, names a missing helper and never prints the content."
# meta:inventory.files="cli/lib/nftban/lib,cli/lib/nftban/core"
# meta:inventory.binaries="bash,mktemp,sed,grep"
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

# library|function that other files load it for on demand
PAIRS='lib/nft_writers.sh|nftban_mktemp
lib/nft_writers.sh|nftban_mktemp_dir
lib/nft_writers.sh|nftban_exec_stdio_only
lib/nft_writers.sh|nftban_whitelist_exact_stored
lib/boot_projection.sh|nftban_boot_content_state_repair
lib/module_authority.sh|nftban_botscan_action_mode_resolve
lib/module_authority.sh|nftban_geoban_switched_off
lib/module_authority.sh|nftban_login_mode_resolve
lib/module_authority.sh|nftban_mail_enabled_effective
lib/nft_ipc.sh|nftban_whitelist_line_is_ownership_only
lib/nftban_pro.sh|nftban_pro_consent_effective
lib/service_control.sh|nftban_activation_steps
lib/nftban_config_kv.sh|nftban_config_kv_read
lib/nftban_config_kv.sh|nftban_kv_quote
lib/nftban_config_kv.sh|nftban_kv_unquote
lib/nftban_secret.sh|nftban_curl_opt
lib/nftban_secret.sh|nftban_secret_read
lib/nftban_forward.sh|nftban_forward_bypass_scan
lib/nftban_forward.sh|nftban_forward_published_dnat
lib/nftban_forward.sh|_nftban_fwd_egress_check
core/nftban_firewall_conflicts.sh|_nftban_detect_external_load
core/nftban_health_fixes.sh|_nftban_hf_reinstall_cmd'
echo "== A: a marked library without the function loads again =="
while IFS='|' read -r lib fn; do
    out=$(NFTBAN_LIB_DIR="$LIBROOT" bash -c '
        set -Eeuo pipefail
        source "$1/$2"; unset -f "$3"; source "$1/$2"
        declare -F "$3" >/dev/null && echo LOADED' _ "$LIBROOT" "$lib" "$fn" 2>&1) || true
    [[ "${out##*$'\n'}" == LOADED ]] && ok "A $lib: $fn" || no "A $lib: $fn" "$out"
done <<<"$PAIRS"

echo "== B: a second load keeps a held lock descriptor; a complete library is not run again =="
out=$(NFTBAN_LIB_DIR="$LIBROOT" bash -c '
    set -Eeuo pipefail
    source "$1/lib/nft_writers.sh"; _NFTBAN_WRITERS_FD=7
    unset -f nftban_mktemp; source "$1/lib/nft_writers.sh"; echo "fd=$_NFTBAN_WRITERS_FD"
    nftban_mktemp() { echo kept; }; source "$1/lib/nft_writers.sh"; nftban_mktemp' _ "$LIBROOT" 2>&1) || true
[[ "$out" == $'fd=7\nkept' ]] && ok "B descriptor kept, complete library skipped" || no "B" "$out"

# What the running process of a start version has loaded: v1.236 to v1.239 only the mark and the
# section function, v1.240 also nftban_root_lock_path, v1.241.1 everything.
cat > "$W/old.sh" <<'OLD'
old_process() {
    _NFTBAN_NFT_WRITERS_LOADED=1; _NFTBAN_WRITERS_FD=7
    case "$1" in
        1.240.0) nftban_root_lock_path() { :; } ;;
        1.241.1) unset _NFTBAN_NFT_WRITERS_LOADED; source "$2/lib/nft_writers.sh"; _NFTBAN_WRITERS_FD=7 ;;
    esac
}
OLD
echo "== C: redactor and mail module after the swap, by start version =="
for from in 1.238.4 1.239.3 1.240.0 1.241.1; do for loc in C en_US.UTF-8 el_GR.UTF-8 zh_CN.UTF-8; do
    rc=0
    out=$(printf 'detail=ok password=SYNTHCANARY42\n' | LC_ALL="$loc" NFTBAN_LIB_DIR="$LIBROOT" bash -c '
        set -Eeuo pipefail
        source "$3"; old_process "$2" "$1"
        source "$1/lib/nftban_redact.sh"; nftban_redact_stream; echo "fd=$_NFTBAN_WRITERS_FD"' _ "$LIBROOT" "$from" "$W/old.sh" 2>"$W/err") || rc=$?
    [[ $rc -eq 0 && "$out" == *"detail=ok"*"fd=7" && "$out" != *SYNTHCANARY42* && "$(<"$W/err")" != *"redaction failed"* ]] \
        && ok "C from $from, $loc: redaction works, lock descriptor kept" || no "C from $from, $loc rc=$rc" "$out $(<"$W/err")"
done
    out=$(NFTBAN_LIB_DIR="$LIBROOT" NFTBAN_DATA_DIR="$W/data" NFTBAN_LOG_DIR="$W/log" bash -c '
        set -Eeuo pipefail
        source "$3"; old_process "$2" "$1"
        source "$1/core/nftban_mail.sh" >/dev/null 2>&1 || true
        f=$(nftban_mktemp gate) && [[ -f "$f" ]] && rm -f "$f" && echo MAIL_OK' _ "$LIBROOT" "$from" "$W/old.sh" 2>&1) || true
    [[ "$out" == *MAIL_OK ]] && ok "C from $from: the mail module has its scratch file" || no "C mail from $from" "$out"
done

echo "== D: fail-closed, and the cause is named =="
mkdir -p "$W/lib"; cp "$LIBROOT/lib/nftban_redact.sh" "$W/lib/"
rc=0
out=$(printf 'password=SYNTHCANARY42\n' | bash -c 'source "$1/lib/nftban_redact.sh" 2>/dev/null; nftban_redact_stream' _ "$W" 2>&1) || rc=$?
[[ $rc -ne 0 && "$out" != *SYNTHCANARY42* ]] && ok "D no helper: rc $rc, content withheld" || no "D rc=$rc" "$out"
[[ "$out" == *"nftban_mktemp is not loaded"* ]] && ok "D the message names the missing helper" || no "D message" "$out"

echo "load_mark_replaced_library_v1242: PASS=$P FAIL=$F"
[[ $F -eq 0 ]]
