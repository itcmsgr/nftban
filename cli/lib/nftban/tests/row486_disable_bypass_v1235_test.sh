#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.235 row 486: disable/enable contract + emergency boot bypass
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="row486_disable_bypass_v1235_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-10-06"
# meta:description="BEHAVIORAL regression for v1.235 row 486 (contract NFTBAN_ROADMAP/CLI_AUDIT_V1235/ROW486_BEHAVIOUR_CONTRACT_V1235.md sections 2-3). Drives the REAL install/helpers/nftban-boot-early.sh (bypass / bypass-guard / normal modes), the REAL lib/boot_projection.sh state reader and inert body, and the REAL lib/service_control.sh nftban_disable_all / nftban_enable_all with stubbed systemctl, nft, nftban, mount, restorecon and ss on PATH in a sandbox. Asserts: the bypass makes the projection inert before nftables.service by bind mount, rename-swap or create, and the backstop deletes ONLY ip/ip6 nftban and reports it as a divergence; a disabled NFTBan never loads at boot (normal mode); disable writes the unit record once, does not stop nftban-firewall-init.service (its ExecStop deletes the tables; C7b, audit H5), never touches nftables.service or suricata.service, never unmasks, keeps the boot guards armed, publishes the inert projection and with --flush-rules DELETES (never flush-only) only the NFTBan tables; enable switches the stored choice ON before the rebuild, never enables nftables.service, keeps operator choices (module switched off, core unit recorded disabled, masked unit), forces no GeoIP setting, never calls `nftban login enable`, refuses under the bypass and under a failed commit-confirm rollback while enabled, and clears that state when NFTBan was disabled for recovery. Static census: every NFTBan unit carries both the bypass and the failed-rollback conditions; the early units add no ordering to nftables.service; every firewall dispatcher verb that loads or replaces rules (aliases included) calls both guards (E5, audit H4); the upgrade scriptlet reload is gated by the master switch (E6, audit H3); both scriptlet switch lines are executed for on / off / unreadable (E7); no operator text advises `nft flush ruleset` (E8, audit K14). K2 (owner 2026-10-08): one NFTBAN_ENABLED contract: the ONE POSIX reader answers the shared case table under bash, /bin/sh, dash and busybox sh (E9) and is byte-identical in the package-script library, service_control.sh and the boot helper (E10); the package pre-install check stops INVALID/UNKNOWN before any change and the postinst/%post fail on FAILED_CONFIG_INVALID (E16, owner 2026-10-08); INVALID refuses disable/enable before any change (E11/E12) and is null in status JSON (E13); `nftban status` text and --json follow the shared table (E14, audit K2-a); the scriptlets label INVALID as invalid and an unreadable switch file as unknown (E7, K2-b/K2-c); a services.conf(.local) that exists but cannot be read is UNKNOWN for every shell reader and the boot helper: projection byte-identical, state-changing commands refused, status/JSON null (E15, K2d/K2e, K2-c); at boot INVALID leaves the last published projection, off is understood, and the bypass is never blocked (K2a-c)."
# meta:input="None (self-contained sandbox; stubbed system tools)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass"
# meta:depends="bash,awk,grep,sed,mktemp,cmp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,awk,grep,sed,mktemp,cmp"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="row486_disable_bypass_v1235_test"
# meta:ta.owner="firewall"
# meta:ta.module="lifecycle"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:ta.timeout="600"
# =============================================================================
# ta.timeout: measured 347 s on lab2 (2 cores, nobody, 2026-10-09; E14 drives the real status text
# + --json through all 31 switch cases). The 120 s default cut it after E13 on CI (a3ee8b4a).
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../../../.." && pwd)
LIBDIR="$REPO_ROOT/cli/lib/nftban"
EARLY="$REPO_ROOT/install/helpers/nftban-boot-early.sh"
BOOTPROJ="$LIBDIR/lib/boot_projection.sh"
SVC="$LIBDIR/lib/service_control.sh"
INERT_SHIPPED="$LIBDIR/data/nftban-boot-inert.nft"
UNITDIR="$REPO_ROOT/install/systemd"
MARKER='# NFTBAN-PROJECTION-STATE: inert'

pass=0; fail=0
ok(){ echo "  [PASS] $1"; pass=$((pass+1)); }
ko(){ echo "  [FAIL] $1"; fail=$((fail+1)); }
absent(){ echo "  [FAIL] $1 (FAIL-BY-ABSENCE: $2)"; fail=$((fail+1)); }
has_line(){ grep -qxF -- "$2" "$1" 2>/dev/null; }
has(){ grep -qF -- "$2" "$1" 2>/dev/null; }

SB=$(mktemp -d); trap 'rm -rf "$SB"' EXIT
STUB="$SB/bin"; mkdir -p "$STUB"

# ---------------------------------------------------------------------------
# Stubs. Every call is logged to $SB/calls.log as "<tool> <args>".
# ---------------------------------------------------------------------------
cat > "$STUB/mount" <<'EOF'
#!/usr/bin/env bash
echo "mount $*" >> "$SBX/calls.log"
[[ -f "$SBX/mount_fail" ]] && exit 32
exit 0
EOF
cat > "$STUB/restorecon" <<'EOF'
#!/usr/bin/env bash
echo "restorecon $*" >> "$SBX/calls.log"; exit 0
EOF
cat > "$STUB/ss" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
# nft: list tables from $SBX/nft_tables; delete table removes the line; list ruleset
# prints a minimal ruleset; -c always ok; -f logs and returns $SBX/nft_f_rc.
# v1.241 C2: enable asks the installer's classifier (extfw.Detect) before activating; the sandbox
# host is classified empty (no iptables rules), so the enable arms exercise the enable flow itself.
cat > "$STUB/nftban-installer" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == "--detect-external --json" ]] && { echo '{"verdict":"empty","conflict_tables":null,"tables":[]}'; exit 0; }
exit 2
EOF
cat > "$STUB/nft" <<'EOF'
#!/usr/bin/env bash
echo "nft $*" >> "$SBX/calls.log"
case "$*" in
    "list tables")   [[ -f "$SBX/nft_list_fail" ]] && { echo "netlink: Operation not permitted" >&2; exit 1; }
                     cat "$SBX/nft_tables" 2>/dev/null; exit 0 ;;
    "delete table "*) [[ -f "$SBX/nft_delete_fail" ]] && exit 1
                     a="$*"; t="table ${a#delete table }"
                     grep -vxF -- "$t" "$SBX/nft_tables" > "$SBX/nft_tables.n" 2>/dev/null || true
                     mv -f "$SBX/nft_tables.n" "$SBX/nft_tables"; exit 0 ;;
    "list ruleset")  printf 'table ip nftban {\n\tchain input {\n\t\ttype filter hook input priority 0; policy drop;\n\t}\n}\n'; exit 0 ;;
    "-c -f "*)       exit 0 ;;
    *)               exit 0 ;;
esac
EOF
# nftban CLI: log; record the stored switch at the moment of a rebuild.
cat > "$STUB/nftban" <<'EOF'
#!/usr/bin/env bash
echo "nftban $*" >> "$SBX/calls.log"
if [[ "$*" == "firewall rebuild"* ]]; then
    v=$(sed -n 's/^NFTBAN_ENABLED=//p' "$SBX/etc/conf.d/services.conf.local" 2>/dev/null)
    echo "rebuild-saw-switch ${v//\"/}" >> "$SBX/calls.log"
fi
# K5 arm: a render-boot refused by the D10 guard (as the real dispatcher does).
if [[ "$*" == "firewall render-boot"* && -e "$SBX/refuse_render" ]]; then
    echo "REFUSED: firewall render-boot: a commit-confirm rollback FAILED (D10 hold)" >&2
    exit 1
