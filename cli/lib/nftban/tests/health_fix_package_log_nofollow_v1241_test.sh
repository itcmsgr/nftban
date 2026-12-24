#!/usr/bin/env bash
# =============================================================================
# NFTBan - health fix files and package log lines stay in their directory (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_fix_package_log_nofollow_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="FS-NOFOLLOW-001 (D13/D14). The REAL code is cut from core/nftban_health_fixes.sh, packaging/deb/postinst and packaging/build_nftban.sh (NFTBAN_TEST_SUBJECT_ROOT can name another tree for the BEFORE run) and runs on temp directories. C: system.conf is written with the same content and mode 0644, a second run changes nothing, a link at the name is refused and its target unchanged, no temp file is left. R (root only, else SKIP): the file is written by the account that owns the directory, also over an older root-owned file; without the right to switch account it is a warning (rc 3) and nothing is written. S (S1-S5 need root or an unprivileged user namespace, else SKIP; S0 is static): the permissions step without the permissions module leaves the Suricata directory and files as they are, names them and returns 1. A: the same two targets in helpers/autoheal.sh (A7-A8 root only, else SKIP). L: the four installer.log lines of the package scripts append to an ordinary file, refuse a link, do not wait on a FIFO and never fail. Temp dirs only; no unit, firewall or network."
# meta:input="cli/lib/nftban/core/nftban_health_fixes.sh, cli/lib/nftban/helpers/autoheal.sh, packaging/deb/postinst, packaging/build_nftban.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,sed,mktemp,mkfifo,stat,timeout,dd,ln"
# meta:inventory.files="cli/lib/nftban/core/nftban_health_fixes.sh,cli/lib/nftban/helpers/autoheal.sh,packaging/deb/postinst,packaging/build_nftban.sh"
# meta:inventory.binaries="bash,awk,sed,mktemp,mkfifo,stat,timeout,dd,ln"
# meta:inventory.env_vars="NFTBAN_TEST_SUBJECT_ROOT,NFTBAN_LIB_DIR,NFTBAN_DATA_DIR,NFTBAN_LOG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_fix_package_log_nofollow_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="health-fix"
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
ROOT="${NFTBAN_TEST_SUBJECT_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
HF="$ROOT/cli/lib/nftban/core/nftban_health_fixes.sh"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }
cut_fn() { awk -v n="$1" 'index($0, n "() {")==1 {p=1} p {print} p && /^}/ {exit}' "$2"; }  # name file
T=$(mktemp -d) || exit 1
trap 'rm -rf "${T:?}"' EXIT
chmod 0755 "$T"; mkdir -p "$T/lib/core"   # no logrotate template: nothing is written under /etc

# the logrotate half of this function is not under test and writes under /etc
cut_fn nftban_health_fix_system_config "$HF" | awk '/# Fix logrotate configuration/ {print "    return \"$not_done\"\n}"; skip=1} !skip {print}' > "$T/sysconf.sh"
cut_fn nftban_health_fix_permissions "$HF" > "$T/perms.sh"
for f in sysconf perms; do
    [[ -s "$T/$f.sh" ]] || { echo "PRECONDITION_MISSING: function for $f not found in $HF" >&2; exit 1; }
done

# --- C / R: system.conf --------------------------------------------------------
sysconf() { # data dir [PATH prefix]: the real step, fixed ids
    PATH="${2:+$2:}$PATH" NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTBAN_DATA_DIR="$1" bash -c '
        id() { echo 990; }; getent() { echo "nftban-auditor:x:991:"; }
        source "$1"
        nftban_health_fix_system_config; echo "RC=$?"' _ "$T/sysconf.sh" 2>&1
}
D="$T/c1"; mkdir -p "$D/config"; f="$D/config/system.conf"
o=$(sysconf "$D")
if grep -qx 'RC=0' <<<"$o" && grep -q "Updated $f" <<<"$o" && [[ "$(stat -c '%a %h' "$f")" == "644 1" ]] \
    && grep -qx 'NFTBAN_UID=990' "$f" && grep -qx 'NFTBAN_AUDITORS_GID=991' "$f" && [[ $(wc -l < "$f") -eq 26 ]]; then
    ok "C1 a missing file is written: content, mode 0644, rc 0"
