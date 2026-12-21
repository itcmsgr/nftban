#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: config validate states which files it did not check
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="configtest-scope-unchecked-files-v1241-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:ta.id="configtest_scope_unchecked_files_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="config-validate"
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
# meta:description="UX-VALIDATE-PASS-WITHOUT-SCOPE-DISCLOSURE (CI-A031). Up to v1.240 nftban_configtest (nftban config validate) printed RESULT: PASS while a file that is not a KEY=VALUE subject was refused by the parser (UNSUPPORTED_FORMAT, stderr only) and contributed no keys: its content was never checked and the summary did not say so. Runs the REAL nftban_configtest on a sandbox NFTBAN_CONFIG_DIR: (1) one KEY=VALUE nftban.conf plus one INI-style conf.d file -> summary 'Files not checked: 1', the file is listed, RESULT carries the scope note, --json files_not_checked has that path; (2) KEY=VALUE files only -> 'Files not checked: 0' and no scope note. NFTBAN_TEST_SUBJECT can point at another copy of nftban_config_schema.sh (BEFORE run). Read-only sandbox; no system files written."
# meta:inventory.files="cli/lib/nftban/core/nftban_config_schema.sh,cli/lib/nftban/data/config-schema.json"
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUBJECT="${NFTBAN_TEST_SUBJECT:-$LIB_DIR/core/nftban_config_schema.sh}"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT

# $1 = config dir, $2 = json flag (0|1). Prints configtest stdout (stderr dropped).
run_configtest() {
    (
        export NFTBAN_LIB_DIR="$LIB_DIR" NFTBAN_CONFIG_DIR="$1"
        # shellcheck source=/dev/null
        source "$SUBJECT" >/dev/null 2>&1 || exit 97
        set +e
        nftban_configtest 0 "$2" "$LIB_DIR/data/config-schema.json" 2>/dev/null
        exit 0
    )
}

mkdir -p "$W/a/conf.d" "$W/b/conf.d"
printf 'NFTBAN_ENABLED="true"\n' > "$W/a/nftban.conf"
printf '[section]\nkey=1\n' > "$W/a/conf.d/legacy.conf"          # not a KEY=VALUE subject
printf 'NFTBAN_ENABLED="true"\n' > "$W/b/nftban.conf"

echo "=== configtest scope: files not checked ==="
out=$(run_configtest "$W/a" 0)
[[ "$out" == *"[SUMMARY]"* ]] && ok "C0 configtest ran (summary printed)" || bad "C0 configtest did not run"
grep -qx '  Files not checked: 1 (not KEY=VALUE format)' <<<"$out" \
    && ok "C1 summary counts the INI-style file" || bad "C1 no 'Files not checked: 1' line"
grep -qxF "    - $W/a/conf.d/legacy.conf" <<<"$out" \
    && ok "C2 the unchecked file is listed by path" || bad "C2 unchecked file not listed"
grep -q 'RESULT: .*(scope: KEY=VALUE files; 1 file(s) not checked)' <<<"$out" \
    && ok "C3 RESULT states its scope" || bad "C3 RESULT has no scope note: $(grep 'RESULT:' <<<"$out")"
js=$(run_configtest "$W/a" 1)
if jq -e --arg p "$W/a/conf.d/legacy.conf" \
        '.files_not_checked == [$p] and .stats.files_not_checked == 1' >/dev/null 2>&1 <<<"$js"; then
    ok "C4 --json files_not_checked lists the file"
else
    bad "C4 --json has no files_not_checked for the file"
fi

out=$(run_configtest "$W/b" 0)
grep -qx '  Files not checked: 0 (not KEY=VALUE format)' <<<"$out" \
    && ok "C5 KEY=VALUE files only: 'Files not checked: 0'" || bad "C5 zero case line missing"
grep -q 'RESULT: .*scope:' <<<"$out" && bad "C6 scope note printed with nothing unchecked" \
    || ok "C6 no scope note when every file was checked"

echo "=== configtest_scope_unchecked_files: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