fi
exit 0
EOF
# systemctl: unit states in $SBX/units ("<unit> <is-enabled>"), active set in $SBX/active.
cat > "$STUB/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$SBX/calls.log"
args=(); for a in "$@"; do case "$a" in --*) ;; *) args+=("$a") ;; esac; done
verb="${args[0]:-}"; u="${args[1]:-}"
state_of(){ awk -v u="$1" '$1==u{print $2; f=1} END{if(!f) exit 1}' "$SBX/units"; }
set_state(){ awk -v u="$1" -v s="$2" '$1==u{$2=s} {print}' "$SBX/units" > "$SBX/units.n" && mv -f "$SBX/units.n" "$SBX/units"; }
case "$verb" in
    list-unit-files)
        # Filter like systemd: each remaining arg is an exact name or a glob pattern.
        pats=("${args[@]:1}")
        if [[ ${#pats[@]} -eq 0 ]]; then cat "$SBX/units"; else
            while read -r n s; do
                for p in "${pats[@]}"; do
                    # shellcheck disable=SC2053
                    if [[ "$n" == $p ]]; then echo "$n $s"; break; fi
                done
            done < "$SBX/units"
        fi ;;
    is-enabled) s=$(state_of "$u") || { echo "not-found"; exit 4; }; echo "$s"; [[ "$s" == enabled ]] ;;
    is-active)  if grep -qxF -- "$u" "$SBX/active" 2>/dev/null; then echo active; exit 0; fi; echo inactive; exit 3 ;;
    enable)  s=$(state_of "$u") || exit 1; [[ "$s" == masked ]] && exit 1; set_state "$u" enabled ;;
    disable) s=$(state_of "$u") || exit 1; [[ "$s" == masked ]] || set_state "$u" disabled ;;
    start)   grep -qxF -- "$u" "$SBX/active" 2>/dev/null || echo "$u" >> "$SBX/active" ;;
    stop)    grep -vxF -- "$u" "$SBX/active" > "$SBX/active.n" 2>/dev/null || true; mv -f "$SBX/active.n" "$SBX/active" ;;
    list-timers) echo "Mon 2026-10-06 nftban-maintenance.timer nftban-maintenance.service" ;;
