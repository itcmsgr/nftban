#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - the package step reports the failure of its installer
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="package_reports_installer_failure_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="PACKAGE_TRANSACTION_SUCCEEDS_WHILE_INSTALLER_TERMINAL_FAILURE (owner 2026-12-24): dpkg and rpm reported success when the NFTBan installer had failed. Runs the real end of the DEB postinst and of the RPM post scriptlet for every installer result: 0, 1 and 14 end with 0, all others with 1, and the text names the recovery. Then the real 'nftban update' with a stub apt-get: a failure of the installer does not start apt-get two more times and ends with an honest result, a dependency failure is still repaired, and a package that dpkg calls half-configured still counts as installed."
# meta:inventory.files="packaging/deb/postinst,packaging/build_nftban.sh,cli/lib/nftban/cli/cmd_update_methods.sh,cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/cli/cmd_update_detection.sh"
# meta:inventory.binaries="bash,awk,sed,grep,mktemp"
# meta:inventory.env_vars="NFTBAN_TEST_REPO_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="package_reports_installer_failure_v1242_test"
# meta:ta.owner="core"
# meta:ta.module="update"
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
REPO="${NFTBAN_TEST_REPO_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; [[ -z "${2:-}" ]] || printf '%s\n' "$2" | sed 's/^/         | /'; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/state"
STATE="$T/state/install_state"

echo "=== the real end of the package scripts ==="
# DEB: everything after the last step (the immutable flags). RPM: everything after the last step of
# the post scriptlet, with the escaping of the spec heredoc removed.
{ printf '%s\n' 'set -Eeuo pipefail' 'log_info(){ echo "INFO $*"; }; log_warn(){ echo "WARN $*"; }; log_error(){ echo "ERROR $*"; }' 'case configure in' 'configure)'
  awk '/^ *nftban_immut_relock_owned \|/ {f=1; end=""; next} f {end=end $0 "\n"} END {printf "%s", end}' "$REPO/packaging/deb/postinst"; } > "$T/deb.sh"
awk '/^%preun$/ {exit} f {print} /^    unset _nftban_dsp_out _nftban_dsp_line$/ {f=1; getline}' "$REPO/packaging/build_nftban.sh" \
    | sed 's/\\\$/$/g; s/%%/%/g' > "$T/rpm.sh"
sed -i "s#/var/lib/nftban/state/install_state#$STATE#g" "$T/deb.sh" "$T/rpm.sh"
grep -q '^exit' "$T/deb.sh" && grep -q 'exit' "$T/rpm.sh" && ok "both script ends extracted" || no "script ends not extracted"