else no "C1 $o $(stat -c '%a %h' "$f" 2>&1) lines $(wc -l < "$f")"; fi
[[ "$(ls -A "$D/config")" == system.conf ]] && ok "C2 no temp file is left" || no "C2 $(ls -A "$D/config")"
i=$(stat -c '%i %Y' "$f"); o=$(sysconf "$D")
[[ "$o" == *"up to date"* && "$(stat -c '%i %Y' "$f")" == "$i" ]] && ok "C3 a second run changes nothing" || no "C3 $o"
sed -i 's/^NFTBAN_UID=.*/NFTBAN_UID=1/' "$f"; o=$(sysconf "$D")
grep -qx 'NFTBAN_UID=990' "$f" && [[ "$(stat -c %a "$f")" == 644 ]] && ok "C4 an outdated file is replaced" || no "C4 $o"
D="$T/c5"; mkdir -p "$D/config"; f="$D/config/system.conf"
echo original > "$T/victim"; chmod 0600 "$T/victim"; ln -s "$T/victim" "$f"
o=$(sysconf "$D")
[[ "$(cat "$T/victim") $(stat -c %a "$T/victim")" == "original 600" && -L "$f" ]] \
    && ok "C5 a link: its target is unchanged (content and mode), the link is left" || no "C5 target: $(stat -c %a "$T/victim") $(head -c 60 "$T/victim")"
grep -qx 'RC=1' <<<"$o" && grep -q "$f is a link" <<<"$o" && ! grep -q 'Updated' <<<"$o" \
    && ok "C6 the link is reported, rc 1" || no "C6 $(tail -n 3 <<<"$o")"

if [[ $EUID -eq 0 ]] && runuser -u daemon -- true 2>/dev/null; then
    D="$T/r1"; mkdir -p "$D/config"; f="$D/config/system.conf"; echo 'NFTBAN_UID="1"' > "$f"; chown daemon:daemon "$D/config"
    o=$(sysconf "$D")
    [[ "$(stat -c '%U:%G %a' "$f")" == "daemon:daemon 644" ]] && grep -qx 'NFTBAN_UID=990' "$f" && grep -qx 'RC=0' <<<"$o" \
        && ok "R1 written by the account that owns the directory, over a root-owned file" || no "R1 $(stat -c '%U:%G %a' "$f") $o"
    mkdir -p "$T/norun"; printf '#!/bin/sh\nexit 1\n' > "$T/norun/runuser"; chmod +x "$T/norun/runuser"
    rm -f "$f"; o=$(sysconf "$D" "$T/norun")
    [[ ! -e "$f" ]] && grep -qx 'RC=3' <<<"$o" && grep -q 'Not written' <<<"$o" \
        && ok "R2 no right to switch account: named, nothing written, rc 3" || no "R2 $o"
    D="$T/r3"; mkdir -p "$D/config"; f="$D/config/system.conf"; o=$(sysconf "$D")
    [[ "$(stat -c '%U:%G %a' "$f")" == "root:root 644" ]] && ok "R3 a root-owned directory: root:root 0644 as before" || no "R3 $o"
else
    echo "  [SKIP] R1-R3 need root and runuser"
fi

# --- S: permissions step without the permissions module --------------------------
grep -nE '^[^#]*(touch|mkdir|chown|chmod|setfacl)[^#]*(suricata|eve_file)' "$T/perms.sh" > "$T/s0" \
    && no "S0 the step changes Suricata paths by name: $(wc -l < "$T/s0") line(s)" || ok "S0 the step has no command that changes a Suricata path by name"
