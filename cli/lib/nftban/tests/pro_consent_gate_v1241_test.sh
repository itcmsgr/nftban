#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 D23: PRO sends only with a recorded, trusted operator consent
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="pro_consent_gate_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 D23 (owner GO 2026-12-22, strict): consent is the root-owned record /etc/nftban/pro.consent, separate from licence, token and timers. Runs the REAL nftban_pro.sh senders (inventory submit, licence check, is_enabled, enable_remote, licence-check timer entry) and the REAL `pro inventory run` / `pro license-check` CLI functions with a recording curl and systemctl on PATH. G1 no consent record (the state after an upgrade) -> nothing sent, collection skipped, the 'PRO paused: consent not recorded after upgrade' line. G2 consent=off -> nothing sent. G3 untrusted record (symlink, group-writable file, group-writable directory, content not recognised; as root also a record owned by another account) -> nothing sent. G4 (root) trusted consent=on -> inventory and licence sent (positive control). G5 legacy user_disabled mark + consent on -> nothing sent (opt-out wins). G6 licence refresh: consent off + an expired licence cache (so the refresh asks the portal) + an 'active' portal answer -> nothing sent, the record unchanged. G7 nftban_pro_record_consent: refused for a non-root caller (no file); as root writes consent=off/on root:root 0644 through the atomic writer and on clears the legacy mark. Set PCG_SUBJECT_ROOT to an older tree: G1, G3 and G6 must FAIL there. Synthetic token/id values; in-memory sandbox, no network, no real systemd."
# meta:input="cli/lib/nftban/lib/nftban_pro.sh,cli/lib/nftban/cli/cmd_pro.sh,cli/lib/nftban/core/nftban_file_ops.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,jq,mktemp,stat,sha256sum"
# meta:inventory.files=""
# meta:inventory.binaries="bash,jq,mktemp,stat,sha256sum"
# meta:inventory.env_vars="PCG_SUBJECT_ROOT,NFTBAN_PRO_CONSENT_FILE,NFTBAN_PRO_DATA_DIR,NFTBAN_PRO_TOKEN_FILE,NFTBAN_RUN_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="pro_consent_gate_v1241_test"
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
SUBJ="${PCG_SUBJECT_ROOT:-$(cd "$HERE/.." && pwd)}"
PASS=0; FAIL=0; SKIP=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }
sk() { echo "  [SKIP] $1"; SKIP=$((SKIP + 1)); }
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
ROOT=false; [[ $EUID -eq 0 ]] && ROOT=true

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
chmod 755 "$W"
mkdir -p "$W/bin"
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

LEGACY='{"enabled": false, "reason": "user_disabled", "disabled_at": "2026-12-21T00:00:00Z"}'

# fixture <case>: a fresh sandbox; etc/ is the consent directory (0755, owned by the caller)
fixture() {
    local d="$W/$1"; rm -rf "$d"; mkdir -p "$d/etc" "$d/pro" "$d/run" "$d/rec"
    chmod 755 "$d" "$d/etc"
    printf 'F2-SENTINEL-PRO-TOKEN-NOT-A-SECRET-0000\n' > "$d/etc/pro.token"
    printf 'f2f2f2f2f2f2f2f2-5e5e5e5e\n' > "$d/etc/server_id"
}
# run <case> <snippet>: the REAL library and CLI in a clean environment
run() {
    local d="$W/$1"
    env -i PATH="$W/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$d" REC="$d/rec" NFTBAN_CONFIG_DIR="$d/etc" \
        NFTBAN_LIB_DIR="$SUBJ" NFTBAN_PRO_DATA_DIR="$d/pro" NFTBAN_PRO_TOKEN_FILE="$d/etc/pro.token" \
        NFTBAN_PRO_SERVER_ID_FILE="$d/etc/server_id" NFTBAN_RUN_DIR="$d/run" \
        NFTBAN_PRO_CONSENT_FILE="$d/etc/pro.consent" SNIP="$2" \
        bash -c 'source "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1
                 source "$NFTBAN_LIB_DIR/cli/cmd_pro.sh" >/dev/null 2>&1
                 set +e +o pipefail
                 eval "$SNIP"' 2>&1
}
sent() { local n=0 f; for f in "$W/$1"/rec/curl.*; do [[ -f "$f" ]] && grep -q "pro.nftban.com" "$f" && n=$((n + 1)); done; echo "$n"; }