run_end(){ # family installer-exit recovery-class -> OUT, RC
    printf 'INSTALL_STATE=X\nRECOVERY_CLASS=%s\n' "$3" > "$STATE"
    RC=0
    if [[ $1 == deb ]]; then OUT=$(INSTALLER_EXIT="$2" bash "$T/deb.sh" 2>&1) || RC=$?
    else OUT=$(INSTALLER_EXIT="$2" sh "$T/rpm.sh" 2>&1) || RC=$?; fi
}
for fam in deb rpm; do
    for n in 0 1 14; do
        run_end "$fam" "$n" NONE
        [[ $RC -eq 0 && -z "$OUT" ]] && ok "$fam: installer exit $n, the package step succeeds" || no "$fam: installer exit $n" "rc=$RC $OUT"
    done
    run_end "$fam" 0 $'NONE\nAUTHORITY=ABORT'
    [[ $RC -eq 0 && "$OUT" == *"installed, but NOT ACTIVE"*"nftban health conflicts"* && "$OUT" != *FAILED* && "$OUT" != *--repair* ]] \
        && ok "$fam: installed beside another firewall: the package step succeeds, its last line says NOT ACTIVE" || no "$fam: inactive installation" "rc=$RC $OUT"
    for row in "2 REPAIR" "2 RETRY_FULL_TRANSACTION" "3 REPAIR" "4 NONE" "75 NONE" "127 NONE"; do
        read -r n class <<< "$row"
        run_end "$fam" "$n" "$class"
        [[ $RC -eq 1 && "$OUT" == *"PACKAGE STEP FAILED"*"exit $n"* && "$OUT" == *"To recover"* ]] \
            && ok "$fam: installer exit $n ($class), the package step fails and names the recovery" || no "$fam: installer exit $n ($class)" "rc=$RC $OUT"
        case "$fam $n $class" in
            "deb 3 "*)  want="/usr/lib/nftban/bin/nftban-installer --repair"; also="dpkg --configure -a" ;;
            "rpm 3 "*)  want="/usr/lib/nftban/bin/nftban-installer --repair"; also="" ;;
            "deb 2 REPAIR") want="nftban-installer --repair"; also="dpkg --configure -a" ;;
            "rpm 2 REPAIR"|"rpm 75 "*) want="nftban-installer --repair"; also="" ;;
            "deb 127 "*) want="dpkg -i <the nftban .deb file>"; also="" ;;
            "rpm "*)    want="dnf reinstall"; also="" ;;
            *)          want="dpkg --configure -a"; also="" ;;
        esac
        [[ "$OUT" == *"$want"* && "$OUT" == *"$also"* ]] && ok "$fam: exit $n ($class) names: $want" || no "$fam: exit $n ($class) recovery text" "$OUT"
        [[ "$class" != RETRY_FULL_TRANSACTION || "$OUT" != *"--repair"* ]] && : || no "$fam: --repair named for a state that refuses it" "$OUT"
    done
done
for f in packaging/deb/postinst packaging/build_nftban.sh; do
    grep -qE 'report(s)? the package files only' "$REPO/$f" && no "$f still says that the package manager reports the files only" || ok "$f: the old 'files only' sentence is gone"
done
[[ $(grep -c '^ *INSTALLER_EXIT=127$' "$REPO/packaging/deb/postinst") -eq 1 && $(grep -c '^ *INSTALLER_EXIT=127$' "$REPO/packaging/build_nftban.sh") -eq 1 ]] \
    && ok "a missing installer binary counts as a failure in both scripts" || no "missing installer binary is not a failure"

# A fresh install that finds a filled foreign 'inet filter' table does not activate NFTBan. The real
# branch of both scripts, with the classifier answer given.
awk '/^ *case "\$_ifverdict" in$/ {f=1} f {print} f && /^ *esac$/ {exit}' "$REPO/packaging/deb/postinst" > "$T/deb_if"
awk '/^case "\\\$_ifverdict" in$/ {f=1} f {print} f && /^esac$/ {exit}' "$REPO/packaging/build_nftban.sh" | sed "s/\\\\\\$/$/g; s/%%/%/g; s#/usr/lib/nftban/lib/nftban_immutable_owned.sh#$T/owned.sh#" > "$T/rpm_if"
export T
for fam in deb rpm; do
    if [[ $fam == deb ]]; then fresh=(configure ""); upgrade=(configure 1.241.1); else fresh=(1); upgrade=(2); fi
    for mode in fresh upgrade "fresh beside another firewall" "fresh, check not possible"; do
        [[ "$fam:$mode" != "deb:fresh, check not possible" ]] || continue   # the check is part of the DEB script itself
        a=("${fresh[@]}"); want=1; other=""
        case "$mode" in upgrade) a=("${upgrade[@]}"); want=0 ;; fresh?*) want=0; other="ufw|running|ufw.service" ;; esac
        case "$mode" in *"not possible") want=0 ;; esac
        printf 'nftban_exclusive_firewall_conflicts(){ [ -z "%s" ] || echo "%s"; }\n' "$other" "$other" > "$T/owned.sh"
        [[ "$mode" != *"not possible" ]] || rm -f "$T/owned.sh"
        RC=0; OUT=$(sh -c '[ ! -e "$T/owned.sh" ] || . "$T/owned.sh"; log_warn(){ echo "$*"; }; log_error(){ echo "$*"; }; _ifverdict=POPULATED; blk=$1; shift; eval "$blk"; exit 0' _ "$(cat "$T/${fam}_if")" "${a[@]}" 2>&1) || RC=$?
        [[ $RC -eq $want && "$OUT" == *"inet filter"* ]] && ok "$fam: foreign inet filter table, $mode: exit $want and the reason is printed" || no "$fam: foreign inet filter table, $mode: want exit $want" "rc=$RC $OUT"
    done
