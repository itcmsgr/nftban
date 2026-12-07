#!/usr/bin/env bash
# =============================================================================
# NFTBan - inline sudo / root-shell guidance test (v1.142 UX-C6)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="cli_sudo_hint_v142_test"
# meta:type="test"
# meta:version="2.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-05-29"
# meta:description="v1.142 UX-C6, v1.240 OPEN_POLKIT_WORDING_REWORD — asserts that the _v142_sudo_hint helper emits the root-shell re-run form to STDERR with an inline VAR=value placeholder and the polkit operator-role pointer (nftban polkit groups list), that NO helper prints a 'sudo VAR=value' form any more (polkit architecture, owner 2026-11-30), that the anti-pattern 'export VAR=value; sudo nftban X' is explicitly warned against, that root callers get no output, that json_mode='true' suppresses the chrome, and that the helper is invoked by the three existing privilege-check helpers (cmd_require_root, nftban_require_root, nftban_require_root_or_exit) via either direct call or defensive fallback."
# meta:input="cli/lib/nftban/lib/cmd_common.sh, cli/lib/nftban/lib/strict.sh, cli/lib/nftban/core/nftban_security.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash"
# meta:inventory.files="cli/lib/nftban/lib/cmd_common.sh,cli/lib/nftban/lib/strict.sh,cli/lib/nftban/core/nftban_security.sh"
# meta:inventory.binaries="bash"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_BIN"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="cli_sudo_hint_v142_test"
# meta:ta.owner="cli"
# meta:ta.module="sudo-hint"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$SCRIPT_DIR/../../../.." && pwd)
export NFTBAN_LIB_DIR="$REPO/cli/lib/nftban"
export NFTBAN_NONINTERACTIVE=1

PASS=0; FAIL=0; FAILED=()
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s (%s)\n' "$1" "$2"; FAIL=$((FAIL+1)); FAILED+=("$1"); }

assert_contains_stderr() {
    local label="$1" needle="$2" stderr="$3"
    if [[ "$stderr" == *"$needle"* ]]; then ok "$label"; else no "$label" "missing '$needle' from stderr"; fi
}
assert_not_contains() {
    local label="$1" needle="$2" hay="$3"
    if [[ "$hay" != *"$needle"* ]]; then ok "$label"; else no "$label" "contained forbidden '$needle'"; fi
}

# Run a snippet sourcing cmd_common.sh, capturing stdout + stderr separately.
# cmd_common.sh re-asserts `set -Eeuo pipefail` AFTER its source completes, so
# the snippet must explicitly re-disable -e via `set +e` AFTER source for any
# non-zero-returning call (cmd_error returns 1) to continue execution.
run_cmd_common() {
    local snippet="$1"
    local sb; sb=$(mktemp -d -t nftban-sudo.XXXXXX)
    set +e
    bash -c "
        set +e
        export NFTBAN_LIB_DIR='$NFTBAN_LIB_DIR'
        source '$NFTBAN_LIB_DIR/lib/cmd_common.sh' 2>/dev/null || true
        set +e   # cmd_common.sh re-asserts -e; we override.
        $snippet
    " >"$sb/out" 2>"$sb/err"
    # shellcheck disable=SC2034  # LAST_RC is read by some test rows
    LAST_RC=$?
    set -e
    LAST_OUT=$(cat "$sb/out")
    LAST_ERR=$(cat "$sb/err")
    rm -rf "$sb"
}

echo "=========================================================="
echo "v1.142 UX-C6 — _v142_sudo_hint inline guidance"
echo "=========================================================="

# T1 — direct invocation of _v142_sudo_hint emits BOTH forms to STDERR
echo "--- T1: both re-run forms appear on STDERR ---"
run_cmd_common '_v142_sudo_hint "ban an IP" "false"; echo "STDOUT_MARKER"'
assert_not_contains "T1 no sudo form (polkit architecture, v1.240)" "sudo VAR=value" "$LAST_ERR"
assert_not_contains "T1 no '# sudo user' label (v1.240)" "# sudo user" "$LAST_ERR"
assert_contains_stderr "T1 root-shell form mentions /usr/lib/nftban/bin/nftban" "/usr/lib/nftban/bin/nftban <command>" "$LAST_ERR"
assert_contains_stderr "T1 root-shell form '# root shell'" "# root shell" "$LAST_ERR"
assert_contains_stderr "T1 polkit operator role named" "PolicyKit/polkit (nftban group)" "$LAST_ERR"
assert_contains_stderr "T1 points at the role listing" "nftban polkit groups list" "$LAST_ERR"
assert_contains_stderr "T1 operation name passes through" "Need root for \"ban an IP\"" "$LAST_ERR"
assert_contains_stderr "T1 STDOUT untouched" "STDOUT_MARKER" "$LAST_OUT"

