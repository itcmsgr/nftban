#!/usr/bin/env bash
# =============================================================================
# NFTBan - falsifiability control for R-7 NO_SOURCE_NONROOT_PATH (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="check-artifact-class-authority-falsifiability"
# meta:type="ci-guard"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="Proves rule R-7 of check-artifact-class-authority.sh is DISCRIMINATING. The real tree must PASS. In a fixture tree (copy of the gate and the spec) every execution form the rule claims to cover is planted once and must be reported by file name; a root-owned control must not be. Empty coverage (no shell file) and an unparsable spec must FAIL. Only the literal PASS result line counts as a pass: a gate that crashed, printed nothing or did not run is a FAIL. Static only; the repository is not modified."
# meta:input="scripts/ci/check-artifact-class-authority.sh, build/fhs-spec.yaml, internal/logretention/inventory.go"
# meta:output="PASS/FAIL per case; exit 0 when the rule discriminates on every case"
# meta:depends="bash,python3,grep,sed,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,python3,grep,sed,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GUARD="scripts/ci/check-artifact-class-authority.sh"
PASS_LINE="=== RESULT: artifact class authority PASS ==="
PASS=0; FAIL=0
ok()  { printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  [FAIL] %s\n' "$1"; FAIL=$((FAIL+1)); }

W="$(mktemp -d)"
trap 'rm -rf -- "$W"' EXIT INT TERM

# fixture <dir>: the gate and the inputs it reads, nothing else
fixture() {
    mkdir -p "$1/scripts/ci" "$1/build" "$1/internal/logretention" "$1/cli/lib/nftban/lib" "$1/packaging/rpm"
    cp "$ROOT/$GUARD" "$1/scripts/ci/"
    cp "$ROOT/build/fhs-spec.yaml" "$1/build/"
    cp "$ROOT/internal/logretention/inventory.go" "$1/internal/logretention/"
}
r7_section() { sed -n '/=== R-7/,/=== RESULT/p' "$1"; }

echo "=== falsifiability control for R-7 in $GUARD ==="

# --- STAGE 0: the real tree passes (else every FAIL below is unattributable) ---
bash "$ROOT/$GUARD" > "$W/base.out" 2>&1; rc=$?
if [[ $rc -eq 0 ]] && grep -qxF "$PASS_LINE" "$W/base.out" && grep -q 'every source/. target resolves' "$W/base.out"; then
    ok "baseline: real tree PASS, R-7 ran ($(grep -m1 -o 'scanned [0-9]* shell files, [0-9]* source statements' "$W/base.out"))"
else
    bad "baseline: real tree did not PASS (rc=$rc); nothing below is attributable"
    sed -n '/R-7/,$p' "$W/base.out" | sed -n '1,20p'
    echo "=== falsifiability: PASS=$PASS FAIL=$FAIL ==="; exit 1
fi

# --- STAGE 1: every covered form is reported; the control is not ---
F="$W/f1"; fixture "$F"
D=/var/lib/nftban/queue/dlq/x.task
plant() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$F/cli/lib/nftban/lib/$1.sh"; }
plant n00_plain           "source $D"
plant n01_eval            "eval \"\$(cat $D)\""
plant n02_procsubst       "source <(cat $D)"
plant n03_bash_file       "bash $D"
plant n04_builtin         "builtin source $D"
plant n05_command         "command . $D"
plant n06_relative        "cd /var/lib/nftban/queue/dlq && . ./x.task"
plant n07_continuation    "source \\
    $D"
plant n08_read_var        "_n8() {
    local cf=\"/usr/lib/nftban/lib/env.sh\"
    read -r cf < /var/lib/nftban/config/ptr
    source \"\$cf\"
}"
plant n09_unlisted_tmp    "source \"\${TMPDIR:-/tmp}/nftban-hook.sh\""
plant n10_traversal       "source /etc/nftban/../../var/lib/nftban/queue/dlq/x.task"
plant n11_coderel_escape  "source \"\$(dirname \"\$0\")/../../../../var/lib/nftban/queue/dlq/x.task\""
plant n12_cmdsubst_value  "_n12() { source \"\$hookfile\"; }
_n12b() { hookfile=\$(cat /var/lib/nftban/config/hook); _n12; }"
plant n13_mapfile         "_n13() { local -a a; mapfile -t a < /var/lib/nftban/config/list; source \"\${a[0]}\"; }"
plant p00_root_control    "source /usr/lib/nftban/lib/env.sh"
plant p01_coderel_control "source \"\$(dirname \"\${BASH_SOURCE[0]}\")/env.sh\""
printf '%%post\nsource %s\n' "$D" > "$F/packaging/rpm/nftban.spec"
bash "$F/$GUARD" > "$W/f1.out" 2>&1; rc=$?
r7_section "$W/f1.out" > "$W/f1.r7"
[[ $rc -ne 0 ]] && ok "fixture with planted forms: gate rc=$rc (FAIL)" || bad "fixture with planted forms: gate rc=0"
for f in "$F"/cli/lib/nftban/lib/n*.sh; do
    b=$(basename "$f" .sh)
    grep -q "lib/$b.sh:" "$W/f1.r7" && ok "reported: $b" || bad "NOT reported: $b"
