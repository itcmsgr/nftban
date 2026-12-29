#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 autoheal pass: no duplicate repair, no ctime churn, conditional reload
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="autoheal_idempotent_pass_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="PERF-AUTOHEAL-UNCONDITIONAL-CHMOD-DAEMON-RELOAD-DUPLICATE-HEALTH-EVERY-PASS. Runs the REAL helpers/autoheal.sh (its own set -Eeuo pipefail / IFS, as cron/maintenance.sh executes it) and, through it, the REAL nftban dispatcher for `permissions enforce`, inside systemd-run with the sandbox properties read from install/systemd/nftban-maintenance.service (ReadWritePaths mapped onto a temp tree; /usr read-only as under ProtectSystem=strict; ProtectHome=tmpfs + bind mounts because the tree lives under a home directory). A second arm makes the temp /usr writable (a manual root run). From a drifted tree: pass 1 converges to the FHS-model owners/modes; pass 2 changes no ctime, runs no daemon-reload and one health check; pass 3 with a unit file reported changed (NeedDaemonReload=yes) runs exactly one daemon-reload. systemctl, nft and the non-permissions nftban verbs are recording fakes; nothing outside the temp tree is written. Static part: no per-file -exec in autoheal.sh / nftban_permissions.sh, every chmod/chown sweep is conditional, one health check, reload behind NeedDaemonReload."
# meta:input="REPO_ROOT (default: this checkout); NFTBAN_AH_TEST_ROOT (dir for the temp tree, default /opt); NFTBAN_AH_TEST_FILES (seeded /var/lib files, default 300); NFTBAN_AH_STATE_OUT (optional prefix: final owner/mode listing per arm, for comparing two checkouts)"
# meta:output="Pass/fail assertions and per-pass runtimes; exit 0 all-pass, 1 any failure, 3 not executed"
# meta:depends="bash,systemd-run,find,stat,getcap,setcap,awk,sed"
# meta:inventory.files="cli/lib/nftban/helpers/autoheal.sh,cli/lib/nftban/core/nftban_permissions.sh,cli/lib/nftban/cli/cmd_permissions.sh,cli/sbin/nftban,install/systemd/nftban-maintenance.service"
# meta:inventory.binaries="bash,systemd-run,find,stat,getcap,setcap,awk,sed"
# meta:inventory.env_vars="REPO_ROOT,NFTBAN_AH_TEST_ROOT,NFTBAN_AH_TEST_FILES,NFTBAN_AH_STATE_OUT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units="nftban-maintenance.service"
# meta:inventory.network=""
# meta:inventory.privileges="root"
# meta:ta.id="autoheal_idempotent_pass_v1240_test"
# meta:ta.owner="core"
# meta:ta.module="autoheal"
# meta:ta.execution_class="ROOT_LAB"
# meta:ta.gate="lab-manual"
# meta:ta.hermetic="false"
# meta:ta.requires_root="true"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="true"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
IFS=$'\n\t'
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${REPO_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
ne(){ echo "  NOT_EXECUTED: $1"; echo "RESULT: NOT_EXECUTED"; exit 3; }

HEAL="$REPO_ROOT/cli/lib/nftban/helpers/autoheal.sh"
PERMS="$REPO_ROOT/cli/lib/nftban/core/nftban_permissions.sh"
UNIT="$REPO_ROOT/install/systemd/nftban-maintenance.service"
for f in "$HEAL" "$PERMS" "$UNIT" "$REPO_ROOT/cli/sbin/nftban"; do [[ -f "$f" ]] || { echo "missing: $f"; exit 1; }; done

code(){ grep -vE '^[[:space:]]*#' "$1"; }   # non-comment lines

echo "=== S. static: the pass repairs only what differs, once ==="
n=$(code "$HEAL" | grep -cE -- '-exec (chmod|chown|chgrp) .*\\;' || true)
[[ "$n" -eq 0 ]] && ok "autoheal.sh: no per-file -exec chmod/chown/chgrp" || no "autoheal.sh: $n per-file -exec sweeps"
n=$(code "$PERMS" | grep -cE -- '-exec (chmod|chown|chgrp) .*\\;' || true)
[[ "$n" -eq 0 ]] && ok "nftban_permissions.sh: no per-file -exec chmod/chown/chgrp" || no "nftban_permissions.sh: $n per-file -exec sweeps"
# continuation lines joined: a find's condition may sit on the line before its -exec
uncond=$(cat "$HEAL" "$PERMS" | grep -vE '^[[:space:]]*#' | awk '/\\$/ {sub(/\\$/, ""); printf "%s", $0; next} {print}' \
    | grep -E -- '-exec (chmod|chown|chgrp) ' \
    | grep -vE -- '(! |-not )-(perm|user|group)' || true)
[[ -z "$uncond" ]] && ok "every find chmod/chown sweep is conditional (! -perm / ! -user / ! -group)" || no "unconditional sweep" "$uncond"
n=$(code "$HEAL" | grep -cE '"\$NFTBAN_CMD" health check' || true)
[[ "$n" -eq 1 ]] && ok "autoheal.sh runs one health check per pass" || no "autoheal.sh health check invocations: $n"
blk=$(awk '/NeedDaemonReload/ {f=1} f {print} f && /^fi$/ {exit}' "$HEAL")
grep -q 'systemctl daemon-reload' <<<"$blk" && ok "daemon-reload sits behind NeedDaemonReload" || no "daemon-reload is not conditional"
[[ $(code "$HEAL" | grep -c 'systemctl daemon-reload' || true) -eq 1 ]] && ok "one daemon-reload site" || no "daemon-reload sites != 1"

echo "=== R. real pass under the nftban-maintenance.service sandbox ==="
[[ "$(id -u)" -eq 0 ]] || ne "requires root (runs autoheal.sh as the unit does)"
command -v systemd-run >/dev/null 2>&1 || ne "requires systemd-run"
[[ -d /run/systemd/system ]] || ne "requires a running systemd"

# Not below /root: it can be closed to the nftban account (0700 on Debian), whose part of the pass then cannot reach the tree.
ROOTDIR="${NFTBAN_AH_TEST_ROOT:-/opt}"
NFILES="${NFTBAN_AH_TEST_FILES:-300}"
WORK="$(mktemp -d "$ROOTDIR/ah_v1240.XXXXXX")"
chmod 0755 "$WORK"   # v1.241: the pass changes modes as the nftban account, which must reach the tree
cleanup(){ [[ -n "${WORK:-}" && -d "$WORK" && "$WORK" == "$ROOTDIR"/ah_v1240.* ]] && rm -rf -- "$WORK"; }
trap cleanup EXIT

# Unit properties copied from the shipped unit (single source; no drift between test and unit).
uval(){ awk -F= -v k="$1" '$1==k {sub(/^[^=]*=/,""); print; exit}' "$UNIT"; }
# v1.242: the unit has more than one ReadWritePaths line; a leading "-" (may be absent) is not part of the path.
RW_PATHS="$(awk '/^ReadWritePaths=/ {sub(/^[^=]*=/,""); n=split($0,a," "); for (i=1;i<=n;i++) {sub(/^-/,"",a[i]); printf "%s%s", (c++ ? " " : ""), a[i]}}' "$UNIT")"
[[ -n "$RW_PATHS" ]] || { no "no ReadWritePaths in $UNIT"; exit 1; }

build_tree(){   # $1 = tree root
    local T="$1" i
    mkdir -p "$T/usr/lib" "$T/usr/sbin" "$T/usr/share/nftban/templates/mail" "$T/fakebin" "$T/rec"
    cp -a "$REPO_ROOT/cli/lib/nftban" "$T/usr/lib/nftban"
    cp -a "$REPO_ROOT/cli/sbin/." "$T/usr/sbin/"
    find "$T/usr" -exec chown -h root:root {} +   # package-installed code is root-owned (a checkout may not be); explicit walk of the temp tree only
    # The two GENERATED path tables are rebased onto the tree (data, not code).
    sed -i "s#NFTBAN_FHS_DIRECTORIES\[\"/#NFTBAN_FHS_DIRECTORIES[\"$T/#" "$T/usr/lib/nftban/core/nftban_fhs_spec.sh"
    sed -i "s#\"/var/lib/nftban#\"$T/var/lib/nftban#g" "$T/usr/lib/nftban/setup/fhs-state-policy.sh"
    local p; IFS=' ' read -r -a _rw <<<"$RW_PATHS"
    for p in "${_rw[@]}"; do mkdir -p "$T$p"; done
    mkdir -p "$T/usr/lib/nftban/bin"
    cp /usr/bin/true "$T/usr/lib/nftban/bin/nftban-core"; cp /usr/bin/true "$T/usr/lib/nftban/bin/nftband"
    cp /usr/bin/true "$T/usr/lib/nftban/bin/nftban-validate"
    cat >"$T/etc/nftban/nftban.conf" <<EOF
NFTBAN_CONFIG_DIR="$T/etc/nftban"
NFTBAN_DATA_DIR="$T/var/lib/nftban"
NFTBAN_LOG_DIR="$T/var/log/nftban"
NFTBAN_LIB_DIR="$T/usr/lib/nftban"
EOF
    mkdir -p "$T/etc/nftban/conf.d" "$T/etc/nftban/blacklist.d" "$T/var/lib/nftban/state" \
             "$T/var/lib/nftban/banned" "$T/var/lib/nftban/reports/auditors" "$T/var/lib/nftban/feeds"
    cp -a "$REPO_ROOT/etc/nftban/conf.d/." "$T/etc/nftban/conf.d/"
    printf 'NFTBAN_ENABLED=true\n' >"$T/etc/nftban/conf.d/services.conf"
    printf '# reserved documentation range\n192.0.2.10\n' >"$T/etc/nftban/whitelist.d/admin.conf"
    printf '198.51.100.7\n' >"$T/etc/nftban/blacklist.d/manual.conf"
    : >"$T/etc/nftban/blacklist.d/manual.conf.lock"
    printf 'X=1\n' >"$T/etc/nftban/nftban.conf.local"
    printf 'INSTALL_STATE=COMMITTED\nAUTHORITY=FRESH\n' >"$T/var/lib/nftban/state/install_state"
    for ((i = 0; i < NFILES; i++)); do printf '203.0.113.%d\n' "$((i % 250))" >"$T/var/lib/nftban/banned/b$i.txt"; done
    printf 'r\n' >"$T/var/lib/nftban/reports/auditors/r.txt"
    printf '203.0.113.1\n' >"$T/var/lib/nftban/feeds/f.txt"
    for i in $(seq 1 20); do printf 'x\n' >"$T/var/log/nftban/m$i.log"; done
    printf 'x\n' >"$T/var/log/nftban/m1.log-20261201"; printf 'x' | gzip >"$T/var/log/nftban/m2.log.gz"
    printf '<p>t</p>\n' >"$T/usr/share/nftban/templates/mail/t.html"
    # Drift: wrong owners/modes a pass must repair.
    find "$T/etc/nftban" "$T/var/lib/nftban" "$T/var/log/nftban" -exec chown -h root:root {} +
    chmod 0644 "$T"/etc/nftban/conf.d/*.conf "$T/etc/nftban/nftban.conf" "$T/etc/nftban/blacklist.d/manual.conf.lock"
    chmod 0600 "$T"/var/lib/nftban/banned/*.txt "$T"/var/log/nftban/*.log
    chown root:nftban "$T/var/lib/nftban/feeds/f.txt" "$T/var/lib/nftban/state/install_state"
    chmod 0640 "$T/var/lib/nftban/feeds/f.txt" "$T/var/lib/nftban/state/install_state"
    chmod 0660 "$T/var/lib/nftban/reports/auditors/r.txt"   # v1.241: the pass repairs its owner only; the installer sets the mode
    chmod 0644 "$T/usr/lib/nftban/lib/strict.sh"; chmod 0700 "$T/usr/lib/nftban/bin/nftband"
    chmod 0700 "$T/usr/lib/nftban/bin/nftban-validate"
    # v1.241 row 1286: an older release left cap_net_admin on nftband (the repair removes it).
    setcap cap_net_admin+ep "$T/usr/lib/nftban/bin/nftband" 2>/dev/null || true
    chmod 0600 "$T/usr/share/nftban/templates/mail/t.html"

    # Recording fakes. Nothing here reaches the host's systemd or kernel ruleset.
    cat >"$T/fakebin/systemctl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$T/rec/systemctl.calls"
unit="\${@: -1}"
case "\$1" in
  show) if [[ -e "$T/rec/need_reload" ]]; then echo yes; else echo no; fi; exit 0 ;;
  list-unit-files) case "\$2" in nftban*|nftband*) echo "\$2 enabled enabled"; exit 0 ;; *) exit 1 ;; esac ;;
  is-enabled|is-active) case "\$unit" in nftban*|nftband*) exit 0 ;; *) exit 3 ;; esac ;;
  *) exit 0 ;;
esac
EOF
    cat >"$T/fakebin/nft" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$T/rec/nft.calls"
case " \$* " in *" list tables "*) printf 'table ip nftban\ntable ip6 nftban\n' ;; esac
exit 0
EOF
    cat >"$T/fakebin/nftban" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$T/rec/nftban.calls"
case "\$1 \${2:-}" in
  "permissions enforce") exec "$T/usr/sbin/nftban" "\$@" ;;
  "health check") echo "Overall Status: OK"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
    chmod 0755 "$T"/fakebin/*
    # Under SELinux systemd may not run a file with the label of /root; the installed files have bin_t or lib_t.
    if [[ "$(getenforce 2>/dev/null || true)" == Enforcing ]]; then chcon -R -t bin_t "$T/usr" "$T/fakebin"; fi
}

run_pass(){   # $1 tree, $2 arm (unit|manual), $3 label -> prints runtime seconds
    local T="$1" arm="$2" label="$3" p t0 t1
    local -a props=() _rw=()
    for k in NoNewPrivileges PrivateTmp ProtectSystem ProtectKernelTunables ProtectKernelModules \
             ProtectControlGroups RestrictSUIDSGID LockPersonality RestrictAddressFamilies CPUQuota MemoryMax TasksMax; do
        v="$(uval "$k")"; [[ -n "$v" ]] && props+=(-p "$k=$v")
    done
    props+=(-p ProtectHome=tmpfs)
    IFS=' ' read -r -a _rw <<<"$RW_PATHS"
    for p in "${_rw[@]}"; do props+=(-p "BindPaths=$T$p"); done
    props+=(-p "BindPaths=$T/rec" -p "BindReadOnlyPaths=$T/fakebin")
    if [[ "$arm" == unit ]]; then props+=(-p "BindReadOnlyPaths=$T/usr"); else props+=(-p "BindPaths=$T/usr"); fi
    t0=$(date +%s.%N)
    systemd-run --quiet --wait --pipe --collect "${props[@]}" \
        --setenv=PATH="$T/fakebin:/usr/sbin:/usr/bin:/sbin:/bin" \
        --setenv=NFTBAN_CONFIG_DIR="$T/etc/nftban" --setenv=NFTBAN_DATA_DIR="$T/var/lib/nftban" \
        --setenv=NFTBAN_VAR_DIR="$T/var/lib/nftban" --setenv=NFTBAN_STATE_DIR="$T/var/lib/nftban/state" \
        --setenv=NFTBAN_LOG_DIR="$T/var/log/nftban" --setenv=NFTBAN_LIB_DIR="$T/usr/lib/nftban" \
        --setenv=NFTBAN_SBIN_DIR="$T/usr/sbin" --setenv=NFTBAN_SHARE_DIR="$T/usr/share/nftban" \
        --setenv=NFTBAN_BIN="$T/fakebin/nftban" \
        --setenv=NFTBAN_SURICATA_EVE_LOG="$T/var/log/nftban/suricata/eve-alerts.json" \
        "$T/usr/lib/nftban/helpers/autoheal.sh" </dev/null 2>&1 | cat >"$T/rec/$label.out" || true   # a pipe: under SELinux systemd may not write a file below /root
    t1=$(date +%s.%N)
    awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", b - a }'
}

snap(){ (cd "$1" && find etc var usr run -printf '%p|%m|%u|%g|%C@\n' 2>/dev/null) \
        | grep -v '^var/log/nftban/permissions_audit\.log|' | sort; }
state(){ snap "$1" | awk -F'|' '{print $1"|"$2"|"$3"|"$4}'; }
mode_of(){ stat -c '%a %U:%G' "$1"; }

for arm in unit manual; do
    echo "--- arm: $arm (/usr $( [[ $arm == unit ]] && echo read-only, as ProtectSystem=strict || echo writable, a manual root run)) ---"
    T="$WORK/$arm"; build_tree "$T"
    echo "  tree: $(find "$T/usr/lib/nftban" -name '*.sh' | wc -l) *.sh under lib, $NFILES seeded /var/lib files"
    r1=$(run_pass "$T" "$arm" pass1); s1="$(snap "$T")"
    : >"$T/rec/systemctl.calls"; : >"$T/rec/nftban.calls"
    r2=$(run_pass "$T" "$arm" pass2); s2="$(snap "$T")"
    echo "  runtime: pass1 (from drift) ${r1}s, pass2 (steady state) ${r2}s"
    grep -q 'Auto-Heal Complete' "$T/rec/pass2.out" && ok "$arm: autoheal ran to completion under the sandbox" \
        || no "$arm: autoheal did not complete" "$(tail -n 5 "$T/rec/pass2.out")"
    grep -q '^permissions enforce' "$T/rec/nftban.calls" && ok "$arm: permissions enforce ran (real dispatcher)" || no "$arm: permissions enforce not run"
    changed=$(diff <(printf '%s\n' "$s1") <(printf '%s\n' "$s2") | grep -c '^>' || true)
    [[ "$changed" -eq 0 ]] && ok "$arm: steady-state pass changes no ctime/owner/mode" \
        || no "$arm: steady-state pass changed $changed entries" "$(diff <(printf '%s\n' "$s1") <(printf '%s\n' "$s2") | grep '^>' | head -n 5 | tr '\n' ' ')"
    n=$(grep -c '^daemon-reload' "$T/rec/systemctl.calls" || true)
    [[ "$n" -eq 0 ]] && ok "$arm: no daemon-reload when no unit file changed" || no "$arm: daemon-reload x$n with no unit change"
    n=$(grep -c '^health check' "$T/rec/nftban.calls" || true)
    [[ "$n" -eq 1 ]] && ok "$arm: one health check per pass" || no "$arm: health check x$n per pass"
    : >"$T/rec/systemctl.calls"; touch "$T/rec/need_reload"
    run_pass "$T" "$arm" pass3 >/dev/null
    n=$(grep -c '^daemon-reload' "$T/rec/systemctl.calls" || true)
    [[ "$n" -eq 1 ]] && ok "$arm: one daemon-reload when a unit reports NeedDaemonReload=yes" || no "$arm: daemon-reload x$n with a changed unit"

    # FHS-model result (build/fhs-spec.yaml via the generated spec; enforce/autoheal file rules).
    L="$T/usr/lib/nftban"
    [[ "$(mode_of "$T/etc/nftban/conf.d/services.conf")" == "640 root:nftban" ]] && ok "$arm: conf.d/*.conf 640 root:nftban" || no "$arm: conf.d" "$(mode_of "$T/etc/nftban/conf.d/services.conf")"
    [[ "$(mode_of "$T/etc/nftban/blacklist.d/manual.conf.lock")" == "600 root:root" ]] && ok "$arm: blacklist.d lock 600 root:root" || no "$arm: lock" "$(mode_of "$T/etc/nftban/blacklist.d/manual.conf.lock")"
    [[ "$(mode_of "$T/var/lib/nftban/banned/b0.txt")" == "640 nftban:nftban" ]] && ok "$arm: /var/lib files 640 nftban:nftban" || no "$arm: var file" "$(mode_of "$T/var/lib/nftban/banned/b0.txt")"
    [[ "$(mode_of "$T/var/lib/nftban/feeds/f.txt")" == "640 root:nftban" ]] && ok "$arm: feeds/ untouched (pruned)" || no "$arm: feeds" "$(mode_of "$T/var/lib/nftban/feeds/f.txt")"
    [[ "$(mode_of "$T/var/lib/nftban/reports/auditors/r.txt")" == "660 root:nftban-auditor" ]] && ok "$arm: auditors 660 root:nftban-auditor" || no "$arm: auditors" "$(mode_of "$T/var/lib/nftban/reports/auditors/r.txt")"
    if [[ "$arm" == manual ]]; then
        [[ "$(mode_of "$L/lib/strict.sh")" == "755 root:root" ]] && ok "$arm: lib *.sh 755" || no "$arm: lib sh" "$(mode_of "$L/lib/strict.sh")"
        [[ "$(mode_of "$L/bin/nftban-validate")" == "755 root:root" ]] && ok "$arm: bin 755 root:root" || no "$arm: bin" "$(mode_of "$L/bin/nftban-validate")"
        # v1.241 row 1286: the privileged binaries are root:nftban 750; only nftban-core keeps a capability.
        [[ "$(mode_of "$L/bin/nftban-core")" == "750 root:nftban" && "$(getcap "$L/bin/nftban-core" 2>/dev/null)" == *cap_net_admin* ]] \
            && ok "$arm: nftban-core 750 root:nftban + cap_net_admin" || no "$arm: nftban-core" "$(mode_of "$L/bin/nftban-core") $(getcap "$L/bin/nftban-core" 2>/dev/null)"
        [[ "$(mode_of "$L/bin/nftband")" == "750 root:nftban" && -z "$(getcap "$L/bin/nftband" 2>/dev/null)" ]] \
            && ok "$arm: nftband 750 root:nftban, no file capability" || no "$arm: nftband" "$(mode_of "$L/bin/nftband") $(getcap "$L/bin/nftband" 2>/dev/null)"
        [[ "$(mode_of "$T/usr/sbin/nftban")" == "750 root:nftban" ]] && ok "$arm: sbin/nftban 750 root:nftban" || no "$arm: sbin" "$(mode_of "$T/usr/sbin/nftban")"
        [[ "$(mode_of "$T/usr/share/nftban/templates/mail/t.html")" == "644 root:root" ]] && ok "$arm: templates 644" || no "$arm: templates" "$(mode_of "$T/usr/share/nftban/templates/mail/t.html")"
    fi
    if [[ -n "${NFTBAN_AH_STATE_OUT:-}" ]]; then state "$T" >"${NFTBAN_AH_STATE_OUT}.$arm"; fi
done

echo ""
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