done

echo "=== nftban update (DEB) ==="
cat > "$T/run.sh" <<'EOF'
export NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" NFTBAN_DATA_DIR="$T" NFTBAN_LOG_DIR="$T/log" \
       NFTBAN_RUN_DIR="$T/run" NFTBAN_CONFIG_DIR="$T/etc" NFTBAN_CACHE_DIR="$T/cache"
mkdir -p "$NFTBAN_LOG_DIR" "$NFTBAN_RUN_DIR" "$NFTBAN_CONFIG_DIR" "$NFTBAN_CACHE_DIR"
nftban_mktemp_dir(){ mktemp -d "$T/dl.XXXXXX"; }
source "$NFTBAN_LIB_DIR/cli/cmd_update.sh" || exit 90
_update_log(){ printf '[%s] %s\n' "$1" "${*:2}"; }
_detect_install_type(){ echo deb; }
_detect_system_pkg_manager(){ echo deb; }
_get_current_version(){ if [[ -s "$T/apt" ]]; then echo 1.242.0; else echo 1.241.1; fi; }
_get_distro_package_name(){ echo nftban-test-amd64.deb; }
_get_package_url(){ echo https://example.invalid/p.deb; }
_download_package(){ echo package > "$2"; }
_validate_package_for_system(){ return 0; }
_update_same_version_installed(){ return 1; }
_remove_immutable_flags(){ return 0; }
_restore_owned_immutable_flags(){ return 0; }
_update_fs_restriction_preflight(){ return 0; }
_create_backup(){ return 0; }
_update_inhibit_cadence_timers(){ return 0; }
_update_restore_cadence_timers(){ return 0; }
_update_verify_watchdog(){ echo "REACHED THE STEPS AFTER THE INSTALL"; exit 0; }
_forensic_begin(){ :; }; _forensic_event(){ :; }; _forensic_snapshot(){ :; }
_forensic_end(){ :; }; _forensic_installer_slice(){ :; }
_update_write_history(){ local IFS=' '; printf '%s\n' "$*" >> "$T/history"; }
eval "$ACTION"
EOF
export REPO T PATH="$T/bin:$PATH"
cat > "$T/bin/apt-get" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$T/apt"
n=$(wc -l < "$T/apt")
[[ -z "${TOKEN:-}" || $n -lt ${TOKEN_FROM:-1} ]] || echo "NFTBAN_PACKAGE_INSTALLER_EXIT=$TOKEN"
(( n > ${APT_FAILS:-0} )) || { echo "E: Sub-process /usr/bin/dpkg returned an error code (1)"; exit 100; }
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/dpkg-deb"
chmod 0755 "$T/bin/"*

upd(){ # token fails force -> OUT, RC, CALLS
    rm -f "$T/apt" "$T/history" "$T/state/update_failed"; RC=0
    printf 'INSTALL_STATE=FAILED_AUTHORITY_ABORT\nFAILURE_REASON=other firewall active\nRECOVERY_CLASS=REPAIR\n' > "$STATE"
    OUT=$(TOKEN="$1" APT_FAILS="$2" ACTION="_NFTBAN_UPDATE_FORCE=$3; _fix_broken_dpkg(){ return 0; }; _cmd_update_main_locked github 1.242.0" bash "$T/run.sh" 2>&1) || RC=$?
    CALLS=$(wc -l < "$T/apt" 2>/dev/null || echo 0)
}
for row in "3 9 0" "2 9 0" "75 9 0" "3 9 1"; do
    read -r tok fails force <<< "$row"
    upd "$tok" "$fails" "$force"
    [[ $CALLS -eq 1 ]] && ok "installer exit $tok (force=$force): apt-get runs once" || no "installer exit $tok (force=$force): apt-get ran $CALLS times" "$(cat "$T/apt")"
    [[ $RC -eq 2 && "$OUT" == *"Update did NOT complete"*"v1.242.0 are installed"* && "$OUT" == *"dpkg --configure -a"* && "$OUT" != *"installed successfully"* && "$OUT" != *"REACHED THE STEPS"* ]] \
        && ok "installer exit $tok (force=$force): the result says what happened and what to do" || no "installer exit $tok (force=$force): result" "rc=$RC $OUT"
    [[ "$(cat "$T/history" 2>/dev/null)" == "1.241.1 1.242.0 install_fail deb "* && -s "$T/state/update_failed" ]] \
        && ok "installer exit $tok (force=$force): recorded as a failed update to 1.242.0" || no "installer exit $tok (force=$force): record" "$(cat "$T/history" 2>/dev/null)"
done
for tok in "" 0 1 14; do
    upd "$tok" 1 0
    [[ $CALLS -eq 3 && "$OUT" == *"fix dependencies"* && "$OUT" == *"REACHED THE STEPS"* ]] && ok "apt failure, installer result '${tok:-none}': the dependency repair and the second try still run" \
        || no "apt failure, installer result '${tok:-none}'" "calls=$CALLS $OUT"
done
# The first try fails before the package step (a missing dependency); the repair then runs the
# installer and it fails: no third call.
export TOKEN_FROM=2; upd 3 9 0; unset TOKEN_FROM
[[ $CALLS -eq 2 && $RC -eq 2 && "$OUT" == *"Update did NOT complete"* ]] && ok "installer fails in the dependency repair: no further try" || no "installer fails in the dependency repair" "calls=$CALLS rc=$RC $OUT"
# --reinstall is not possible for a waiting package (apt: Internal Error, No file name for ...).
printf '%s\n' '#!/bin/sh' 'case "$3" in *Abbrev*) printf "%s" "$ST" ;; *) printf 1.242.0 ;; esac' > "$T/bin/dpkg-query"
printf '%s\n' '#!/bin/sh' 'case "$3" in Version) echo 1.242.0 ;; *) echo nftban-core ;; esac' > "$T/bin/dpkg-deb"
chmod 0755 "$T/bin/dpkg-query" "$T/bin/dpkg-deb"
for row in "ii 0" "iF 1" "iU 1"; do
    read -r ST want <<< "$row"; export ST; rc=0
    PATH="$T/bin:$PATH" bash -c 'eval "$(awk "/^_update_same_version_installed\\(\\)/{f=1} f{print} f&&/^}/{exit}" "$REPO/cli/lib/nftban/cli/cmd_update_methods.sh")"; _update_same_version_installed x deb' || rc=1
    [[ $rc -eq $want ]] && ok "dpkg status $ST: reinstall option used = $((1-want))" || no "dpkg status $ST: reinstall option" "rc=$rc want=$want"
done

echo "=== the container verdict accepts exactly the expected failure ==="
V="$REPO/scripts/ci/container-install-verdict.sh"
mkdir -p "$T/vbin"
printf '%s\n' '#!/bin/sh' 'case "$*" in *Abbrev*) printf "%b" "$V_ALL" ;; *) printf "%s" "$V_PKG" ;; esac' > "$T/vbin/dpkg-query"
printf '%s\n' '#!/bin/sh' 'echo nftban-core-1.242.0-1; exit "${V_RPM:-0}"' > "$T/vbin/rpm"
chmod 755 "$T/vbin/dpkg-query" "$T/vbin/rpm"
printf '%s\n' 'NFTBAN_PACKAGE_INSTALLER_EXIT=2' 'PACKAGE STEP FAILED: the NFTBan installer ended with exit 2, so' > "$T/v_deb"
{ cat "$T/v_deb"; echo 'warning: %post(nftban-core-1.242.0-1.x86_64) scriptlet failed, exit status 1'; } > "$T/v_rpm"
sed 's/EXIT=2/EXIT=3/' "$T/v_deb" > "$T/v_exit3"
grep -v 'PACKAGE STEP' "$T/v_deb" > "$T/v_silent"
echo 'INSTALL_STATE=FAILED_SSH_UNKNOWN' > "$T/s_ssh"; echo 'INSTALL_STATE=FAILED_REBUILD' > "$T/s_rebuild"; echo 'INSTALL_STATE=COMMITTED' > "$T/s_ok"
verdict() { # want label state V_PKG V_ALL args...
    local want=$1 label=$2 st=$3 p=$4 all=$5 rc=0; shift 5
    NFTBAN_VERDICT_STATE_FILE="$T/$st" V_PKG="$p" V_ALL="$all" V_RPM="${V_RPM:-0}" PATH="$T/vbin:$PATH" bash "$V" "$@" > "$T/v_out" 2>&1 || rc=$?
    [[ $rc -eq $want ]] && ok "verdict: $label" || no "verdict: $label" "rc=$rc want=$want $(cat "$T/v_out")"
}
hconf='install ok half-configured'; one='iF  nftban-core\nii  nftables\n'
verdict 0 "deb, the expected failure"           s_ssh "$hconf" "$one" deb 100 "$T/v_deb"
verdict 1 "deb, apt returned 0"                 s_ssh "$hconf" "$one" deb 0 "$T/v_deb"
verdict 1 "deb, package configured"             s_ssh "install ok installed" "$one" deb 100 "$T/v_deb"
verdict 1 "deb, a second unfinished package"    s_ssh "$hconf" "${one}iU  nftables\n" deb 100 "$T/v_deb"
verdict 1 "deb, installer exit 3"               s_ssh "$hconf" "$one" deb 100 "$T/v_exit3"
verdict 1 "deb, failure not named"              s_ssh "$hconf" "$one" deb 100 "$T/v_silent"
verdict 1 "deb, failed rebuild"                 s_rebuild "$hconf" "$one" deb 100 "$T/v_deb"
verdict 1 "deb, a success"                      s_ok "$hconf" "$one" deb 100 "$T/v_deb"
verdict 1 "deb, no output file"                 s_ssh "$hconf" "$one" deb 100 "$T/absent"
verdict 0 "rpm, the expected failure"           s_ssh "" "" rpm 0 "$T/v_rpm"
verdict 1 "rpm, scriptlet failure not reported" s_ssh "" "" rpm 0 "$T/v_deb"
V_RPM=1 verdict 1 "rpm, package not installed"  s_ssh "" "" rpm 0 "$T/v_rpm"
verdict 1 "unknown family"                      s_ssh "" "" apk 0 "$T/v_rpm"
n=$(grep -c 'bash /scripts/ci/container-install-verdict.sh' "$REPO/.github/workflows/build-packages.yml" || true)
[[ $n -eq 5 ]] && ok "build-packages.yml uses the verdict for each install step" || no "build-packages.yml uses the verdict $n times, want 5"

echo "=== a half-configured package is an installed package ==="
cat > "$T/bin/dpkg" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == -l && "$2" == nftban-core ]] || exit 1
printf 'Desired=Unknown/Install/Remove/Purge/Hold\n%s  nftban-core  1.242.0  amd64  NFTBan\n' "$DPKG_ST"
EOF
chmod 0755 "$T/bin/dpkg"
for row in "ii 0" "iF 0" "iU 0" "iW 0" "rc 1" "un 1" "iH 1"; do
    read -r st want <<< "$row"
    rc=0; DPKG_ST="$st" NFTBAN_LIB_DIR="$REPO/cli/lib/nftban" bash -c 'source "$NFTBAN_LIB_DIR/cli/cmd_update_detection.sh" >/dev/null 2>&1; _probe_dpkg_owns_nftban' || rc=1
    [[ $rc -eq $want ]] && ok "dpkg status $st: owned=$((1-want))" || no "dpkg status $st: owned=$((1-rc)), want $((1-want))"
done

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
