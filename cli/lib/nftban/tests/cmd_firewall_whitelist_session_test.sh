#!/usr/bin/env bash
# =============================================================================
# NFTBan - Tests for v1.120 firewall whitelist-session subcommand
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="cmd_firewall_whitelist_session_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-05-18"
# meta:description="Tests for v1.120 nftban firewall whitelist-session add/list/remove/cleanup CLI surface. Asserts --json is REJECTED (text-mode only in v1.120; deferred to v1.121 pending schema decision), add creates file with header + inline EXPIRES_AT/REASON/ADDED_BY markers, re-adding the same IP refreshes (no duplicate), list shows TTL-remaining for active entries, remove takes IP, cleanup drops only expired entries, help works."
# meta:input="None (self-contained sandbox)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,grep,awk,date,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,grep,awk,date,mktemp"
# meta:inventory.env_vars="NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="cmd_firewall_whitelist_session_test"
# meta:ta.owner="firewall"
# meta:ta.module="whitelist-session"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
# Purpose: Cover the v1.120 whitelist-session CLI surface introduced in
# cli/lib/nftban/cli/cmd_firewall.sh:
#   - firewall_whitelist_session dispatcher (add/list/remove/cleanup/help)
#   - --json early refusal at the dispatcher (v1.121 deferral)
#   - file-based mechanism: writes /etc/nftban/whitelist.d/00-session.conf
#     with inline `# EXPIRES_AT=<RFC3339>  REASON=<...>  ADDED_BY=<...>`
#   - dedup-by-IP / refresh semantics on re-add
# Self-contained sandbox; no host contact; no root required.
# We override $_NFTBAN_SESSION_WHITELIST_PATH after sourcing to point at
# a tempfile so the test runs as a normal user.
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../../../.." && pwd)
NFTBAN_LIB_DIR="${REPO_ROOT}/cli/lib/nftban"
export NFTBAN_LIB_DIR

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

SESSION_FILE="$SANDBOX/00-session.conf"
# Never the host's `nftban`: on an installed lab host `command -v nftban` found /usr/sbin/nftban
# and add/remove ran the REAL `nftban firewall reload` (its failure was swallowed before K9-a).
# A sandbox stub that succeeds comes first on PATH; the K9-a arms put a refusing one before it.
mkdir -p "$SANDBOX/bin"; printf '#!/bin/sh\nexit 0\n' > "$SANDBOX/bin/nftban"; chmod +x "$SANDBOX/bin/nftban"
export PATH="$SANDBOX/bin:$PATH"

PASS=0
FAIL=0
FAILED_TESTS=()

assert_contains() {
    local haystack="$1" needle="$2" name="$3"
    if printf '%s' "$haystack" | grep -F -q -- "$needle"; then
        printf "  [PASS] %s\n" "$name"
        PASS=$((PASS + 1))
    else
        printf "  [FAIL] %s\n" "$name"
        printf "         expected to contain: %s\n" "$needle"
        FAIL=$((FAIL + 1))
        FAILED_TESTS+=("$name")
    fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" name="$3"
    if printf '%s' "$haystack" | grep -F -q -- "$needle"; then
        printf "  [FAIL] %s\n" "$name"
        printf "         did NOT expect: %s\n" "$needle"
        FAIL=$((FAIL + 1))
        FAILED_TESTS+=("$name")
    else
        printf "  [PASS] %s\n" "$name"
        PASS=$((PASS + 1))
    fi
}

assert_eq() {
    local actual="$1" expected="$2" name="$3"
    if [[ "$actual" == "$expected" ]]; then
        printf "  [PASS] %s\n" "$name"
        PASS=$((PASS + 1))
    else
        printf "  [FAIL] %s (expected '%s', got '%s')\n" "$name" "$expected" "$actual"
        FAIL=$((FAIL + 1))
        FAILED_TESTS+=("$name")
    fi
}

reset_session_file() {
    rm -f "$SESSION_FILE"
}