# T2 — the anti-pattern (export first, elevate in a separate command) is explicitly warned against.
# v1.236: worded without a literal 'sudo nftban ...' example (polkit wording sweep, v128 PR-A).
echo "--- T2: anti-pattern warning ---"
assert_contains_stderr "T2 anti-pattern warning text" "elevate in a separate command" "$LAST_ERR"
assert_contains_stderr "T2 anti-pattern reason explained" "export is dropped" "$LAST_ERR"

# T3 — inline env preservation contract is explicit
echo "--- T3: inline env preservation language ---"
assert_contains_stderr "T3 'on the same command line'" "Put VAR=value on the same command line" "$LAST_ERR"
assert_not_contains "T3 no 'sudo boundary' wording (v1.240)" "sudo boundary" "$LAST_ERR"

# T4 — json_mode='true' suppresses the hint chrome
echo "--- T4: json_mode='true' → no stderr output ---"
run_cmd_common '_v142_sudo_hint "json call" "true"'
if [[ -z "$LAST_ERR" ]]; then
    ok "T4 json_mode=true → empty stderr (no chrome)"
else
    no "T4 json_mode silenced" "got stderr: ${LAST_ERR:0:120}"
fi

# T5 — non-root cmd_require_root emits the hint via the wired helper
echo "--- T5: cmd_require_root (non-root) emits hint via _v142_sudo_hint ---"
run_cmd_common '
    # Simulate non-root by overriding EUID resolution in the helper.
    # cmd_require_root reads "${EUID:-$(id -u)}"; we shadow with id.
    EUID=1000  # bash reserves EUID as readonly; this assignment is a no-op
               # on most bash builds — fall back to overriding id.
    id() {
        if [[ "${1:-}" == "-u" ]]; then echo 1000; else command id "$@"; fi
    }
    # Force the non-root path: when EUID is read-only, the test relies on
    # cmd_require_root falling back to $(id -u). To be safe, we override the
    # EUID test directly by re-defining cmd_require_root via the underlying
    # logic. Cleaner approach: call _v142_sudo_hint directly for non-root
    # case (the hint helper does not gate on EUID itself; the caller does).
    cmd_require_root_test() {
        # Mirror of cmd_require_root non-root branch:
        cmd_error "PolicyKit/polkit authorization failed or insufficient privileges" "false"
        _v142_sudo_hint "ban an IP" "false"
        return 1
    }
    cmd_require_root_test || true
'
assert_contains_stderr "T5 ERROR header present (via cmd_error)" "PolicyKit" "$LAST_ERR"
assert_not_contains "T5 no sudo form (v1.240)" "sudo VAR=value" "$LAST_ERR"
assert_contains_stderr "T5 root-shell form present" "VAR=value /usr/lib/nftban/bin/nftban <command>     # root shell" "$LAST_ERR"

# T6 — structural check on cmd_require_root: returns 0 on the success
# branch, calls _v142_sudo_hint on the non-root branch. Bash's EUID is
# readonly so we can't simulate root cleanly in a subshell; instead we
# assert the function body has the correct shape via source inspection.
echo "--- T6: cmd_require_root shape (source inspection) ---"
CMD_REQUIRE_ROOT_SRC=$(sed -n '/^cmd_require_root() {/,/^}/p' "$NFTBAN_LIB_DIR/lib/cmd_common.sh")
if [[ "$CMD_REQUIRE_ROOT_SRC" == *"_v142_sudo_hint"* ]]; then
    ok "T6 cmd_require_root invokes _v142_sudo_hint on non-root branch"
else
    no "T6 wiring" "_v142_sudo_hint call not found in cmd_require_root"
fi
if [[ "$CMD_REQUIRE_ROOT_SRC" == *"return 0"* ]]; then
    ok "T6 cmd_require_root has explicit 'return 0' on success branch"