# The function needs EUID 0. A user runs it as root of a private user namespace, root in a private
# mount namespace with an empty /run and /var/cache: the host's own directories stay out of reach.
NS=()
if [[ $EUID -ne 0 ]]; then
    if unshare -r true 2>/dev/null; then NS=(unshare -r); fi
elif unshare -m true 2>/dev/null; then
    # shellcheck disable=SC2016  # expanded by the inner shell
    NS=(unshare -m sh -c 'mount -t tmpfs none /run && mount -t tmpfs none /var/cache && exec "$@"' _)
fi
if [[ ${#NS[@]} -gt 0 ]]; then
    perms_fallback() { # log dir
        NFTBAN_LIB_DIR="$T/lib" NFTBAN_CONFIG_DIR="$T/none" NFTBAN_LOG_DIR="$1" "${NS[@]}" bash -c '
            nftban_health_fix_auditor_acls() { :; }; _nftban_hf_usr_check() { return 0; }
            _nftban_hf_reinstall_cmd() { echo "reinstall nftban-core"; }; nftban_fhs_load_spec() { :; }
            systemd-tmpfiles() { :; }; id() { return 1; }
            declare -A NFTBAN_FHS_DIRECTORIES=(["$NFTBAN_LOG_DIR/suricata"]="2770|suricata|nftban|x" ["$NFTBAN_LOG_DIR/other"]="0750|root|root|x")
            source "$1"; nftban_health_fix_permissions; echo "RC=$?"' _ "$T/perms.sh" 2>&1
    }
    L="$T/s1"; mkdir -p "$L/suricata" "$L/other"; chmod 0700 "$L/other"
    echo original > "$T/v1"; chmod 0600 "$T/v1"; ln -s "$T/v1" "$L/suricata/eve-alerts.json"
    o=$(perms_fallback "$L")
    [[ "$(cat "$T/v1") $(stat -c %a "$T/v1")" == "original 600" ]] && ok "S1 a link at eve-alerts.json: its target is unchanged" || no "S1 mode $(stat -c %a "$T/v1")"
    grep -q "Not checked: $L/suricata" <<<"$o" && grep -qx 'RC=1' <<<"$o" && ok "S2 the directory is named, rc 1" || no "S2 $(tail -n 3 <<<"$o")"
    [[ "$(stat -c %a "$L/other")" == 750 ]] && ok "S3 the other directories are corrected as before" || no "S3 $(stat -c %a "$L/other")"
    L="$T/s4"; mkdir -p "$L" "$T/v4"; chmod 0700 "$T/v4"; ln -s "$T/v4" "$L/suricata"
    o=$(perms_fallback "$L")
    [[ "$(stat -c %a "$T/v4")" == 700 && -z "$(ls -A "$T/v4")" ]] && ok "S4 a link at the directory: its target is unchanged" || no "S4 mode $(stat -c %a "$T/v4"), content [$(ls -A "$T/v4")]"
    mkdir -p "$T/s5"; o=$(perms_fallback "$T/s5")
    ! grep -q 'Not checked' <<<"$o" && grep -qx 'RC=0' <<<"$o" && ok "S5 no Suricata directory: nothing reported, rc 0" || no "S5 $(tail -n 3 <<<"$o")"
else
    echo "  [SKIP] S1-S5 need root or an unprivileged user namespace"
fi

# --- A: maintenance autoheal, the same two targets ---------------------------------
AH="$ROOT/cli/lib/nftban/helpers/autoheal.sh"
cut_fn _ah_as_dir_owner "$AH" > "$T/ah-fn.sh"
awk '/^log_info "Checking system.conf/ {p=1} /^# v1.235 .owner 2026-10-10/ {p=0} p {print}' "$AH" > "$T/ah-conf.sh"
awk '/^    EVE_LOG=/ {p=1} p && /^else/ {p=0} p {print}' "$AH" > "$T/ah-eve.sh"
heal() { # part data-dir eve-file [PATH prefix]: the real lines under the options of autoheal.sh
    PATH="${4:+$4:}$PATH" NFTBAN_DATA_DIR="$2" NFTBAN_SURICATA_EVE_LOG="$3" bash -c 'set -Eeuo pipefail; IFS=$'"'\\n\\t'"'
        id() { [ "${1:-}" = suricata ] && return 1; echo 990; }; getent() { echo "$2:x:991:"; }
        log_info() { echo "INFO $*"; }; log_warn() { echo "WARN $*"; }
        source "$1/ah-fn.sh"; source "$1/ah-$2.sh"; echo CONTINUED' _ "$T" "$1" 2>&1
}
if [[ ! -s "$T/ah-conf.sh" || ! -s "$T/ah-eve.sh" ]]; then no "A autoheal blocks not found"; fi
D="$T/a1"; mkdir -p "$D/config" "$D/suricata"; chmod 2770 "$D/suricata"; f="$D/config/system.conf"; e="$D/suricata/eve-alerts.json"
o=$(heal conf "$D" "$e")
[[ "$(stat -c %a "$f")" == 644 && $(grep -c '^NFTBAN_' "$f") -eq 3 && "$(ls -A "$D/config")" == system.conf && "$o" == *"Created $f"*CONTINUED* ]] \
    && ok "A1 autoheal: a missing system.conf is written, no temp file is left" || no "A1 $o"
o=$(heal eve "$D" "$e")
[[ -f "$e" && ! -s "$e" && "$(stat -c %a "$e")" == 640 && "$o" == *"Created "*CONTINUED* ]] && ok "A2 autoheal: a missing eve-alerts.json is created, 0640" || no "A2 $o"
echo keep > "$e"; o=$(heal eve "$D" "$e"); [[ "$(cat "$e")" == keep && "$o" != *Created* ]] && ok "A3 autoheal: an existing eve-alerts.json is left as it is" || no "A3 $o"
D="$T/a4"; mkdir -p "$D/config" "$D/suricata"; f="$D/config/system.conf"; e="$D/suricata/eve-alerts.json"
ln -s "$D/t-conf" "$f"; ln -s "$D/t-eve" "$e"
o=$(heal conf "$D" "$e"); [[ ! -e "$D/t-conf" && -L "$f" && "$o" == *"WARN "*"$f"*CONTINUED* ]] && ok "A4 autoheal: a link at system.conf is refused and named, target not created" || no "A4 $o"
o=$(heal eve "$D" "$e"); [[ ! -e "$D/t-eve" && -L "$e" && "$o" == *"WARN "*"$e"*CONTINUED* ]] && ok "A5 autoheal: a link at eve-alerts.json is refused and named, target not created" || no "A5 $o"
o=$(heal eve "$D" "$D/none/eve-alerts.json"); [[ ! -e "$D/none" && "$o" == *WARN*CONTINUED* ]] && ok "A6 autoheal: a missing directory is named, the pass continues" || no "A6 $o"
if [[ $EUID -eq 0 ]] && runuser -u daemon -- true 2>/dev/null; then
    D="$T/a7"; mkdir -p "$D/config" "$D/suricata" "$T/norun"; f="$D/config/system.conf"; e="$D/suricata/eve-alerts.json"
    chown daemon:daemon "$D/config"; chown daemon:mail "$D/suricata"; chmod 2770 "$D/suricata"
    printf '#!/bin/sh\nexit 1\n' > "$T/norun/runuser"; chmod +x "$T/norun/runuser"
    o=$(heal conf "$D" "$e" "$T/norun"; heal eve "$D" "$e" "$T/norun")
    [[ ! -e "$f" && ! -e "$e" && $(grep -c 'WARN .*may not switch account' <<<"$o") -eq 2 && $(grep -c '^CONTINUED' <<<"$o") -eq 2 ]] \
        && ok "A7 autoheal: no right to switch account: two warnings, nothing written, the pass continues" || no "A7 $o"
    o=$(heal conf "$D" "$e"; heal eve "$D" "$e")
    [[ "$(stat -c '%U:%G %a' "$f") $(stat -c '%U:%G %a' "$e")" == "daemon:daemon 644 daemon:mail 640" ]] \
        && ok "A8 autoheal: both files are written by the owner of their directory" || no "A8 $(stat -c '%U:%G %a' "$f" "$e") $o"
else
    echo "  [SKIP] A7-A8 need root and runuser"
fi

# --- L: installer.log lines of the package scripts --------------------------------
unspec() { sed -e 's/\\\$/$/g' -e 's/\\\\/\\/g' -e 's/%%/%/g'; }   # RPM spec text -> shell
gen() { # file: the last part of the log-retention function (generation and fallback failed)
    awk '/# Generation AND fallback both failed/ {p=1} p && /^[[:space:]]*return 0/ {exit} p {print}' "$1"; }
reload() { # file: the lines that log the reload result
    awk '/_nftban_rl_err=/ {p=1; next} p && /_nftban_rl_rc" -ne 0/ {exit} p {print}' "$1"; }
gen "$ROOT/packaging/deb/postinst" > "$T/deb-gen.raw";       reload "$ROOT/packaging/deb/postinst" > "$T/deb-reload.raw"
gen "$ROOT/packaging/build_nftban.sh" | unspec > "$T/rpm-gen.raw"; reload "$ROOT/packaging/build_nftban.sh" | unspec > "$T/rpm-reload.raw"
line() { # fragment log
    sed "s|/var/log/nftban/installer.log|$2|g" "$T/$1.raw" > "$T/$1.sh"
    timeout 10 bash -c 'set -Eeuo pipefail; systemctl() { echo inactive; }
        active=A tmpl=B core=C _lr_active=A _lr_tmpl=B _lr_core=C _nftban_rl_rc=3 _nftban_rl_err="reload error text"
        source "$1"; echo CONTINUED' _ "$T/$1.sh" 2>&1
}
for k in deb-gen rpm-gen deb-reload rpm-reload; do
    [[ -s "$T/$k.raw" ]] && grep -q 'installer.log' "$T/$k.raw" || { no "$k: lines not found"; continue; }
    want='rc=3'; [[ "$k" == *gen ]] && want='LOG_RETENTION_POLICY_UNAVAILABLE'
    d="$T/l-$k"; mkdir -p "$d"; echo first > "$d/log"; chmod 0640 "$d/log"
    o=$(line "$k" "$d/log")
    [[ "$(head -n 1 "$d/log")" == first && $(grep -c "$want" "$d/log") -eq 1 && "$(stat -c %a "$d/log")" == 640 && "$o" == *CONTINUED* ]] \
        && ok "$k: appended once to the ordinary log, mode kept" || no "$k: log [$(cat "$d/log")] out [$o]"
    if [[ "$k" == *gen ]]; then
        [[ $(grep -c "$want" <<<"$o") -eq 1 && "$o" == *"remediation "* ]] && ok "$k: the text is still printed once" || no "$k: printed [$o]"
    fi
    echo original > "$d/target"; ln -s "$d/target" "$d/link"; o=$(line "$k" "$d/link")
    [[ "$(cat "$d/target")" == original && "$o" == *CONTINUED* ]] && ok "$k: a link is refused, target unchanged, script continues" || no "$k: target [$(head -c 80 "$d/target")]"
    mkfifo "$d/fifo"; o=$(line "$k" "$d/fifo")
    [[ "$o" == *CONTINUED* ]] && ok "$k: a FIFO does not hold the script" || no "$k: FIFO: script did not continue"
    o=$(line "$k" "$d/none/log"); [[ "$o" == *CONTINUED* ]] && ok "$k: a missing log directory does not fail the script" || no "$k: missing dir [$o]"
done

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