esac
exit 0
EOF
chmod +x "$STUB"/*

fresh(){  # new sandbox state
    rm -rf "${SB:?}/etc" "${SB:?}/data" "${SB:?}/run" "${SB:?}/calls.log" "${SB:?}"/mount_fail "${SB:?}"/nft_* "${SB:?}/units" "${SB:?}/active"
    mkdir -p "$SB/etc/conf.d" "$SB/etc/generated" "$SB/etc/ports.d" "$SB/data/state" "$SB/data/geoip" "$SB/run"
    : > "$SB/calls.log"; : > "$SB/active"
    printf 'table ip nftban\ntable ip6 nftban\ntable inet labforeign\n' > "$SB/nft_tables"
    echo "22/T/I" > "$SB/etc/ports.d/00-ssh.conf"
    : > "$SB/data/geoip/dbip-country-lite.mmdb"
    : > "$SB/etc/nftban.conf"
}
ACTIVE_PROJ=$'#!/usr/sbin/nft -f\n# NFTBAN GENERATED BOOT PROJECTION\ntable ip nftban {\n}\n'

# ===========================================================================
echo "==============================================="
echo "v1.235 row 486: disable/enable contract + emergency bypass"
echo "==============================================="

# ---------------------------------------------------------------- A. early boot helper
echo "[A] nftban-boot-early.sh"
if [[ ! -f "$EARLY" ]]; then
    absent "A0 early-boot helper" "install/helpers/nftban-boot-early.sh missing"
else
    early(){  # mode
        local rc=0
        env -i PATH="$STUB:/usr/bin:/bin" SBX="$SB" \
            NFTBAN_BOOT_PROJECTION="$SB/etc/generated/nftban-boot.nft" \
            NFTBAN_BOOT_INERT="${INERT_SRC:-$INERT_SHIPPED}" \
            NFTBAN_BOOT_STATE_DIR="$SB/run" \
            NFTBAN_SERVICES_CONF="$SB/etc/conf.d/services.conf" \
            bash "$EARLY" "$1" > "$SB/early.out" 2>&1 || rc=$?
        return "$rc"
    }
    st(){ sed -n "s/^$1=//p" "$SB/run/boot-bypass.state" 2>/dev/null; }
    P="$SB/etc/generated/nftban-boot.nft"

    fresh; printf '%s' "$ACTIVE_PROJ" > "$P"
    early bypass || true
    if [[ "$(st outcome)" == "primary" ]] && has "$SB/calls.log" "mount --bind"; then ok "A1 bypass: bind mount -> outcome=primary"
    else ko "A1 bypass primary (outcome=$(st outcome))"; fi

    fresh; printf '%s' "$ACTIVE_PROJ" > "$P"; : > "$SB/mount_fail"
    early bypass || true
    if [[ "$(st outcome)" == "fallback-rename" ]] && has_line "$P" "$MARKER" && has "$P.bypassed" "table ip nftban"; then
        ok "A2 bind fails -> rename-swap: real projection saved as .bypassed, inert in place"
    else ko "A2 rename-swap fallback (outcome=$(st outcome))"; fi

    fresh; cp "$INERT_SHIPPED" "$P"; : > "$SB/mount_fail"
    early bypass || true
    if [[ "$(st outcome)" == "fallback-rename" ]] && has "$SB/run/boot-bypass.state" "already inert" && [[ ! -e "$P.bypassed" ]]; then
        ok "A3 projection already inert -> guarantee holds, nothing swapped"
    else ko "A3 already-inert path (outcome=$(st outcome))"; fi

    fresh
    early bypass || true
    if [[ "$(st outcome)" == "created-inert" ]] && has_line "$P" "$MARKER"; then ok "A4 projection missing -> inert file created"
    else ko "A4 created-inert (outcome=$(st outcome))"; fi

    fresh; printf '%s' "$ACTIVE_PROJ" > "$P"; : > "$SB/mount_fail"
    INERT_SRC="$SB/does-not-exist.nft" early bypass || true
    if [[ "$(st outcome)" == "fallback-rename" ]] && has_line "$P" "$MARKER" && ! has "$P" "table ip nftban"; then
        ok "A5 shipped inert file missing + bind fails -> built-in inert body still written"
    else ko "A5 built-in inert body (outcome=$(st outcome))"; fi

    fresh
    early bypass-guard || true
    if [[ "$(st outcome)" == "backstop-removed" ]] && has "$SB/calls.log" "nft delete table ip nftban" \
       && has "$SB/calls.log" "nft delete table ip6 nftban" && ! has "$SB/calls.log" "labforeign" \
       && has_line "$SB/nft_tables" "table inet labforeign"; then
        ok "A6 backstop: deletes ONLY ip/ip6 nftban (foreign kept), outcome=backstop-removed"
    else ko "A6 backstop removal (outcome=$(st outcome))"; fi

    fresh; : > "$SB/nft_delete_fail"
    early bypass-guard || true
    [[ "$(st outcome)" == "backstop-failed" ]] && ok "A7 backstop delete fails -> backstop-failed" || ko "A7 backstop-failed (outcome=$(st outcome))"

    fresh; : > "$SB/nft_list_fail"
    early bypass-guard || true
    [[ "$(st outcome)" == "backstop-unknown" ]] && ok "A8 nft list fails -> backstop-unknown" || ko "A8 backstop-unknown (outcome=$(st outcome))"

    fresh; printf 'table inet labforeign\n' > "$SB/nft_tables"
    early bypass-guard || true
    if [[ ! -e "$SB/run/boot-bypass.state" ]] && ! has "$SB/calls.log" "nft delete"; then ok "A9 no NFTBan table -> no state change, nothing deleted"
    else ko "A9 clean bypass-guard"; fi

    fresh; cp "$INERT_SHIPPED" "$P"; printf '%s' "$ACTIVE_PROJ" > "$P.bypassed"
    early normal || true
    if has "$P" "table ip nftban" && [[ ! -e "$P.bypassed" ]]; then ok "A10 normal boot restores the projection saved by a bypass boot"
    else ko "A10 normal restore"; fi

    fresh; printf '%s' "$ACTIVE_PROJ" > "$P"
    echo 'NFTBAN_ENABLED="true"' > "$SB/etc/conf.d/services.conf"
    echo 'NFTBAN_ENABLED="false"' > "$SB/etc/conf.d/services.conf.local"
    early normal || true
    if has_line "$P" "$MARKER"; then ok "A11 normal boot: stored switch OFF (.local wins) -> projection made inert"
    else ko "A11 disabled-at-boot enforcement"; fi

    fresh; printf '%s' "$ACTIVE_PROJ" > "$P"
    echo 'NFTBAN_ENABLED="false"' > "$SB/etc/conf.d/services.conf"
    echo 'NFTBAN_ENABLED=true' > "$SB/etc/conf.d/services.conf.local"
    early normal || true
    if has "$P" "table ip nftban" && ! has_line "$P" "$MARKER"; then ok "A12 normal boot: stored switch ON -> projection untouched"
    else ko "A12 enabled projection untouched"; fi
    # K2 (owner 2026-10-08): ONE NFTBAN_ENABLED contract at boot. INVALID changes nothing (the last
    # published projection loads); "off" (not only "false") is understood; the bypass is never
    # blocked by an invalid value.
    fresh; printf '%s' "$ACTIVE_PROJ" > "$P"; mkdir -p "$SB/etc/conf.d"; printf 'NFTBAN_ENABLED=maybe\n' > "$SB/etc/conf.d/services.conf"
    cp "$P" "$SB/proj.before"
    early normal || true
    if cmp -s "$P" "$SB/proj.before" && has "$SB/early.out" "INVALID"; then ok "K2a boot (normal), NFTBAN_ENABLED=maybe -> projection left as last published, warning logged"
    else ko "K2a boot normal with an invalid value (projection changed or no warning)"; fi
    fresh; printf '%s' "$ACTIVE_PROJ" > "$P"; mkdir -p "$SB/etc/conf.d"; printf 'NFTBAN_ENABLED=off\n' > "$SB/etc/conf.d/services.conf"
    early normal || true
    if has_line "$P" "$MARKER"; then ok "K2b boot (normal), NFTBAN_ENABLED=off -> projection made inert (off is OFF, not only 'false')"
    else ko "K2b boot normal with off (not made inert)"; fi
    fresh; printf '%s' "$ACTIVE_PROJ" > "$P"; mkdir -p "$SB/etc/conf.d"; printf 'NFTBAN_ENABLED=maybe\n' > "$SB/etc/conf.d/services.conf"
    early bypass || true
    if [[ "$(st outcome)" == "primary" ]]; then ok "K2c boot bypass with NFTBAN_ENABLED=maybe -> the bypass still acts (outcome=primary)"
    else ko "K2c bypass blocked by an invalid value (outcome=$(st outcome))"; fi
    # K2-c (owner 2026-10-08): services.conf.local PRESENT but unreadable (a directory: unreadable
    # as a file even for root) = UNKNOWN: the projection is left exactly as published, a warning
    # names it, the readable "false" in services.conf does NOT win; the bypass still acts.
    fresh; printf '%s' "$ACTIVE_PROJ" > "$P"; mkdir -p "$SB/etc/conf.d/services.conf.local"; printf 'NFTBAN_ENABLED=false\n' > "$SB/etc/conf.d/services.conf"
    cp "$P" "$SB/proj.before"
    early normal || true
    if cmp -s "$P" "$SB/proj.before" && has "$SB/early.out" "could not be read"; then ok "K2d boot (normal), unreadable services.conf.local -> UNKNOWN: projection byte-identical, warning logged (readable 'false' does not win)"
    else ko "K2d boot normal with an unreadable services.conf.local (projection changed or no warning)"; fi
    fresh; printf '%s' "$ACTIVE_PROJ" > "$P"; mkdir -p "$SB/etc/conf.d/services.conf.local"
    early bypass || true
    if [[ "$(st outcome)" == "primary" ]]; then ok "K2e boot bypass with an unreadable services.conf.local -> the bypass still acts"
    else ko "K2e bypass blocked by an unreadable switch file (outcome=$(st outcome))"; fi
fi

# ---------------------------------------------------------------- B. projection library
echo "[B] lib/boot_projection.sh"
if ! grep -q '^nftban_boot_projection_state()' "$BOOTPROJ" 2>/dev/null; then
    absent "B0 nftban_boot_projection_state" "function missing"
else
    bp(){ env -i PATH="/usr/bin:/bin" bash -c 'set -Eeuo pipefail; source "$1"; shift; "$@"' _ "$BOOTPROJ" "$@" 2>/dev/null; }
    fresh; P="$SB/etc/generated/nftban-boot.nft"
    printf '%s' "$ACTIVE_PROJ" > "$P"; s1=$(bp nftban_boot_projection_state "$P")
    cp "$INERT_SHIPPED" "$P"; s2=$(bp nftban_boot_projection_state "$P")
    s3=$(bp nftban_boot_projection_state "$SB/nope.nft")
    printf '# only a comment\n' > "$P"; s4=$(bp nftban_boot_projection_state "$P")
    if [[ "$s1/$s2/$s3/$s4" == "active/inert/missing/unknown" ]]; then ok "B1 state reader: active/inert/missing/unknown"
    else ko "B1 state reader ($s1/$s2/$s3/$s4)"; fi
    bp bash -c 'source "$0"; { nftban_boot_projection_inert_body | sed -n 1p; nftban_boot_projection_header; nftban_boot_projection_inert_body | sed -n "2,\$p"; }' "$BOOTPROJ" > "$SB/inert.gen" || true
    if cmp -s "$SB/inert.gen" "$INERT_SHIPPED"; then ok "B2 shipped inert file is byte-identical to the publisher's inert output"
    else ko "B2 shipped inert file differs from the publisher output"; fi
fi

# ---------------------------------------------------------------- C. disable / enable
echo "[C] lib/service_control.sh disable/enable"
UNITS_BASE=$'nftband.service enabled\nnftband.socket enabled\nnftban-maintenance.timer enabled\nnftban-watchdog.timer enabled\nnftban-health.timer enabled\nnftban-core-geoip.timer enabled\nnftban-botscan.timer enabled\nnftban-queue.timer enabled\nnftban-tunnel.timer masked\nnftban-boot-bypass.service enabled\nnftban-boot-bypass-guard.service enabled\nnftban-boot-normal.service enabled\nnftban-commit-confirm-boot.service enabled\nnftables.service enabled\nsuricata.service enabled'
svc(){  # snippet; runs the REAL library in a fresh shell under strict mode
    local rc=0
    env -i PATH="$STUB:/usr/bin:/bin" SBX="$SB" HOME="$SB" \
        NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_RUN_DIR="$SB/run" NFTBAN_WRITERS_DIR="$SB/run" \
        NFTBAN_INSTALLER_BIN="$STUB/nftban-installer" EUID_OVERRIDE=0 \
        bash -c 'set -Eeuo pipefail; source "$1"; shift; eval "$1"' _ "$SVC" "$1" > "$SB/svc.out" 2>&1 || rc=$?
    return "$rc"
}
rec="$SB/data/state/disable-units.state"
# EUID is read-only and the subjects refuse unless root. The runner is unprivileged
# (uid 65534 in the lab, CI user in CI), so ONLY the privilege gate is neutralised:
# both functions are re-declared from their own source with `$EUID -ne 0` -> `0 -ne 0`.
# The subject logic is otherwise byte-for-byte the shipped code.
cat > "$SB/euid_shim.sh" <<'EOF'
for _f in nftban_disable_all nftban_enable_all; do
    eval "$(declare -f "$_f" | sed 's/\[\[ \$EUID -ne 0 \]\]/[[ 0 -ne 0 ]]/')"
done
EOF
# v1.242: no other firewall; the conflict library with its contract (its texts: enable_after_conflict_v1242_test).
svc_root(){ svc "source \"$SB/euid_shim.sh\"; nftban_fw_conflicts(){ :; }; nftban_fw_conflict_names(){ :; }; $1"; }

if ! grep -q '^_nftban_record_units()' "$SVC" 2>/dev/null; then
    absent "C0 disable unit record" "_nftban_record_units missing"
fi
fresh; printf '%s\n' "$UNITS_BASE" > "$SB/units"; printf 'nftband.service\nnftband.socket\nnftban-maintenance.timer\nnftables.service\nsuricata.service\n' > "$SB/active"
rc=0; svc_root 'nftban_disable_all' || rc=$?
if [[ -f "$rec" ]] && has "$rec" $'nftban-maintenance.timer\tenabled' && has "$rec" "recorded_at="; then ok "C1 disable writes the unit record (is-enabled + is-active per unit)"
else ko "C1 unit record (rc=$rc)"; fi
if ! grep -E 'systemctl (stop|disable|enable|mask|unmask) (nftables|suricata)\.service' "$SB/calls.log" >/dev/null; then ok "C2 nftables.service and suricata.service never stopped/disabled/enabled/masked"
else ko "C2 shared services touched: $(grep -E 'systemctl (stop|disable|enable|mask) (nftables|suricata)' "$SB/calls.log" | tr '\n' ';')"; fi
if ! grep -E 'systemctl (disable|unmask|mask) nftban-tunnel\.timer' "$SB/calls.log" >/dev/null && [[ "$(awk '$1=="nftban-tunnel.timer"{print $2}' "$SB/units")" == masked ]]; then ok "C3 masked unit left masked (never disabled/unmasked)"
else ko "C3 masked unit handling"; fi
if ! grep -E 'systemctl (stop|disable) nftban-(boot-bypass|boot-bypass-guard|boot-normal|commit-confirm-boot)\.service' "$SB/calls.log" >/dev/null; then ok "C4 boot guard units + commit-confirm-boot never stopped/disabled"
else ko "C4 boot guards touched"; fi
if has "$SB/etc/conf.d/services.conf.local" 'NFTBAN_ENABLED="false"' && has "$SB/calls.log" "nftban firewall render-boot --inert"; then ok "C5 stored switch OFF + inert projection published"
else ko "C5 switch/inert publish"; fi
if [[ "$(awk '$1=="nftban-maintenance.timer"{print $2}' "$SB/units")" == disabled ]] && ! grep -qxF "nftban-maintenance.timer" "$SB/active"; then ok "C6 NFTBan units stopped and disabled"
else ko "C6 NFTBan units not stopped/disabled"; fi
if ! grep -E '^nft (delete|flush)' "$SB/calls.log" >/dev/null; then ok "C7 plain disable leaves NFTBan rules in the kernel (no delete/flush)"
else ko "C7 plain disable touched kernel tables"; fi
cp "$rec" "$SB/rec.first" 2>/dev/null || : > "$SB/rec.first"   # base: no record (arm C8 then fails, not the harness)
svc_root 'nftban_disable_all' || true
if cmp -s "$rec" "$SB/rec.first"; then ok "C8 repeated disable never overwrites the original record"
else ko "C8 record overwritten"; fi

# C5b (audit K5, 2026-10-08): when the inert publish is refused (D10 hold), disable must SAY WHY;
# the refusal was hidden (2>/dev/null) and only a generic warning remained.
fresh; printf '%s\n' "$UNITS_BASE" > "$SB/units"; : > "$SB/active"; : > "$SB/refuse_render"
rc=0; svc_root 'nftban_disable_all' || rc=$?
if [[ $rc -ne 0 ]] && has "$SB/svc.out" "could NOT be published" && has "$SB/svc.out" "cause: REFUSED: firewall render-boot: a commit-confirm rollback FAILED (D10 hold)"; then
    ok "C5b refused inert publish: disable reports the refusal's cause (rc != 0)"
else ko "C5b refused inert publish (rc=$rc cause shown=$(has "$SB/svc.out" "cause: REFUSED" && echo y || echo n))"; fi
rm -f "$SB/refuse_render"

# C7b (audit H5, 2026-10-08): a stop of nftban-firewall-init.service deleted ip/ip6 nftban up to
# v1.241 (ExecStop). v1.242: the unit has no ExecStop; a copy of an operator can still have the old
# one, so a plain disable still does not stop that unit (it is disabled: not started at the next boot).
_fi_unit="$REPO_ROOT/install/systemd/nftban-firewall-init.service"
fresh; printf '%s\nnftban-firewall-init.service enabled\n' "$UNITS_BASE" > "$SB/units"
printf 'nftband.service\nnftban-firewall-init.service\nnftables.service\n' > "$SB/active"
rc=0; svc_root 'nftban_disable_all' || rc=$?
if ! grep -qE '^ExecStop' "$_fi_unit" \
   && ! grep -qxF 'systemctl stop nftban-firewall-init.service' "$SB/calls.log" \
   && [[ "$(awk '$1=="nftban-firewall-init.service"{print $2}' "$SB/units")" == disabled ]]; then
    ok "C7b plain disable does NOT stop nftban-firewall-init.service, and the unit deletes nothing when it stops; the unit is disabled"
else ko "C7b firewall-init on plain disable (rc=$rc stop=$(grep -cxF 'systemctl stop nftban-firewall-init.service' "$SB/calls.log") state=$(awk '$1=="nftban-firewall-init.service"{print $2}' "$SB/units"))"; fi

fresh; printf '%s\n' "$UNITS_BASE" > "$SB/units"
rc=0; svc_root 'nftban_disable_all --flush-rules' || rc=$?
if has "$SB/calls.log" "nft delete table ip nftban" && has "$SB/calls.log" "nft delete table ip6 nftban" \
   && ! grep -E '^nft flush table' "$SB/calls.log" >/dev/null && has_line "$SB/nft_tables" "table inet labforeign" \
   && ! grep -E '^table (ip|ip6) nftban$' "$SB/nft_tables" >/dev/null && has "$SB/svc.out" "Verified: no NFTBan table"; then
    ok "C9 --flush-rules DELETES only ip/ip6 nftban (no flush-only), foreign kept, verified from the kernel"
else ko "C9 --flush-rules (rc=$rc): $(tail -4 "$SB/svc.out" | tr "\n" "|") tables: $(tr "\n" "," < "$SB/nft_tables") nftcalls: $(grep "^nft " "$SB/calls.log" | tr "\n" ";") out: $(grep -E "Removing|STILL|Verified|ERROR|WARNING" "$SB/svc.out" | tr "\n" ";")"; fi

# enable: build a disabled host with a record, then change settings while disabled.
fresh; printf '%s\n' "$UNITS_BASE" > "$SB/units"
svc_root 'nftban_disable_all' >/dev/null 2>&1 || true
# operator changes while disabled: a recorded-enabled core unit was recorded disabled for queue
awk -F'\t' 'BEGIN{OFS="\t"} $1=="nftban-queue.timer"{$2="disabled"} {print}' "$rec" > "$rec.n" && mv "$rec.n" "$rec"
mkdir -p "$SB/etc/conf.d/botscan"; echo 'BOTSCAN_ENABLED="false"' > "$SB/etc/conf.d/botscan/main.conf"
echo 'NFTBAN_GEOIP_ENABLED="false"' >> "$SB/etc/nftban.conf"
: > "$SB/calls.log"
rc=0; svc_root 'nftban_emergency_bypass_active(){ return 1; }; nftban_enable_all' || rc=$?
if grep -qxF "rebuild-saw-switch true" "$SB/calls.log"; then ok "C10 enable switches the stored choice ON before the rebuild"
else ko "C10 rebuild ran with switch: $(sed -n 's/^rebuild-saw-switch //p' "$SB/calls.log")"; fi
if ! grep -E 'systemctl (enable|start|unmask) nftables\.service' "$SB/calls.log" >/dev/null && ! grep -E 'systemctl (enable|start) suricata\.service' "$SB/calls.log" >/dev/null; then
    ok "C11 enable never enables/starts nftables.service or suricata.service"
else ko "C11 shared service enabled by enable"; fi
if [[ "$(awk '$1=="nftban-botscan.timer"{print $2}' "$SB/units")" != enabled ]]; then ok "C12 module switched OFF while disabled stays off (recorded enabled)"
else ko "C12 botscan timer re-enabled against the current switch"; fi
if [[ "$(awk '$1=="nftban-queue.timer"{print $2}' "$SB/units")" != enabled ]]; then ok "C13 unit recorded disabled stays disabled"
else ko "C13 recorded-disabled unit enabled"; fi
if [[ "$(awk '$1=="nftban-tunnel.timer"{print $2}' "$SB/units")" == masked ]] && ! grep -E 'systemctl unmask' "$SB/calls.log" >/dev/null; then ok "C14 masked unit stays masked"
else ko "C14 masked unit changed"; fi
if [[ "$(awk '$1=="nftban-maintenance.timer"{print $2}' "$SB/units")" == enabled ]]; then ok "C15 core unit recorded enabled is restored"
else ko "C15 core unit not restored"; fi
if ! has "$SB/etc/conf.d/services.conf.local" 'NFTBAN_GEOIP_ENABLED="true"' && [[ "$(awk '$1=="nftban-core-geoip.timer"{print $2}' "$SB/units")" != enabled ]]; then
    ok "C16 GeoIP switched off stays off (no forced NFTBAN_GEOIP_ENABLED=true)"
else ko "C16 GeoIP forced on"; fi
# C16b (v1.241): yes, on and 1 switch GeoIP on too; off, no and an unknown value stay off.
_c16b_file="$SB/calls.c10"; cp "$SB/calls.log" "$_c16b_file"; cp "$SB/svc.out" "$SB/svc.c10"; _c16b_rec=absent; [[ -f "$rec" ]] && _c16b_rec=present; _c16b_bad=""
for _v in yes:enabled on:enabled 1:enabled off:disabled no:disabled maybe:disabled; do
    fresh; printf '%s\n' "$UNITS_BASE" | sed 's/^nftban-core-geoip.timer enabled$/nftban-core-geoip.timer disabled/' > "$SB/units"
    rm -f "$SB/data/geoip/"*; printf 'NFTBAN_GEOIP_ENABLED="%s"\n' "${_v%%:*}" > "$SB/etc/nftban.conf"
    svc_root 'nftban_emergency_bypass_active(){ return 1; }; nftban_enable_all' || true
    _dl=disabled; has "$SB/calls.log" "nftban geoip update" && _dl=enabled
    _mi=disabled; has "$SB/svc.out" "GeoIP database: missing" && _mi=enabled
    _ti=$(awk '$1=="nftban-core-geoip.timer"{print $2}' "$SB/units")
    [[ "$_ti/$_dl/$_mi" == "${_v##*:}/${_v##*:}/${_v##*:}" ]] || _c16b_bad+=" ${_v%%:*}: timer=$_ti download=$_dl missing-named=$_mi;"
done
if [[ -z "$_c16b_bad" ]]; then ok "C16b GeoIP yes/on/1 = on, off/no/unknown = off (timer, download, final check)"
else ko "C16b GeoIP values:$_c16b_bad"; fi
cp "$_c16b_file" "$SB/calls.log"; cp "$SB/svc.c10" "$SB/svc.out"; [[ "$_c16b_rec" == absent ]] || : > "$rec"
if ! has "$SB/calls.log" "nftban login enable"; then ok "C17 enable never calls 'nftban login enable' (no settings rewrite)"
else ko "C17 login enable called"; fi
if [[ $rc -eq 0 && ! -f "$rec" ]]; then ok "C18 successful enable removes the record"
else ko "C18 record after enable (rc=$rc, record $( [[ -f "$rec" ]] && echo present || echo absent)); out: $(tail -3 "$SB/svc.out" | tr '\n' '|')"; fi

# enable refuses under the bypass. /proc/cmdline has no test hook: the subject function
# nftban_emergency_bypass_active is stubbed (TESTABILITY GAP, reported).
fresh; printf '%s\n' "$UNITS_BASE" > "$SB/units"; : > "$SB/calls.log"
rc=0; svc_root 'nftban_emergency_bypass_active(){ return 0; }; nftban_enable_all' || rc=$?
if [[ $rc -ne 0 ]] && has "$SB/svc.out" "EMERGENCY BYPASS ACTIVE" && ! has "$SB/calls.log" "firewall rebuild"; then ok "C19 enable refuses under the emergency bypass (nothing rebuilt)"
else ko "C19 enable under bypass (rc=$rc)"; fi

# D10 with enable
fresh; printf '%s\n' "$UNITS_BASE" > "$SB/units"; : > "$SB/data/state/commit-confirm.rollback-failed"
printf 'apply_id=X1\nstatus=rollback-failed\n' > "$SB/data/state/commit-confirm.state"
echo 'NFTBAN_ENABLED="true"' > "$SB/etc/conf.d/services.conf.local"
rc=0; svc_root 'nftban_emergency_bypass_active(){ return 1; }; nftban_enable_all' || rc=$?
if [[ $rc -ne 0 ]] && has "$SB/svc.out" "ROLLBACK FAILED" && [[ -e "$SB/data/state/commit-confirm.rollback-failed" ]]; then ok "C20 failed rollback + NFTBan enabled -> enable refuses, state kept"
else ko "C20 enable with failed rollback (rc=$rc)"; fi
echo 'NFTBAN_ENABLED="false"' > "$SB/etc/conf.d/services.conf.local"
rc=0; svc_root 'nftban_emergency_bypass_active(){ return 1; }; nftban_enable_all' || rc=$?
if [[ ! -e "$SB/data/state/commit-confirm.rollback-failed" ]] && has_line "$SB/data/state/commit-confirm.state" "status=abandoned"; then
    ok "C21 NFTBan disabled for recovery -> enable clears the marker, record status=abandoned"
else ko "C21 recovery enable (rc=$rc)"; fi

# ---------------------------------------------------------------- E. unit census
echo "[E] systemd unit census"
shopt -s nullglob
missing_k=""; missing_d=""
for f in "$UNITDIR"/nftban*.service "$UNITDIR"/nftban*.timer "$UNITDIR"/nftban*.socket "$UNITDIR"/nftband.service "$UNITDIR"/nftband.socket; do
    b=$(basename "$f")
    case "$b" in nftban-boot-bypass.service|nftban-boot-bypass-guard.service|nftban-boot-normal.service|nftban-commit-confirm-boot.service) continue ;; esac
    # Read-only diagnosis and failure notification stay available under bypass / D10.
    case "$b" in nftban-firewall-validate.service|nftban-alert@.service) continue ;; esac
    has_line "$f" 'ConditionKernelCommandLine=!nftban=disabled' || missing_k="$missing_k $b"
    has_line "$f" 'ConditionPathExists=!/var/lib/nftban/state/commit-confirm.rollback-failed' || missing_d="$missing_d $b"
done
[[ -z "$missing_k" ]] && ok "E1 every NFTBan unit carries ConditionKernelCommandLine=!nftban=disabled" || ko "E1 missing bypass condition:$missing_k"
[[ -z "$missing_d" ]] && ok "E2 every NFTBan unit carries the failed-rollback condition" || ko "E2 missing D10 condition:$missing_d"
held=""
for b in nftban-firewall-validate.service nftban-alert@.service nftban-commit-confirm-boot.service; do
    f="$UNITDIR/$b"
    [[ -f "$f" ]] || { held="$held $b(absent)"; continue; }
    has_line "$f" 'ConditionPathExists=!/var/lib/nftban/state/commit-confirm.rollback-failed' && held="$held $b(D10)"
    [[ "$b" != nftban-commit-confirm-boot.service ]] && has_line "$f" 'ConditionKernelCommandLine=!nftban=disabled' && held="$held $b(bypass)"
done
[[ -z "$held" ]] && ok "E2b diagnosis/alert/recovery units are NOT held by the bypass / D10 conditions" || ko "E2b held:$held"
bad=""
for b in nftban-boot-bypass.service nftban-boot-bypass-guard.service nftban-boot-normal.service nftban-commit-confirm-boot.service; do
    f="$UNITDIR/$b"
    [[ -f "$f" ]] || { bad="$bad $b(absent)"; continue; }
    has_line "$f" 'DefaultDependencies=no' || bad="$bad $b(DefaultDependencies)"
    if [[ "$b" != nftban-boot-bypass-guard.service ]] && grep -E '^(After|Requires|Wants|BindsTo)=.*nftables\.service' "$f" >/dev/null; then bad="$bad $b(orders-after-nftables)"; fi
done
[[ -z "$bad" ]] && ok "E3 early units: DefaultDependencies=no, no ordering after nftables.service (except the guard)" || ko "E3 early units:$bad"
# E4: the legacy rollback pair is RETIRED: not shipped, and converged away on upgrade.
_dep="$REPO_ROOT/build/deprecated-units.yaml"
if [[ ! -e "$UNITDIR/nftban-rollback.service" && ! -e "$UNITDIR/nftban-rollback.timer" ]] \
   && grep -qxF -- '  - name: nftban-rollback.timer' "$_dep" && grep -qxF -- '  - name: nftban-rollback.service' "$_dep"; then
    ok "E4 legacy nftban-rollback.timer/.service retired (not shipped; registered stop_disable_remove)"
else ko "E4 legacy rollback units still shipped or not registered for upgrade cleanup (registry: $_dep)"; fi

# E5 (audit H4, 2026-10-08): EVERY firewall dispatcher verb that loads or replaces rules carries
# BOTH guards (R-DEC bypass, D10 rollback-failed). Derived from the dispatcher itself, so an alias
# such as `init` (-> firewall_rebuild) cannot bypass them.
_fw="$LIBDIR/cli/cmd_firewall.sh"
_unguarded=$(awk '/^        [a-z|-]+\)$/{v=$1; sub(/\)$/,"",v); blk=""; next}
    v!="" {blk=blk"\n"$0}
    v!="" && /^            ;;$/ {
        if (blk ~ /(firewall_rebuild|firewall_reload|firewall_reset|firewall_restore|_firewall_render_boot) "\$@"/ \
            && !(blk ~ /_fw_bypass_guard / && blk ~ /_fw_cc_guard /)) printf "%s ", v
        v="" }' "$_fw")
_loaders=$(grep -cE '^[[:space:]]+(firewall_rebuild|firewall_reload|firewall_reset|firewall_restore|_firewall_render_boot) "\$@"' "$_fw" || true)
if [[ "$_loaders" -ge 6 && -z "$_unguarded" ]]; then
    ok "E5 every rule-loading firewall verb ($_loaders call sites) carries the bypass and the rollback-failed guard"
else ko "E5 rule-loading verbs WITHOUT both guards: ${_unguarded:-none} (loader call sites=$_loaders)"; fi

# E6 (audit H3, owner U1, 2026-10-08): an UPGRADE of a disabled host loads no NFTBan rules. The
# DEB postinst and RPM %post scriptlet reload must be gated by the shared switch reader.
_post="$REPO_ROOT/packaging/deb/postinst"; _spec="$REPO_ROOT/packaging/build_nftban.sh"
_h3=0
for _f in "$_post" "$_spec"; do
    _rl=$(grep -n -m1 'nftban firewall reload --quiet' "$_f" | cut -d: -f1 || true)
    _gate=$(grep -n -m1 '_nftban_switch=.*service_control.sh.*nftban_is_enabled' "$_f" | cut -d: -f1 || true)
    _off=$(grep -n -m1 '_nftban_switch" = "off" \]; then' "$_f" | cut -d: -f1 || true)
    # The reload must sit in the SAME if/elif chain as the off-branch: no "fi" at the chain's
    # indentation between the off-branch and the reload (K2-c added branches; a line-count window
    # was only a proxy for this).
    _chainfi=""
    if [[ -n "$_rl" && -n "$_off" ]]; then
        # one awk over the file (no pipe: EPIPE gate): the off-branch indentation, then the first
        # "fi" at that indentation strictly between the off-branch and the reload.
        _chainfi=$(awk -v o="$_off" -v r="$_rl" 'NR==o { match($0, /^[ \t]*/); ind=substr($0, 1, RLENGTH) }
            NR>o && NR<r && $0==ind "fi" { print NR; exit }' "$_f")
    fi
    [[ -n "$_rl" && -n "$_gate" && -n "$_off" && "$_gate" -lt "$_off" && "$_off" -lt "$_rl" && $((_off - _gate)) -le 2 && -z "$_chainfi" ]] \
        || { _h3=1; echo "      $_f: reload line=${_rl:-?} switch read=${_gate:-none} off-branch=${_off:-none} chain closed before reload=${_chainfi:-no}"; }