SENDERS='
    nftban_pro_submit_inventory true; echo "submit_rc=$?"
    nftban_pro_check_license; echo "license_rc=$?"
    nftban_pro_is_enabled; echo "enabled_rc=$?"
    nftban_pro_enable_remote; echo "remote_rc=$?"
    nftban_pro_license_check_timer; echo "timer_rc=$?"
    nftban_pro_cmd_license_check; echo "clicheck_rc=$?"
    nftban_pro_cmd_inventory_run --verbose; echo "invrun_rc=$?"'
ACTIVE='{"status":"active","plan":"t","expires_at":"2099-01-01"}'

echo "=== pro_consent_gate_v1241 ($([[ $ROOT == true ]] && echo root || echo "uid $EUID")) ==="

echo "--- G1 no consent record (after an upgrade) ---"
fixture g1; printf '%s\n' "$ACTIVE" > "$W/g1/pro/license.json"
out=$(run g1 "$SENDERS")
if [[ "$(sent g1)" == 0 && ! -e "$W/g1/pro/inventory.json" ]] && ! grep -q "vmagent" "$W/g1/rec/systemctl.log" 2>/dev/null; then
    ok "G1 no consent record: nothing sent, nothing collected, vmagent untouched"
else
    no "G1 no consent record: sent=$(sent g1) inventory=$([[ -e $W/g1/pro/inventory.json ]] && echo written || echo none)"
fi
if [[ $ROOT == true ]]; then
    grep -q "PRO paused: consent not recorded after upgrade — run: nftban pro enroll (or nftban metrics enable --pro)" <<<"$out" \
        && ok "G1 says: PRO paused: consent not recorded after upgrade — run: nftban pro enroll (or nftban metrics enable --pro)" \
        || no "G1 message: $(head -c 300 <<<"$out" | tr '\n' '|')"
else
    sk "G1 message check needs a root-owned consent directory"
fi

echo "--- G2 consent=off ---"
fixture g2; printf '%s\n' "$ACTIVE" > "$W/g2/pro/license.json"; printf 'consent=off\n' > "$W/g2/etc/pro.consent"
out=$(run g2 "$SENDERS")
[[ "$(sent g2)" == 0 ]] && ok "G2 consent=off: nothing sent" || no "G2 sent=$(sent g2)"
if [[ $ROOT == true ]]; then
    grep -q "PRO disabled by the operator; nothing sent" <<<"$out" && ok "G2 says PRO disabled by the operator" \
        || no "G2 message: $(head -c 300 <<<"$out" | tr '\n' '|')"
fi

echo "--- G3 untrusted consent record ---"
g3() { # g3 <case> <label> <setup snippet run in the fixture dir>
    fixture "$1"; printf '%s\n' "$ACTIVE" > "$W/$1/pro/license.json"
    ( cd "$W/$1" && eval "$3" )
    local o; o=$(run "$1" "$SENDERS")
    if [[ "$(sent "$1")" == 0 ]]; then ok "G3 $2: nothing sent"; else no "G3 $2: sent=$(sent "$1")"; fi
    if [[ $ROOT == true ]]; then
        grep -q "consent record is not trusted" <<<"$o" && ok "G3 $2: reported as not trusted" \
            || no "G3 $2: message $(head -c 300 <<<"$o" | tr '\n' '|')"
    fi
}
g3 g3a "symlink to a consent=on file" 'printf "consent=on\n" > on.txt; ln -s ../on.txt etc/pro.consent'
g3 g3b "group-writable record" 'printf "consent=on\n" > etc/pro.consent; chmod 0664 etc/pro.consent'
g3 g3c "group-writable consent directory" 'printf "consent=on\n" > etc/pro.consent; chmod 0775 etc'
g3 g3d "content not recognised" 'printf "consent=yes\n" > etc/pro.consent'
if [[ $ROOT == true ]] && id nobody >/dev/null 2>&1; then
    g3 g3e "record owned by the service account" 'printf "consent=on\n" > etc/pro.consent; chown nobody etc/pro.consent'
    g3 g3f "consent directory owned by the service account" 'printf "consent=on\n" > etc/pro.consent; chown nobody etc'