# ---------------------------------------------------------------------------
# Wrapper: invoke firewall_whitelist_session in a subshell with a redirected
# session whitelist path. We extract the function + helpers from
# cmd_firewall.sh by name pattern. The function uses EUID checks for root;
# we bypass by overriding EUID via a temporary shell variable trick — bash
# treats EUID as readonly so we instead set the file path to the sandbox
# and rely on `mkdir -p $(dirname ...)` creating in the sandbox, but the
# EUID guard would still fire. Workaround: stub the EUID check by
# pre-defining the function with the guard line stripped.
# ---------------------------------------------------------------------------
call_firewall_whitelist_session() {
    (
        set +e
        # Extract everything from `firewall_whitelist_session()` definition
        # to end of file (the helpers are below it in cmd_firewall.sh).
        # Then patch out the `[[ $EUID -ne 0 ]]` root guards because the
        # test runs as a normal user but writes to a sandbox path.
        local extracted
        extracted=$(awk '
            /^firewall_whitelist_session\(\)/  { capture=1 }
            /^_whitelist_session_/             { capture=1 }
            capture                            { print }
        ' "$NFTBAN_LIB_DIR/cli/cmd_firewall.sh")
        # Replace the root-required guards (they reference $EUID).
        # The shape is `if [[ $EUID -ne 0 ]]; then ... return 1; fi` — we
        # patch the bracket-test to always be false so the gate never fires
        # while leaving the `; then` / `fi` structure intact.
        extracted=$(printf '%s' "$extracted" | sed -E 's@\[\[ \$EUID -ne 0 \]\]@[[ 1 -eq 0 ]]@g')
        eval "$extracted"
        # Redirect the file path to the sandbox.
        _NFTBAN_SESSION_WHITELIST_PATH="$SESSION_FILE"
        # Redirect the advisory lock to the sandbox too: the product default is
        # /run/nftban/session_whitelist.lock, which a non-root test user cannot
        # open, so add/remove/cleanup's `9>"$_NFTBAN_SESSION_WL_LOCK"` (and the
        # v1.226.0 in-subshell `exec 9>`) would fail. (Product v1.173 §4.1 lock.)
        _NFTBAN_SESSION_WL_LOCK="${SESSION_FILE}.lock"
        # Keep every run-dir path in the sandbox, never the real /run/nftban (v1.239: the
        # v1.238 legacy session-whitelist lock there is no longer taken).
        NFTBAN_RUN_DIR="${SESSION_FILE%/*}/legacy-run"
        mkdir -p "$NFTBAN_RUN_DIR"
        # shellcheck source=/dev/null
        source "$NFTBAN_LIB_DIR/lib/nft_writers.sh"
        # Suppress chmod/chown failures (sandbox path likely fails ownership).
        firewall_whitelist_session "$@"
    )
}

echo "================================================="
echo "v1.120 firewall whitelist-session test suite"
echo "================================================="

# ---------------------------------------------------------------------------
# T1: --help / help / no-args shows usage with v1.120 deferral note
# ---------------------------------------------------------------------------
echo
echo "[T1] firewall whitelist-session --help"
reset_session_file
T1_OUT=$(call_firewall_whitelist_session --help 2>&1)
assert_contains "$T1_OUT" "Usage: nftban firewall whitelist-session" "T1.1 Usage line"
assert_contains "$T1_OUT" "add"                                      "T1.2 add subcommand mentioned"
assert_contains "$T1_OUT" "list"                                     "T1.3 list subcommand mentioned"
assert_contains "$T1_OUT" "remove"                                   "T1.4 remove subcommand mentioned"
assert_contains "$T1_OUT" "cleanup"                                  "T1.5 cleanup subcommand mentioned"
assert_contains "$T1_OUT" "EXPIRES_AT"                               "T1.6 EXPIRES_AT mentioned in help"
assert_contains "$T1_OUT" "Text output only (no --json)"             "T1.7 text-only (no --json) stated"

# ---------------------------------------------------------------------------
# T2: --json is REJECTED at dispatcher with operator-actionable error
# ---------------------------------------------------------------------------
echo
echo "[T2] --json is REJECTED at dispatcher (v1.120 text-mode only)"
reset_session_file
T2_OUT=$(call_firewall_whitelist_session list --json 2>&1 || true)
assert_contains "$T2_OUT" "--json is not supported by"               "T2.1 explicit rejection text"
assert_contains "$T2_OUT" "00-session.conf"                          "T2.2 machine-readable alternative named"
assert_contains "$T2_OUT" "whitelist-session list"                   "T2.3 text alternative named"
T2B_OUT=$(call_firewall_whitelist_session add 10.0.0.1 --ttl 30m --json 2>&1 || true)
assert_contains "$T2B_OUT" "--json is not supported by"              "T2.4 --json refused on add too"
T2C_OUT=$(call_firewall_whitelist_session list -j 2>&1 || true)
assert_contains "$T2C_OUT" "--json is not supported by"              "T2.5 -j short form also refused"
# v1.241 HD-08: the refusal names no internal decision document or release plan.
assert_not_contains "$T2_OUT" "V120_"                                "T2.6 no internal decision document cited"
assert_not_contains "$T2_OUT" "v1.121"                               "T2.7 no release promise"

# ---------------------------------------------------------------------------
# T3: add creates file with header + entry on first call
# ---------------------------------------------------------------------------
echo
echo "[T3] add creates file with header on first call"
reset_session_file
T3_OUT=$(call_firewall_whitelist_session add 192.0.2.122 --ttl 30m --reason test-reason 2>&1)
assert_contains "$T3_OUT" "Added: 192.0.2.122"                     "T3.1 stdout confirms add"
if [[ -f "$SESSION_FILE" ]]; then
    printf "  [PASS] %s\n" "T3.2 session file created"
    PASS=$((PASS + 1))
else
    printf "  [FAIL] %s\n" "T3.2 session file created"
    FAIL=$((FAIL + 1))
    FAILED_TESTS+=("T3.2")
fi
T3_CONTENT=$(cat "$SESSION_FILE" 2>/dev/null || true)
assert_contains "$T3_CONTENT" "Session Whitelist (managed by nftban" "T3.3 header present"
assert_contains "$T3_CONTENT" "192.0.2.122"                        "T3.4 IP present"
assert_contains "$T3_CONTENT" "EXPIRES_AT="                          "T3.5 EXPIRES_AT marker"
assert_contains "$T3_CONTENT" "REASON=test-reason"                   "T3.6 REASON propagated"
assert_contains "$T3_CONTENT" "ADDED_BY=nftban-firewall-whitelist-session" "T3.7 ADDED_BY tag"

# ---------------------------------------------------------------------------
# T4: re-adding the same IP REFRESHES (no duplicate)
# ---------------------------------------------------------------------------
echo
echo "[T4] re-add same IP → refresh (no duplicate)"
# (T3 already added 192.0.2.122; re-add with different reason)
call_firewall_whitelist_session add 192.0.2.122 --ttl 1h --reason refreshed >/dev/null 2>&1 || true
T4_CONTENT=$(cat "$SESSION_FILE" 2>/dev/null || true)
T4_COUNT=$(printf '%s\n' "$T4_CONTENT" | grep -c "^192\.0\.2\.122" || true)
assert_eq "$T4_COUNT" "1"                                            "T4.1 exactly one entry for IP"
assert_contains "$T4_CONTENT" "REASON=refreshed"                     "T4.2 newer REASON present"
assert_not_contains "$T4_CONTENT" "REASON=test-reason"               "T4.3 older REASON dropped"

# ---------------------------------------------------------------------------
# T5: add with invalid IP rejects
# ---------------------------------------------------------------------------
echo
echo "[T5] add with invalid IP rejects"
T5_OUT=$(call_firewall_whitelist_session add not-an-ip --ttl 30m 2>&1 || true)
assert_contains "$T5_OUT" "Invalid IP or CIDR"                       "T5.1 invalid IP rejected"

# ---------------------------------------------------------------------------
# T6: add with missing --ttl rejects
# ---------------------------------------------------------------------------
echo
echo "[T6] add with missing --ttl rejects"
T6_OUT=$(call_firewall_whitelist_session add 10.0.0.99 2>&1 || true)
assert_contains "$T6_OUT" "required"                                 "T6.1 missing --ttl explained"

# ---------------------------------------------------------------------------
# T7: list shows active entries with TTL-remaining
# ---------------------------------------------------------------------------
echo
echo "[T7] list shows active entries with TTL-remaining"
T7_OUT=$(call_firewall_whitelist_session list 2>&1)
assert_contains "$T7_OUT" "192.0.2.122"                            "T7.1 active IP listed"
assert_contains "$T7_OUT" "REASON"                                   "T7.2 REASON column header"
assert_contains "$T7_OUT" "active session whitelist entries"         "T7.3 footer count"

# ---------------------------------------------------------------------------
# T8: remove drops the entry
# ---------------------------------------------------------------------------
echo
echo "[T8] remove drops the entry"
T8_OUT=$(call_firewall_whitelist_session remove 192.0.2.122 2>&1)
assert_contains "$T8_OUT" "Removed: 192.0.2.122"                   "T8.1 stdout confirms remove"
T8_CONTENT=$(cat "$SESSION_FILE" 2>/dev/null || true)
assert_not_contains "$T8_CONTENT" "^192\.0\.2\.122"                "T8.2 entry gone from file"
T8_OUT=$(call_firewall_whitelist_session remove 192.0.2.122 2>&1)
assert_contains "$T8_OUT" "nothing removed: 192.0.2.122"           "T8.3 a second remove says that nothing was there"
assert_not_contains "$T8_OUT" "Removed:"                           "T8.4 and does not claim a removal"

# T8b: remove and cleanup leave the file readable for the nftban group, as add does. The rewrite
# goes through a new file, which belonged to root:root afterwards.
CHOWN_LOG="$SANDBOX/chown.log"
chown() { printf '%s\n' "$*" >> "$CHOWN_LOG"; }
for op in "remove 192.0.2.122" "cleanup"; do
    printf '192.0.2.122  # EXPIRES_AT=2999-01-01T00:00:00Z\n192.0.2.123  # EXPIRES_AT=2001-01-01T00:00:00Z\n' > "$SESSION_FILE"; chmod 0600 "$SESSION_FILE"
    : > "$CHOWN_LOG"; IFS=' ' read -r -a op_args <<< "$op"
    call_firewall_whitelist_session "${op_args[@]}" >/dev/null 2>&1 || true
    assert_contains "$(tr '\t\n' '  ' < "$CHOWN_LOG")" "root:nftban"      "T8b ${op_args[0]}: group nftban"
    assert_contains "$(stat -c %a "$SESSION_FILE")" "640"              "T8b ${op_args[0]}: mode 0640"
done
unset -f chown
# T8c: a file that cannot be read is not "0 active entries"
chmod 0000 "$SESSION_FILE"
if [[ -r "$SESSION_FILE" ]]; then
    echo "  [NOT_EXECUTED] T8c needs a user who is not root"
else
    rc=0; T8C_OUT=$(call_firewall_whitelist_session list 2>&1) || rc=$?
    assert_contains "$T8C_OUT" "$SESSION_FILE cannot be read"         "T8c.1 list names the unreadable file"
    assert_not_contains "$T8C_OUT" "0 active"                          "T8c.2 and does not say 0 active entries"
    assert_contains "rc=$rc" "rc=2"                                    "T8c.3 exit 2"
fi
chmod 0640 "$SESSION_FILE"

# ---------------------------------------------------------------------------
# T9: cleanup drops expired but keeps active
# ---------------------------------------------------------------------------
echo
echo "[T9] cleanup drops only expired entries"
reset_session_file
# Write a file with one expired + one active entry, header skipped.
cat > "$SESSION_FILE" <<EOF
# header
10.0.0.1  # EXPIRES_AT=2000-01-01T00:00:00Z  REASON=stale  ADDED_BY=test
10.0.0.2  # EXPIRES_AT=2100-01-01T00:00:00Z  REASON=fresh  ADDED_BY=test
EOF
T9_OUT=$(call_firewall_whitelist_session cleanup 2>&1)
assert_contains "$T9_OUT" "Removed 1 expired"                        "T9.1 cleanup reports 1 removed"
T9_CONTENT=$(cat "$SESSION_FILE" 2>/dev/null || true)
assert_not_contains "$T9_CONTENT" "10.0.0.1"                         "T9.2 expired entry removed"
assert_contains "$T9_CONTENT" "10.0.0.2"                             "T9.3 active entry kept"

# ---------------------------------------------------------------------------
# T10: unknown action returns operator-actionable error
# ---------------------------------------------------------------------------
echo
echo "[T10] unknown action surfaces operator-actionable error"
T10_OUT=$(call_firewall_whitelist_session bogus-action 2>&1 || true)
assert_contains "$T10_OUT" "Unknown whitelist-session action"        "T10.1 unknown action explained"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo
echo "================================================="
echo "Results: PASS=$PASS  FAIL=$FAIL"
# ---------------------------------------------------------------------------
# K9-a (audit, v1.235): the reload after add/remove is REFUSED on hosts with unmanaged
# forward rules (K9 STOP). The command must say the entry is stored but NOT active, show the
# reason and return non-zero; a successful reload keeps the old clean result.
# ---------------------------------------------------------------------------
echo ""
echo "--- K9-a refused reload after a session add/remove is surfaced ---"
K9A_BIN="$(mktemp -d)"
printf '#!/bin/sh\n[ "$1 $2" = "firewall reload" ] && { echo "nftban: nftban firewall reload STOPPED before any change; the installed version (if any) and the live rules are untouched." >&2; exit 1; }\nexit 0\n' > "$K9A_BIN/nftban"; chmod +x "$K9A_BIN/nftban"
: > "$SESSION_FILE"
k9a_rc=0; k9a_out=$(PATH="$K9A_BIN:$PATH" call_firewall_whitelist_session add 198.51.100.77 --ttl 1h 2>&1) || k9a_rc=$?
assert_contains "$k9a_out|rc=$k9a_rc" "NOT active now" "K9-a add: refused reload -> 'Stored, but NOT active now'"
assert_contains "$k9a_out" "STOPPED before any change" "K9-a add: the refusal reason is shown"
assert_contains "rc=$k9a_rc" "rc=2" "K9-a add: non-zero (2) when the entry is not live"
k9a_rc=0; k9a_out=$(PATH="$K9A_BIN:$PATH" call_firewall_whitelist_session remove 198.51.100.77 2>&1) || k9a_rc=$?
assert_contains "$k9a_out|rc=$k9a_rc" "may REMAIN until a reload succeeds" "K9-a remove: refused reload is surfaced"
assert_contains "rc=$k9a_rc" "rc=2" "K9-a remove: non-zero (2)"
printf '#!/bin/sh\nexit 0\n' > "$K9A_BIN/nftban"
k9a_rc=0; k9a_out=$(PATH="$K9A_BIN:$PATH" call_firewall_whitelist_session add 198.51.100.78 --ttl 1h 2>&1) || k9a_rc=$?
assert_contains "rc=$k9a_rc" "rc=0" "K9-a control: a successful reload keeps rc 0"
rm -rf "$K9A_BIN"

if [[ $FAIL -gt 0 ]]; then
    echo "Failed tests:"
    for t in "${FAILED_TESTS[@]}"; do
        echo "  - $t"
    done
    exit 1
fi
echo "All tests passed."
exit 0