done
if [[ $_h3 -eq 0 ]]; then ok "E6 DEB postinst and RPM %post upgrade reload are skipped while NFTBan is disabled (shared reader nftban_is_enabled)"
else ko "E6 upgrade reload not gated by the master switch"; fi

# E7 (audit H3 follow-up, 2026-10-08): EXECUTE the exact switch line of both scriptlets (the RPM
# copy unescaped from the heredoc) with the reader pointed at this tree, in a clean environment:
# stored ON -> "on"; the services.conf.local override that `disable all` writes -> "off"; a reader
# that cannot be loaded -> "" (the scriptlet then says "could not be read", never "disabled").
e7(){  # <scriptlet line> <config dir> <lib dir> -> prints the decided value
    env -i PATH="/usr/bin:/bin" HOME="$SB" NFTBAN_CONFIG_DIR="$2" NFTBAN_LIB_DIR="$3" \
        bash -c 'eval "$1"; printf "%s" "${_nftban_switch-UNSET}"' _ "${1//\/usr\/lib\/nftban\/lib\/service_control.sh/$3/lib/service_control.sh}"
}
_e7_ok=1
for _src in deb rpm; do
    if [[ $_src == deb ]]; then _line=$(grep -m1 '^ *_nftban_switch=\$(bash -c' "$REPO_ROOT/packaging/deb/postinst" | sed 's/^ *//')
    else _line=$(grep -m1 '^ *_nftban_switch=\\\$(bash -c' "$REPO_ROOT/packaging/build_nftban.sh" | sed 's/^ *//; s/\\\$/$/g'); fi
    [[ -n "$_line" ]] || { _e7_ok=0; echo "      $_src: switch line not found"; continue; }
    rm -rf "$SB/e7"; mkdir -p "$SB/e7/on/conf.d" "$SB/e7/off/conf.d"
    printf 'NFTBAN_ENABLED="true"\n' > "$SB/e7/on/conf.d/services.conf"
    printf 'NFTBAN_ENABLED="true"\n' > "$SB/e7/off/conf.d/services.conf"
    printf 'NFTBAN_ENABLED="false"\n' > "$SB/e7/off/conf.d/services.conf.local"
    mkdir -p "$SB/e7/inv/conf.d"; printf 'NFTBAN_ENABLED=maybe\n' > "$SB/e7/inv/conf.d/services.conf"
    a1=$(e7 "$_line" "$SB/e7/on" "$LIBDIR"); a2=$(e7 "$_line" "$SB/e7/off" "$LIBDIR"); a3=$(e7 "$_line" "$SB/e7/on" "$SB/e7/no-such-lib")
    a4=$(e7 "$_line" "$SB/e7/inv" "$LIBDIR")
    mkdir -p "$SB/e7/unk/conf.d/services.conf.local"; printf 'NFTBAN_ENABLED=true\n' > "$SB/e7/unk/conf.d/services.conf"
    a5=$(e7 "$_line" "$SB/e7/unk" "$LIBDIR")
    [[ "$a1" == on && "$a2" == off && -z "$a3" && "$a4" == invalid && "$a5" == unknown ]] || { _e7_ok=0; echo "      $_src: stored-on=[$a1] local-off=[$a2] reader-unloadable=[$a3] invalid=[$a4] switch-file-unreadable=[$a5] (want on / off / empty / invalid / unknown)"; }