done
grep -q 'packaging/rpm/nftban.spec:' "$W/f1.r7" && ok "reported: package scriptlet (%post)" || bad "NOT reported: package scriptlet (%post)"
for b in p00_root_control p01_coderel_control; do
    grep -q "lib/$b.sh:" "$W/f1.r7" && bad "control reported (false positive): $b" || ok "control not reported: $b"
done

# --- STAGE 2: empty coverage is a FAIL, never a vacuous PASS ---
F="$W/f2"; fixture "$F"; rm -rf "$F/cli" "$F/packaging"
mkdir -p "$F/cli"
bash "$F/$GUARD" > "$W/f2.out" 2>&1; rc=$?
if [[ $rc -ne 0 ]] && grep -q 'R-7 scanned ZERO shell files' "$W/f2.out" && ! grep -qxF "$PASS_LINE" "$W/f2.out"; then
    ok "empty coverage (no shell file): FAIL rc=$rc"
else
    bad "empty coverage (no shell file) did not FAIL (rc=$rc)"
fi

# --- STAGE 3: an input the gate cannot parse is a FAIL ---
F="$W/f3"; fixture "$F"; : > "$F/build/fhs-spec.yaml"
plant_dir="$F/cli/lib/nftban/lib"; printf '#!/usr/bin/env bash\nsource /usr/lib/nftban/lib/env.sh\n' > "$plant_dir/x.sh"
bash "$F/$GUARD" > "$W/f3.out" 2>&1; rc=$?
if [[ $rc -ne 0 ]] && ! grep -qxF "$PASS_LINE" "$W/f3.out"; then
    ok "unparsable spec (zero entries): FAIL rc=$rc"
else
    bad "unparsable spec did not FAIL (rc=$rc)"
fi

# --- STAGE 4 (v1.242): R-3 leaves out the body of SelfBoundedForensicLogs, and nothing else ---
r3() {  # name, FAIL|PASS, text that R-3 must print, sed script or +function
    local F="$W/r3" out r; rm -rf "$F"; fixture "$F"
    local inv="$F/internal/logretention/inventory.go"
    case "$4" in
        *+f) printf '\nfunc zzFalsify() string {\n\treturn "/var/lib/nftban/zz-falsify.log"\n}\n' >> "$inv" ;;
    esac
    [[ "${4%+f}" == "" ]] || sed -i "${4%+f}" "$inv"
    out="$(bash "$F/$GUARD" 2>&1 | sed -n '/=== R-3/,/=== R-4/p')"
    r=PASS; ! grep -q '\[FAIL\]' <<< "$out" || r=FAIL
    if [[ "$r" == "$2" ]] && grep -q -- "$3" <<< "$out"; then ok "R-3 $2: $1"; else bad "R-3 is $r, not $2 with '$3': $1"; fi
}
r3 "a /var/lib path in a rotation family" FAIL '/var/lib/nftban/zz-falsify.log' '0,/"\/var\/log\/nftban\/bans\.log"/s||"/var/lib/nftban/zz-falsify.log"|'
r3 "a /var/lib path in another function of the file" FAIL '/var/lib/nftban/zz-falsify.log' '+f'
r3 "SelfBoundedForensicLogs renamed" FAIL 'is not found once' 's/^func SelfBoundedForensicLogs()/func SelfBoundedLogsRenamed()/'
r3 "SelfBoundedForensicLogs found twice" FAIL 'is not found once' '$a\\nfunc SelfBoundedForensicLogs() []SelfBoundedLog {\n\treturn nil\n}'
r3 "a path of that list which is also in a rotation family" FAIL '/var/lib/nftban/zz-falsify.log' '0,/"\/var\/log\/nftban\/bans\.log"/s||"/var/lib/nftban/zz-falsify.log"|;/^func SelfBoundedForensicLogs()/a\	_ = "/var/lib/nftban/zz-falsify.log"'
r3 "SelfBoundedForensicLogs without a clear end" FAIL 'is not found once' '/^func SelfBoundedForensicLogs()/,/^}$/s/^}$/ }/+f'
r3 "a record that is not rotated, in SelfBoundedForensicLogs" PASS 'rotation targets resolve to class=log' '/^func SelfBoundedForensicLogs()/a\	_ = "/var/lib/nftban/zz-falsify/"'

echo "=== falsifiability: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
