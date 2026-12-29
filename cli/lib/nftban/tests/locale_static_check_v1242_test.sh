#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - the static locale check blocks new faults
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="locale_static_check_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="LOCALE-STATIC-CHECK. Runs the real check-locale-dependence.sh in a copy of the tracked files: P1 the current tree passes; F1-F5 a planted fault of each kind fails (local time with Z, translated text in a package script, a new systemd entry without a locale, a shipped script that selects a language, a test in another language); P2 the safe forms pass; F6 a repaired line with its row left behind fails; F7 a wrong TOTAL fails."
# meta:inventory.files="locale_static_check_v1242_test.sh"
# meta:inventory.binaries="bash,git,tar,grep,sed,python3"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="locale_static_check_v1242_test"
# meta:ta.owner="test-infra"
# meta:ta.module="locale"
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
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
not_executed(){ echo "  NOT_EXECUTED: $1"; echo "RESULT: NOT_EXECUTED"; exit 3; }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
# sandbox: $W/tree = a copy of the tracked files, in its own git repository
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || not_executed "not a git checkout"
mkdir "$W/tree"
git -C "$REPO" ls-files -z | tar -C "$REPO" --null -T - -cf - | tar -C "$W/tree" -xf -
cd "$W/tree"
git init -q . && git add -A >/dev/null 2>&1
# expect <label> <rc> <text or ""> : run the gate, compare the exit code and one line of output
expect(){
    local rc=0; gate > "$W/out" 2>&1 || rc=$?
    if [[ "$rc" -eq "$2" ]] && { [[ -z "$3" ]] || grep -F -- "$3" "$W/out" >/dev/null; }; then ok "$1"
    else no "$1" "rc=$rc $(grep -E 'FAIL|BASELINE|FINDING' "$W/out" | tail -4 | tr '\n' ' ')"; fi
}
gate(){ ./scripts/ci/check-locale-dependence.sh; }
B=scripts/ci/data/locale-dependence-baseline.tsv
undo(){ git checkout -q -- .; }

expect "P1 the current tree passes" 0 "new=0 stale=0 wrong=0"

printf '\nzz(){ date +%%Y-%%m-%%dT%%H:%%M:%%SZ; }\n' >> cli/lib/nftban/cli/cmd_debug.sh
expect "F1 local time with a Z fails" 1 "NEW LOCAL_TIME_AS_UTC cli/lib/nftban/cli/cmd_debug.sh"; undo

printf '\nif ufw status | grep "Status: inactive" >/dev/null; then :; fi\n' >> packaging/deb/postinst
expect "F2 translated text in a package script fails" 1 "NEW TRANSLATED_TEXT packaging/deb/postinst"; undo

printf '#!/usr/bin/env bash\ndf -h | grep Mounted\n' > cli/sbin/nftban-zz
expect "F3 a new program without a locale fails" 1 "NEW ENTRY_NO_LOCALE cli/sbin/nftban-zz"
printf '#!/usr/bin/env bash\nexport LC_ALL=C.UTF-8\ndf -h | grep Mounted\n' > cli/sbin/nftban-zz
expect "P2 the same program with a fixed locale passes" 0 "new=0"
rm -f cli/sbin/nftban-zz

U=install/systemd/nftban-core-feeds.service
sed -i 's/export LC_ALL=C.UTF-8; //' "$U"
expect "F8 a unit that loads a library without a locale fails" 1 "NEW ENTRY_NO_LOCALE cli/lib/nftban/lib/log_append.sh"; undo
sed -i "s/export LC_ALL=C.UTF-8; \(.*\)'$/\1; export LC_ALL=C.UTF-8;'/" "$U"
expect "F9 a locale that is set only behind it fails" 1 "NEW ENTRY_NO_LOCALE cli/lib/nftban/lib/log_append.sh"; undo

printf '\nexport LC_ALL=el_GR.UTF-8\n' >> cli/lib/nftban/cli/cmd_debug.sh
expect "F4 a shipped script that selects a language fails" 1 "NEW LOCALE_CHANGED cli/lib/nftban/cli/cmd_debug.sh"; undo

printf 'LC_ALL=el_GR.UTF-8 date\n' > cli/lib/nftban/tests/zz_locale_test.sh
expect "F5 a test in another language without a check for it fails" 1 "NEW TEST_LOCALE_NOT_PROVEN cli/lib/nftban/tests/zz_locale_test.sh"
printf 'locale -a | grep el_GR || exit 3\nLC_ALL=el_GR.UTF-8 date\n' > cli/lib/nftban/tests/zz_locale_test.sh
expect "P3 the same test with the check passes" 0 "new=0"
rm -f cli/lib/nftban/tests/zz_locale_test.sh

sed -i 's/^\( *\)hour_end=$(date +/\1hour_end=$(date -u +/' cli/lib/nftban/core/nftban_stats_format.sh
expect "F6 a repaired line with its row left behind fails" 1 "STALE BASELINE LOCAL_TIME_AS_UTC cli/lib/nftban/core/nftban_stats_format.sh"; undo

sed -i 's/^# TOTAL=.*/# TOTAL=1/' "$B"
expect "F7 a wrong TOTAL fails" 1 "wrong=1"; undo

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -eq 0 ]]; then echo "RESULT: PASS"; exit 0; fi
echo "RESULT: FAIL"; exit 1