else
    sk "G3 ownership cases need root"
fi

echo "--- G4 trusted consent=on (positive control) ---"
if [[ $ROOT == true ]]; then
    fixture g4; printf 'consent=on\n' > "$W/g4/etc/pro.consent"; chmod 0644 "$W/g4/etc/pro.consent"
    run g4 'nftban_pro_submit_inventory true >/dev/null 2>&1; nftban_pro_check_license >/dev/null 2>&1; true' >/dev/null
    [[ "$(sent g4)" == 2 ]] && ok "G4 root-owned consent=on: inventory and licence sent" || no "G4 sent=$(sent g4) (want 2)"
else
    sk "G4 needs a root-owned record"
fi

echo "--- G5 legacy opt-out + consent on ---"
fixture g5; printf '%s\n' "$LEGACY" > "$W/g5/pro/status.json"; printf 'consent=on\n' > "$W/g5/etc/pro.consent"
run g5 "$SENDERS" >/dev/null
[[ "$(sent g5)" == 0 ]] && ok "G5 legacy user_disabled wins over consent=on: nothing sent" || no "G5 sent=$(sent g5)"

echo "--- G6 licence refresh with consent off ---"
fixture g6; printf '{"status":"active","plan":"t","expires_at":"2001-01-01"}\n' > "$W/g6/pro/license.json"; printf 'consent=off\n' > "$W/g6/etc/pro.consent"
h0=$(sha256sum "$W/g6/etc/pro.consent")
run g6 'for i in 1 2 3; do nftban_pro_license_check_timer; nftban_pro_cmd_license_check; done' >/dev/null
if [[ "$(sent g6)" == 0 && "$(sha256sum "$W/g6/etc/pro.consent")" == "$h0" ]]; then
    ok "G6 three licence refreshes: nothing sent, the consent record unchanged"
else
    no "G6 sent=$(sent g6) record=$(tr '\n' ' ' < "$W/g6/etc/pro.consent")"
fi

echo "--- G7 recording consent ---"
fixture g7
out=$(run g7 'nftban_pro_record_consent off "test"; echo "rc=$?"')
if [[ $ROOT == true ]]; then
    st=$(stat -c '%U:%G %a' "$W/g7/etc/pro.consent" 2>/dev/null)
    if grep -qx "rc=0" <<<"$out" && grep -qx "consent=off" "$W/g7/etc/pro.consent" && [[ "$st" == "root:root 644" ]]; then
        ok "G7 root records consent=off (root:root 0644)"
    else
        no "G7 off: $(tr '\n' '|' <<<"$out") st=$st"
    fi
    printf '%s\n' "$LEGACY" > "$W/g7/pro/status.json"
    out=$(run g7 'nftban_pro_record_consent on "test"; echo "rc=$?"; nftban_pro_consent_state')
    if grep -qx "rc=0" <<<"$out" && grep -qx "on" <<<"$out" && [[ ! -e "$W/g7/pro/status.json" ]]; then
        ok "G7 root records consent=on and clears the legacy mark"
    else
        no "G7 on: $(tr '\n' '|' <<<"$out")"
    fi
else
    if grep -qx "rc=1" <<<"$out" && [[ ! -e "$W/g7/etc/pro.consent" ]] && grep -q "only from a root shell" <<<"$out"; then
        ok "G7 a non-root caller cannot record consent (no file written)"
    else
        no "G7 non-root: $(tr '\n' '|' <<<"$out")"
    fi
fi

echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[[ $FAIL -eq 0 ]]
