#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 D23: the PRO licence cache is the licence unit's, untrusted for root
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="pro_license_split_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 D23 licence split. license.json and the subscription status.json live in /var/lib/nftban/pro/license (nftban:nftban 0750), written only by nftban-pro-license.service (User=nftban) through temp + rename; root never writes there and reads license.json as untrusted input. Runs the REAL nftban_pro.sh / cmd_pro.sh functions with a recording curl and systemctl (consent stands in as recorded; the gate is pro_consent_gate_v1241_test). L1 a root licence check writes no cache. L2 the non-root licence unit writes license.json 0640 by rename, no temp left. L3 nftban_pro_license_field returns the default for a symlink, an oversized file, a non-object JSON and an over-long value, the field otherwise. L4 enable_remote/disable_remote as root write no subscription state; as the unit they write it in the licence directory. L5 `pro enroll` (HTTP 200) writes no licence cache as root and starts nftban-pro-license.service. L6 the licence unit may write only the licence directory and its scratch directory /run/nftban; the spec declares the licence directory nftban:nftban 0750. Set PLS_SUBJECT_ROOT to an older tree (with PLS_REPO_ROOT for L6): L1/L3/L5/L6 must FAIL there. Synthetic token/id values; in-memory sandbox, no network, no real systemd."
# meta:input="cli/lib/nftban/lib/nftban_pro.sh,cli/lib/nftban/cli/cmd_pro.sh,install/systemd/nftban-pro-license.service,build/fhs-spec.yaml (repo, read-only); temp dir"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,jq,mktemp,stat"
# meta:inventory.files=""
# meta:inventory.binaries="bash,jq,mktemp,stat"
# meta:inventory.env_vars="PLS_SUBJECT_ROOT,PLS_REPO_ROOT,NFTBAN_PRO_LICENSE_DIR,NFTBAN_PRO_DATA_DIR,NFTBAN_RUN_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="pro_license_split_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="pro"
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
SUBJ="${PLS_SUBJECT_ROOT:-$(cd "$HERE/.." && pwd)}"
REPO="${PLS_REPO_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
PASS=0; FAIL=0; SKIP=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }
sk() { echo "  [SKIP] $1"; SKIP=$((SKIP + 1)); }
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
ROOT=false; [[ $EUID -eq 0 ]] && ROOT=true

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
chmod 755 "$W"; mkdir -p "$W/bin"
cat > "$W/bin/curl" <<'STUB'
#!/usr/bin/env bash
u=""; o=""; prev=""
for a in "$@"; do
    [[ "$a" == http://* || "$a" == https://* ]] && u="$a"
    [[ "$prev" == "-o" ]] && o="$a"
    prev="$a"
done
n=$(find "$REC" -name 'curl.*' | wc -l)
printf '%s\n' "$u" > "$REC/curl.$((n + 1))"
[[ -n "$o" && "$o" != /dev/null ]] && printf '{"status":"active","plan":"t","expires_at":"2099-01-01"}' > "$o"
printf 200
STUB
cat > "$W/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$REC/systemctl.log"
case "$1" in is-active) echo inactive; exit 3 ;; is-enabled) echo disabled; exit 1 ;; esac
exit 0
STUB
chmod 755 "$W/bin/curl" "$W/bin/systemctl"