done
if [[ $_e7_ok -eq 1 ]]; then ok "E7 both scriptlet switch lines EXECUTED: stored on -> on; disable's .local override -> off; unloadable reader -> unread (not 'disabled'); NFTBAN_ENABLED=maybe -> invalid (K2-b, not 'off'); unreadable services.conf.local -> unknown (K2-c, not 'on')"
else ko "E7 scriptlet switch decision"; fi

# E8 (audit K14, 2026-10-08): no shipped operator text ADVISES `nft flush ruleset` (it deletes
# every table, Docker's included). Lines that warn against it (NOT / never / do not) are allowed.
_k14=$(grep -rnE '(echo|printf).*nft flush ruleset' "$LIBDIR" --include='*.sh' 2>/dev/null \
       | grep -v '/tests/' | grep -viE 'NOT|never|do not|don.t' || true)
if [[ -z "$_k14" ]]; then ok "E8 no operator text advises 'nft flush ruleset'"
else ko "E8 operator text advises 'nft flush ruleset': ${_k14:0:300}"; fi

# E9 (owner K2): the ONE POSIX reader answers the SHARED case table exactly like the Go reader
# (configloader.ParseSwitch is held to the same file by master_switch_test.go), under bash AND
# under the package-script shells (/bin/sh, dash and busybox sh when present): the same text runs
# in the DEB preinst / RPM %pre (owner 2026-10-08).
_k2tbl="$REPO_ROOT/scripts/ci/data/master-switch-cases.tsv"; _k2bad=""; _k2n=0
IMM="$LIBDIR/lib/nftban_immutable_owned.sh"
_k2blk(){ awk '/^# >>> NFTBAN_ENABLED reader /{c=1} c{print} /^# <<< NFTBAN_ENABLED reader <<</{exit}' "$1"; }
_k2fn_svc=$(_k2blk "$SVC"); _k2fn_early=$(_k2blk "$EARLY"); _k2fn_imm=$(_k2blk "$IMM")
_k2shells=(bash); for _k2sh in sh dash; do command -v "$_k2sh" >/dev/null 2>&1 && _k2shells+=("$_k2sh"); done
_k2bb=0; command -v busybox >/dev/null 2>&1 && busybox sh -c ':' 2>/dev/null && _k2bb=1
while IFS=$'\t' read -r _k2in _k2want || [[ -n "${_k2in:-}" ]]; do
    [[ -z "$_k2in" || "$_k2in" == \#* ]] && continue
    [[ "$_k2in" == "<EMPTY>" ]] && _k2in=""
    _k2n=$((_k2n+1))
    for _k2sh in "${_k2shells[@]}"; do
        _k2got=$("$_k2sh" -c "$_k2fn_imm"$'\n''_nftban_switch_word "$1"' _ "$_k2in" 2>/dev/null) || _k2got="(no reader)"
        [[ "$_k2got" == "$_k2want" ]] || _k2bad+=" ${_k2sh}[${_k2in}]=${_k2got}(want ${_k2want})"
    done
    if [[ $_k2bb -eq 1 ]]; then
        _k2got=$(busybox sh -c "$_k2fn_imm"$'\n''_nftban_switch_word "$1"' _ "$_k2in" 2>/dev/null) || _k2got="(no reader)"
        [[ "$_k2got" == "$_k2want" ]] || _k2bad+=" busybox[$_k2in]=$_k2got(want $_k2want)"
    fi
done < "$_k2tbl"
if [[ $_k2n -ge 30 && -z "$_k2bad" ]]; then ok "E9 the ONE reader gives the shared table's answer for all $_k2n cases under: ${_k2shells[*]}$([[ $_k2bb -eq 1 ]] && echo ' busybox')"
else ko "E9 switch contract mismatch (cases=$_k2n):${_k2bad:0:1500}"; fi
# E10: one text, three places: the package-script library (canonical, inlined into the DEB
# scripts and the RPM %pre), lib/service_control.sh and the boot helper are byte-identical.
if [[ -n "$_k2fn_imm" && "$_k2fn_imm" == "$_k2fn_svc" && "$_k2fn_imm" == "$_k2fn_early" ]]; then ok "E10 the NFTBAN_ENABLED reader is byte-identical in nftban_immutable_owned.sh, service_control.sh and the boot helper"
else ko "E10 the copies of the NFTBAN_ENABLED reader differ (imm=${#_k2fn_imm} svc=${#_k2fn_svc} early=${#_k2fn_early} bytes)"; fi
_k2line(){  # <-F substring | -x whole line> <text> <file> -> number of the first matching line (no pipe)
    local _n=0 _x
    while IFS= read -r _x || [[ -n "$_x" ]]; do
        _n=$((_n+1))
        if [[ "$1" == -x ]]; then [[ "$_x" == "$2" ]] && { echo "$_n"; return 0; }
        else [[ "$_x" == *"$2"* ]] && { echo "$_n"; return 0; }; fi
    done < "$3"
    return 0
}
# E16 (owner 2026-10-08): the PACKAGE pre-install check, under /bin/sh in a clean environment:
# absent / on / off proceed; INVALID and UNKNOWN stop (rc 1) naming the value or the file. And
# the call sites: DEB preinst (install|upgrade) and RPM %pre call it, before the forward
# preflight; the postinst / %post fail the transaction on FAILED_CONFIG_INVALID only.
e16(){  # <setup: none|on|off|maybe|unread> -> "rc<TAB>stderr"
    local d="$SB/e16"; rm -rf "$d"; mkdir -p "$d/conf.d"
    case "$1" in
        on) printf 'NFTBAN_ENABLED=yes\n' > "$d/conf.d/services.conf" ;;
        off) printf 'NFTBAN_ENABLED=true\n' > "$d/conf.d/services.conf"; printf 'NFTBAN_ENABLED=Off\n' > "$d/conf.d/services.conf.local" ;;
        maybe) printf 'NFTBAN_ENABLED=true\n' > "$d/conf.d/services.conf"; printf 'NFTBAN_ENABLED=maybe\n' > "$d/conf.d/services.conf.local" ;;
        unread) printf 'NFTBAN_ENABLED=true\n' > "$d/conf.d/services.conf"; mkdir -p "$d/conf.d/services.conf.local" ;;
        readfail) printf 'NFTBAN_ENABLED=true\n' > "$d/conf.d/services.conf"; ln -s /proc/self/mem "$d/conf.d/services.conf.local" ;;
    esac
    local rc=0
    env -i PATH="/usr/bin:/bin" NFTBAN_CONFIG_DIR="$d" /bin/sh -c '. "$1"; nftban_master_switch_preflight' _ "$IMM" 2>"$SB/e16.err" || rc=$?
    printf '%s' "$rc"
}
_e16=""
for _c in none on off; do [[ "$(e16 $_c)" == 0 ]] || _e16+=" $_c->stop($(head -c 200 "$SB/e16.err"))"; done
[[ "$(e16 maybe)" == 1 ]] && has "$SB/e16.err" "STOPPED before any change: NFTBan master switch is INVALID (NFTBAN_ENABLED=maybe in $SB/e16/conf.d/services.conf.local: set it to true or false)" || _e16+=" maybe->$(head -c 300 "$SB/e16.err")"
[[ "$(e16 unread)" == 1 ]] && has "$SB/e16.err" "NFTBan master switch is UNKNOWN ($SB/e16/conf.d/services.conf.local exists but could not be read" || _e16+=" unread->$(head -c 300 "$SB/e16.err")"
[[ "$(e16 readfail)" == 1 ]] && has "$SB/e16.err" "NFTBan master switch is UNKNOWN ($SB/e16/conf.d/services.conf.local exists but could not be read" || _e16+=" readfail(EIO)->$(head -c 300 "$SB/e16.err")"
_pre="$REPO_ROOT/packaging/deb/preinst"
_l_case=$(_k2line -x '    install|upgrade)' "$_pre")
_l_sw=$(_k2line -F 'if ! nftban_master_switch_preflight; then' "$_pre")
_l_fw=$(_k2line -F 'if ! nftban_forward_unmanaged_preflight; then' "$_pre")
[[ -n "$_l_case" && -n "$_l_sw" && -n "$_l_fw" && "$_l_case" -lt "$_l_sw" && "$_l_sw" -lt "$_l_fw" ]] || _e16+=" deb-preinst(case=${_l_case:-?} switch=${_l_sw:-none} forward=${_l_fw:-?})"
_l_sw=$(_k2line -x 'nftban_master_switch_preflight || exit 1' "$_spec")
_l_fw=$(_k2line -x 'nftban_forward_unmanaged_preflight || exit 1' "$_spec")
[[ -n "$_l_sw" && -n "$_l_fw" && "$_l_sw" -lt "$_l_fw" ]] || _e16+=" rpm-pre(switch=${_l_sw:-none} forward=${_l_fw:-?})"
for _f in "$_post" "$_spec"; do
    _l_cfg=$(_k2line -F "grep -qx 'INSTALL_STATE=FAILED_CONFIG_INVALID' /var/lib/nftban/state/install_state" "$_f")
    _l_rl=$(_k2line -F 'nftban firewall reload --quiet' "$_f")
    _l_ex=$(awk -v a="$(( ${_l_cfg:-0} + 1 ))" -v b="$(( ${_l_cfg:-0} + 4 ))" 'NR>=a && NR<=b && /^ *exit 1$/{n++} END{print n+0}' "$_f")
    [[ -n "$_l_cfg" && -n "$_l_rl" && "$_l_cfg" -lt "$_l_rl" && "${_l_ex:-0}" -ge 1 ]] || _e16+=" $(basename "$_f")(config-invalid=${_l_cfg:-none} exit1=${_l_ex:-0} reload=${_l_rl:-?})"