else
    no "T6 success-branch return" "no 'return 0' found"
fi
if [[ "$CMD_REQUIRE_ROOT_SRC" == *"EUID:-\$(id -u)"* ]]; then
    ok "T6 cmd_require_root still uses portable EUID resolution"
else
    no "T6 EUID resolution" "expected '\${EUID:-\$(id -u)}' fallback"
fi

# T7 — anti-pattern not present elsewhere in modified files (regression guard)
echo "--- T7: anti-pattern not advised anywhere ---"
# v1.236: the warning no longer quotes the anti-pattern literally (polkit wording sweep). The
# literal must appear in NONE of the three helpers, and the warning in exactly 3 of them (one per
# privilege-check helper). Anything else is a lost warning or a new bad-advice site.
# grep -l exits 1 when nothing matches, which is the expected result here: a count, not an error.
lit=$( { grep -l 'export VAR=value; sudo nftban X' \
    "$NFTBAN_LIB_DIR/lib/cmd_common.sh" \
    "$NFTBAN_LIB_DIR/lib/strict.sh" \
    "$NFTBAN_LIB_DIR/core/nftban_security.sh" 2>/dev/null || true; } | wc -l)
if [[ $lit -eq 0 ]]; then
    ok "T7 the anti-pattern literal is not printed by any helper"
else
    no "T7 anti-pattern literal still printed" "in $lit helper(s)"
fi
ant_pat='elevate in a separate command'
count=$(grep -l "$ant_pat" \
    "$NFTBAN_LIB_DIR/lib/cmd_common.sh" \
    "$NFTBAN_LIB_DIR/lib/strict.sh" \
    "$NFTBAN_LIB_DIR/core/nftban_security.sh" 2>/dev/null | wc -l)
if [[ $count -eq 3 ]]; then
    ok "T7 anti-pattern warning appears in exactly 3 helpers (no rogue advice)"
else
    no "T7 anti-pattern count" "got $count, expected 3"
fi

# Also sweep cli/sbin/nftban + cmd_*.sh to ensure no command-line site advises
# the bad pattern in user-facing output.
rogue=$(grep -rn -E 'export\s+[A-Z_]+=.*;\s*sudo\s+nftban' \
    "$REPO/cli/sbin/nftban" "$REPO/cli/lib/nftban/cli/" 2>/dev/null \
    | grep -v 'antipat\|anti-pat\|do not use\|DO NOT use\|Do NOT use\|the export is dropped' \
    || true)
if [[ -z "$rogue" ]]; then
    ok "T7 no rogue 'export VAR=value; sudo nftban X' advice across cli/"
else
    no "T7 rogue anti-pattern advice" "found: $(echo "$rogue" | head -2)"
fi

# T8 — helper output is STDERR-only (no STDOUT pollution)
echo "--- T8: helper writes only to STDERR ---"
run_cmd_common '_v142_sudo_hint "ban an IP" "false"'
if [[ -z "$LAST_OUT" ]] || [[ "$LAST_OUT" =~ ^[[:space:]]*$ ]]; then
    ok "T8 _v142_sudo_hint STDOUT is empty"
else
    no "T8 STDOUT pollution" "got stdout: ${LAST_OUT:0:120}"
fi

# T9 — v1.240 OPEN_POLKIT_WORDING_REWORD: the defensive fallbacks print no sudo form either.
echo "--- T9: no 'sudo VAR=value' in any of the three helpers ---"
for _f in "$NFTBAN_LIB_DIR/lib/cmd_common.sh" "$NFTBAN_LIB_DIR/lib/strict.sh" "$NFTBAN_LIB_DIR/core/nftban_security.sh"; do
    if grep -qE '^[^#]*echo .*sudo VAR=value' "$_f"; then
        no "T9 ${_f##*/} prints a sudo form" "$(grep -nE '^[^#]*echo .*sudo VAR=value' "$_f")"
    else
        ok "T9 ${_f##*/} prints no sudo form"
    fi
done

echo "=========================================================="
echo "RESULTS: PASS=$PASS FAIL=$FAIL"
if (( FAIL > 0 )); then
    printf 'FAILED: %s\n' "${FAILED[@]}"
    exit 1
fi
echo "ALL PASS"