fixture() {
    local d="$W/$1"; rm -rf "$d"; mkdir -p "$d/etc" "$d/pro/license" "$d/run" "$d/rec"
    chmod 755 "$d" "$d/etc" "$d/pro" "$d/pro/license"; chmod 777 "$d/rec" "$d/run"
    printf 'F2-SENTINEL-PRO-TOKEN-NOT-A-SECRET-0000\n' > "$d/etc/pro.token"; chmod 644 "$d/etc/pro.token"
    printf 'f2f2f2f2f2f2f2f2-5e5e5e5e\n' > "$d/etc/server_id"
}
# run <case> <as: self|nobody> <snippet>
run() {
    local d="$W/$1" who="$2"
    local -a pre=()
    [[ "$who" == nobody ]] && pre=(runuser -u nobody --)
    "${pre[@]}" env -i PATH="$W/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$d" REC="$d/rec" NFTBAN_CONFIG_DIR="$d/etc" \
        NFTBAN_LIB_DIR="$SUBJ" NFTBAN_PRO_DATA_DIR="$d/pro" NFTBAN_PRO_TOKEN_FILE="$d/etc/pro.token" \
        NFTBAN_PRO_SERVER_ID_FILE="$d/etc/server_id" NFTBAN_RUN_DIR="$d/run" \
        NFTBAN_PRO_CONSENT_FILE="$d/etc/pro.consent" NFTBAN_PRO_TOKEN="F2-SENTINEL-PRO-TOKEN-NOT-A-SECRET-0000" SNIP="$3" \
        bash -c 'source "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1
                 source "$NFTBAN_LIB_DIR/cli/cmd_pro.sh" >/dev/null 2>&1
                 set +e +o pipefail
                 nftban_pro_consent_given() { return 0; }
                 nftban_pro_record_consent() { return 0; }
                 eval "$SNIP"' 2>&1
}
lic() { echo "$W/$1/pro/license/license.json"; }

echo "=== pro_license_split_v1241 ($([[ $ROOT == true ]] && echo root || echo "uid $EUID")) ==="

echo "--- L1 a root licence check writes no cache ---"
if [[ $ROOT == true ]]; then
    fixture l1; out=$(run l1 self 'nftban_pro_check_license; echo "rc=$?"')
    if grep -qx "rc=0" <<<"$out" && [[ ! -e "$(lic l1)" && ! -e "$W/l1/pro/license.json" ]]; then
        ok "L1 root licence check: active (rc 0), no licence cache written by root"
    else
        no "L1 rc/out: $(tr '\n' '|' <<<"$out") cache=$(ls "$W/l1/pro" "$W/l1/pro/license" 2>/dev/null | tr '\n' ' ')"
    fi
else
    sk "L1 needs root"
fi

echo "--- L2 the licence unit (non-root) writes the cache by rename ---"
WHO=self; [[ $ROOT == true ]] && WHO=nobody
fixture l2
[[ $ROOT == true ]] && chown nobody "$W/l2/pro/license"
out=$(run l2 "$WHO" 'nftban_pro_check_license; echo "rc=$?"')
st=$(stat -c '%a' "$(lic l2)" 2>/dev/null)
left=$(find "$W/l2/pro/license" -name '.*' -type f | wc -l)
if grep -qx "rc=0" <<<"$out" && [[ "$st" == 640 && "$left" == 0 ]] && jq -e '.status == "active"' "$(lic l2)" >/dev/null 2>&1; then
    ok "L2 licence unit writes license/license.json 0640, no temp left"
else
    no "L2 out=$(tr '\n' '|' <<<"$out") mode=$st temps=$left"
fi

echo "--- L3 the root reader treats the cache as untrusted ---"
fixture l3
field() { run l3 self "nftban_pro_license_field $1 DEF"; }
printf '{"status":"active","expires_at":"2099-01-01"}\n' > "$W/l3/real.json"
ln -s ../../real.json "$(lic l3)"
[[ "$(field status)" == DEF ]] && ok "L3 symlinked cache -> default" || no "L3 symlink read: $(field status)"
rm -f "$(lic l3)"; { printf '{"status":"active","pad":"'; head -c 70000 /dev/zero | tr '\0' a; printf '"}\n'; } > "$(lic l3)"
[[ "$(field status)" == DEF ]] && ok "L3 oversized cache -> default" || no "L3 oversized read: $(field status)"
printf '["active"]\n' > "$(lic l3)"
[[ "$(field status)" == DEF ]] && ok "L3 non-object JSON -> default" || no "L3 array read: $(field status)"
printf '{"status":"%s"}\n' "$(head -c 300 /dev/zero | tr '\0' a)" > "$(lic l3)"
[[ "$(field status)" == DEF ]] && ok "L3 over-long value -> default" || no "L3 long value read"
printf '{"status":"active","expires_at":"2099-01-01"}\n' > "$(lic l3)"
[[ "$(field status)" == active && "$(field expires_at)" == 2099-01-01 ]] && ok "L3 valid cache -> fields" || no "L3 valid: $(field status)"