done
if [[ -z "$_e16" ]]; then ok "E16 package pre-install switch check: absent/on/off proceed, INVALID/UNKNOWN STOP naming the cause; called in DEB preinst + RPM %pre before the forward preflight; postinst/%post fail on FAILED_CONFIG_INVALID before any reload"
else ko "E16 package switch check:${_e16}"; fi
# E11/E12 (owner K2): an INVALID value refuses enable and disable before any change; status JSON
# reports master_enabled = null (never true/false).
fresh; printf '%s\n' "$UNITS_BASE" > "$SB/units"; : > "$SB/active"; mkdir -p "$SB/etc/conf.d"
printf 'NFTBAN_ENABLED=maybe\n' > "$SB/etc/conf.d/services.conf"; cp "$SB/etc/conf.d/services.conf" "$SB/svc.before"
rc=0; svc_root 'nftban_disable_all' || rc=$?
if [[ $rc -ne 0 ]] && has "$SB/svc.out" "master switch is INVALID" && ! grep -qE 'systemctl (stop|disable)' "$SB/calls.log" && cmp -s "$SB/etc/conf.d/services.conf" "$SB/svc.before" && [[ ! -e "$SB/etc/conf.d/services.conf.local" ]]; then
    ok "E11 disable with NFTBAN_ENABLED=maybe -> REFUSED, no unit touched, no setting written"
else ko "E11 disable with an invalid value (rc=$rc)"; fi
rc=0; svc_root 'nftban_enable_all' || rc=$?
if [[ $rc -ne 0 ]] && has "$SB/svc.out" "master switch is INVALID" && ! has "$SB/calls.log" "firewall rebuild"; then
    ok "E12 enable with NFTBAN_ENABLED=maybe -> REFUSED, nothing rebuilt"
else ko "E12 enable with an invalid value (rc=$rc)"; fi
rc=0; svc '_nftban_services_status_json' || rc=$?
if has "$SB/svc.out" '"master_enabled": null'; then ok "E13 status JSON with an invalid value -> master_enabled null (not true/false)"
else ko "E13 status JSON master_enabled for an invalid value"; fi

# E14 (audit K2-a, peer 2026-10-08): `nftban status` is a reader too. Every case of the shared
# table is driven through the REAL cmd_status.sh: the text "Master Control" line and the --json
# document (the whole document must parse; master_enabled true / false / null for on / off / invalid).
CMDSTATUS="$LIBDIR/cli/cmd_status.sh"
st_run(){  # <function> -> stdout of the real status function in the sandbox
    env -i PATH="$STUB:/usr/bin:/bin" SBX="$SB" HOME="$SB" \
        NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_DATA_DIR="$SB/data" NFTBAN_LIB_DIR="$LIBDIR" NFTBAN_RUN_DIR="$SB/run" NFTBAN_WRITERS_DIR="$SB/run" \
        NFTBAN_LOG_DIR="$SB/log" NFTBAN_CACHE_DIR="$SB/cache" \
        timeout 120 bash -c 'source "$1/lib/env.sh" >/dev/null 2>&1 || true; source "$2" >/dev/null 2>&1 || true
            source "$1/core/nftban_output.sh" >/dev/null 2>&1 || true; set +e +u +o pipefail; trap - ERR; "$3"' \
        _ "$LIBDIR" "$CMDSTATUS" "$1" 2>/dev/null
}
if ! command -v jq >/dev/null 2>&1; then
    absent "E14 status reader" "jq not installed on this host"