echo "--- L4 subscription state ---"
if [[ $ROOT == true ]]; then
    fixture l4; run l4 self 'nftban_pro_enable_remote; nftban_pro_disable_remote' >/dev/null
    [[ ! -e "$W/l4/pro/license/status.json" && ! -e "$W/l4/pro/status.json" ]] \
        && ok "L4 root writes no subscription state" || no "L4 root wrote: $(ls "$W/l4/pro" "$W/l4/pro/license" | tr '\n' ' ')"
fi
fixture l4b; [[ $ROOT == true ]] && chown nobody "$W/l4b/pro/license"
run l4b "$WHO" 'nftban_pro_disable_remote' >/dev/null
grep -q '"subscription_invalid"' "$W/l4b/pro/license/status.json" 2>/dev/null && [[ ! -e "$W/l4b/pro/status.json" ]] \
    && ok "L4 the licence unit writes the subscription state in the licence directory" \
    || no "L4 unit: $(ls "$W/l4b/pro" "$W/l4b/pro/license" | tr '\n' ' ')"

echo "--- L5 enroll ---"
if [[ $ROOT == true ]]; then
    fixture l5; rm -f "$W/l5/etc/pro.token"
    out=$(run l5 self 'nftban_pro_cmd_enroll; echo "rc=$?"')
    if grep -qx "rc=0" <<<"$out" && [[ ! -e "$(lic l5)" && ! -e "$W/l5/pro/license.json" ]] \
       && grep -qx "start --no-block nftban-pro-license.service" "$W/l5/rec/systemctl.log" 2>/dev/null; then
        ok "L5 enroll (200): no licence cache written by root; the licence unit is started"
    else
        no "L5 out=$(tail -3 <<<"$out" | tr '\n' '|') files=$(ls "$W/l5/pro" | tr '\n' ' ') sysctl=$(tr '\n' '|' < "$W/l5/rec/systemctl.log" 2>/dev/null)"
    fi
else
    sk "L5 needs root"
fi

echo "--- L6 unit and spec ---"
U="$REPO/install/systemd/nftban-pro-license.service"
# v1.242: /run is closed too (before, all of it was writable and this check did not see it), so the scratch
# directory of the service account is named.
if [[ "$(sed -n 's/^ReadWritePaths=//p' "$U" | tr ' ' '\n' | sort | tr '\n' ' ')" == "/run/nftban /var/lib/nftban/pro/license " ]] \
   && grep -qx 'ReadOnlyPaths=/run' "$U"; then
    ok "L6 licence unit writes only /var/lib/nftban/pro/license and /run/nftban"
else
    no "L6 unit: $(grep -E '^ReadWritePaths=' "$U" | tr '\n' ' ')"
fi
# v1.242: with TasksMax=5 the shell could not fork (measured with the real units on Rocky 9).
for _u in license inventory; do
    _t="$(sed -n 's/^TasksMax=//p' "$REPO/install/systemd/nftban-pro-$_u.service")"
    if [[ "$_t" =~ ^[0-9]+$ ]] && (( _t >= 16 )); then ok "L6 $_u unit: TasksMax=$_t leaves room for the pipelines"
    else no "L6 $_u unit: TasksMax=$_t"; fi
done
spec=$(awk '/^    - path: \/var\/lib\/nftban\/pro\/license$/{f=1;next} f&&/^    - path:/{exit} f' "$REPO/build/fhs-spec.yaml")
if [[ "$(tr -d ' "' <<<"$spec" | grep -c -E '^(mode:0750|owner:nftban|group:nftban)$')" == 3 ]]; then
    ok "L6 spec declares /var/lib/nftban/pro/license nftban:nftban 0750"
else
    no "L6 spec entry missing or different"
fi

echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[[ $FAIL -eq 0 ]]