else
    _e14bad=""; _e14n=0
    while IFS=$'\t' read -r _k2in _k2want || [[ -n "${_k2in:-}" ]]; do
        [[ -z "$_k2in" || "$_k2in" == \#* ]] && continue
        [[ "$_k2in" == "<EMPTY>" ]] && _k2in=""
        _e14n=$((_e14n+1))
        fresh; mkdir -p "$SB/log" "$SB/cache"
        printf 'NFTBAN_ENABLED=%s\n' "$_k2in" > "$SB/etc/conf.d/services.conf"
        # INVALID must name the EXACT declared value (the empty one included) and the file.
        case "$_k2want" in on) _jw=true; _tw="ENABLED" ;; off) _jw=false; _tw="DISABLED (config)" ;;
            *) _jw=null; _tw="INVALID (NFTBAN_ENABLED=${_k2in} in $SB/etc/conf.d/services.conf: set it to true or false)" ;; esac
        st_run _status_section_firewall > "$SB/e14.txt" || true   # file, not a pipe (EPIPE gate)
        _txt=$(grep -m1 'Master Control' "$SB/e14.txt" || true)
        [[ "$_txt" == *"Master Control...... $_tw"* ]] || _e14bad+=" text[$_k2in]='${_txt##*......}'(want $_tw)"
        st_run output_json > "$SB/e14.json" || true
        jq -e --argjson w "$_jw" --arg t "$_tw" '.master_enabled == $w and (.master_switch | type == "string") and ($w != null or .master_switch == $t)' "$SB/e14.json" >/dev/null 2>&1 \
            || _e14bad+=" json[$_k2in]=$(jq -c '.master_enabled' "$SB/e14.json" 2>/dev/null || echo PARSE-ERROR)(want $_jw)"
    done < "$_k2tbl"
    if [[ $_e14n -ge 30 && -z "$_e14bad" ]]; then ok "E14 nftban status text + --json follow the shared table for all $_e14n cases (JSON parses; true/false/null)"
    else ko "E14 status reader diverges from the switch contract (cases=$_e14n):${_e14bad:0:1500}"; fi
    # E15 (K2-c, owner 2026-10-08): READ FAILURE through every shell reader. services.conf says
    # true, services.conf.local EXISTS but cannot be read (a directory) -> UNKNOWN everywhere:
    # state, rc 2, status text + --json (null, agreeing with the text), lifecycle facts, and
    # disable/enable REFUSED with nothing changed. Never "enabled".
    fresh; mkdir -p "$SB/log" "$SB/cache"; printf '%s\n' "$UNITS_BASE" > "$SB/units"
    printf 'NFTBAN_ENABLED=true\n' > "$SB/etc/conf.d/services.conf"; mkdir -p "$SB/etc/conf.d/services.conf.local"
    _e15=""
    rc=0; svc 'nftban_master_switch_state; nftban_master_switch_on; echo "rc=$?"' || rc=$?
    _l=""; IFS= read -r _l < "$SB/svc.out" || true   # no pipe (EPIPE gate)
    [[ "$_l" == "unknown"$'\t\t'"$SB/etc/conf.d/services.conf.local" ]] || _e15+=" state='$_l'"
    rc=0; svc 'nftban_master_switch_on || echo "rc=$?"' || rc=$?
    has "$SB/svc.out" "rc=2" || _e15+=" switch_on-rc-not-2"
    st_run _status_section_firewall > "$SB/e15.txt" || true
    _t=$(grep -m1 'Master Control' "$SB/e15.txt" || true)
    [[ "$_t" == *"Master Control...... UNKNOWN ($SB/etc/conf.d/services.conf.local exists but could not be read"* ]] || _e15+=" text='${_t##*......}'"
    st_run output_json > "$SB/e15.json" || true
    jq -e '.master_enabled == null and (.master_switch | startswith("UNKNOWN ("))' "$SB/e15.json" >/dev/null 2>&1 \
        || _e15+=" json=$(jq -c '[.master_enabled,.master_switch]' "$SB/e15.json" 2>/dev/null || echo PARSE-ERROR)"
    rc=0; svc '. "$NFTBAN_LIB_DIR/lib/lifecycle_facts.sh" >/dev/null 2>&1; nftban_lifecycle_collect >/dev/null 2>&1 || true; echo "LF_STORED=$LF_STORED"' || rc=$?
    has "$SB/svc.out" "LF_STORED=UNKNOWN (" || _e15+=" lifecycle='$(grep -m1 LF_STORED "$SB/svc.out")'"
    : > "$SB/calls.log"
    rc=0; svc_root 'nftban_disable_all' || rc=$?
    { [[ $rc -ne 0 ]] && has "$SB/svc.out" "master switch is UNKNOWN (" && ! grep -qE 'systemctl (stop|disable)' "$SB/calls.log"; } || _e15+=" disable(rc=$rc)"
    rc=0; svc_root 'nftban_enable_all' || rc=$?
    { [[ $rc -ne 0 ]] && has "$SB/svc.out" "master switch is UNKNOWN (" && ! has "$SB/calls.log" "firewall rebuild"; } || _e15+=" enable(rc=$rc)"
    [[ -d "$SB/etc/conf.d/services.conf.local" ]] || _e15+=" switch-file-replaced"
    # A REAL read failure of a regular file, for any user including root (owner 2026-10-08):
    # /proc/self/mem fails to read at offset 0 (EIO). The precondition is proven, not assumed.
    if ! cat /proc/self/mem >/dev/null 2>&1 && [[ -f /proc/self/mem ]]; then
        rm -rf "$SB/etc/conf.d/services.conf.local"; ln -s /proc/self/mem "$SB/etc/conf.d/services.conf.local"
        rc=0; svc 'nftban_master_switch_state' || rc=$?
        _l=""; IFS= read -r _l < "$SB/svc.out" || true
        [[ "$_l" == "unknown"$'\t\t'"$SB/etc/conf.d/services.conf.local" ]] || _e15+=" read-failure(EIO)='$_l'"
    else _e15+=" precondition:/proc/self/mem-readable(NOT_EXECUTED)"; fi
    if [[ -z "$_e15" ]]; then ok "E15 unreadable services.conf.local (a directory; and a regular file whose READ fails: /proc/self/mem, EIO) -> UNKNOWN in state, rc 2, status text = --json (null), lifecycle facts; disable/enable REFUSED, nothing changed"
    else ko "E15 read failure not UNKNOWN everywhere:${_e15}"; fi
fi

echo ""
echo "TOTAL: pass=$pass fail=$fail"
[[ $fail -eq 0 ]]
