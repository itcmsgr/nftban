#!/usr/bin/env bash
# =============================================================================
# NFTBan - commit-confirm / automatic rollback engine (v1.235, row 486 RP5 / D8)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="commit_confirm"
# meta:type="lib"
# meta:version="1.241.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-10-06"
# meta:description="Repairs the JunOS-style commit-confirm mechanism (origin v0.10.0; orphaned since v1.0.0-beta). Contract: NFTBAN_ROADMAP/CLI_AUDIT_V1235/ROW486_BEHAVIOUR_CONTRACT_V1235.md §4. Last-known-good is the APPLIED BASELINE recorded at every successful rule load (never a snapshot taken when the risky command starts). The rollback is armed BEFORE the change, with the exact grace, under an apply ID; the candidate boot projection is published only at confirm (atomic rename = commit point); every outcome is durable (no in-progress limbo): a crash after the commit point is completed, before it is rolled back. Rollback restores only the change set and never overwrites a file edited again after the apply. A failed rollback KEEPS the current kernel state and alarms (owner D10); NFTBan never removes protection on its own. v1.241 GAP-1 (owner 2026-12-15, admin authority): a stored choice that is not ON (disabled, or invalid/unknown) defers every rollback that would load or republish NFTBan rules (boot unit, deadline/retry timers, manual retry): nothing is changed, the record keeps its status and the change set, baseline and snapshots are kept; `nftban enable` decides the apply first (mode --enable: config change set only, no kernel transaction, no projection; enable renders and loads afterwards). The kernel bypass is refused before this point (unit condition + _fw_bypass_guard)."
# meta:inventory.files="/var/lib/nftban/state/applied/,/var/lib/nftban/state/commit-confirm/,/var/lib/nftban/state/commit-confirm.state,/var/lib/nftban/state/commit-confirm.rollback-failed"
# meta:inventory.binaries="nft,tar,sha256sum,flock,systemd-run,systemctl,find,sort"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_DATA_DIR,NFTBAN_CONFIRM_GRACE_SECONDS,NFTBAN_REBOOT_GRACE_PERIOD,_NFTBAN_CC_ROLLBACK_ATTEMPT"
# meta:inventory.privileges="root"
# =============================================================================

[[ -n "${_NFTBAN_COMMIT_CONFIRM_LOADED:-}" ]] && return 0 2>/dev/null || true
_NFTBAN_COMMIT_CONFIRM_LOADED=1
# v1.242: systemd starts this library itself (nftban-commit-confirm-boot.service); same locale as env.sh.
export LC_ALL=C.UTF-8

# v1.236: the rollback transaction goes through the write boundary.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
source "${BASH_SOURCE[0]%/*}/nft_writers.sh"
# The kinds of a hold and their texts. Without it every hold is "unknown": refused, never removed.
# shellcheck source=/usr/lib/nftban/lib/lifecycle_facts.sh
source "${BASH_SOURCE[0]%/*}/lifecycle_facts.sh" 2>/dev/null || true

CC_STATE_DIR="${NFTBAN_DATA_DIR:-/var/lib/nftban}/state"
CC_RECORD="${CC_STATE_DIR}/commit-confirm.state"
CC_FAILED_MARK="${CC_STATE_DIR}/commit-confirm.rollback-failed"
CC_LOCK="${CC_STATE_DIR}/commit-confirm.lock"
# v1.237 (state boundary, owner 2026-11-15): root-only trust marker. Written only when a fresh applied
# baseline is recorded AFTER state/ became root-owned (fhs-spec C1+C2); never re-owned by the permission
# repair, so a file planted while state/ was service-account writable can never become it.
CC_TRUST="${CC_STATE_DIR}/commit-confirm.trust"
CC_TRUST_CONTENT="nftban commit-confirm trust boundary v1237"
CC_BASE="${CC_STATE_DIR}/applied"
CC_WORK="${CC_STATE_DIR}/commit-confirm"
CC_CONFIG="${NFTBAN_CONFIG_DIR:-/etc/nftban}"
CC_NFTBAN_BIN="${NFTBAN_BIN:-/usr/sbin/nftban}"

cc_now()   { date -u +%s; }
# One line, bounded: a tool's stderr as it goes into the record, the journal and the console.
_cc_oneline() { local s; s=$(printf '%s' "${1:-}" | tr '\n\t' '  ' | cut -c1-300); printf '%s' "${s:-no error text}"; }
cc_utc()   { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "?"; }
cc_sha()   { sha256sum "$1" 2>/dev/null | awk '{print $1}'; }

# Grace: NFTBAN_CONFIRM_GRACE_SECONDS; the misnamed legacy key is a deprecated alias.
# The three commit-confirm knobs of conf.d/recovery.conf, with the precedence the
# pre-v1.235 nftban-apply documented and honoured (v1.201.x RECOVERY_LEGACY_RECONCILE):
#   default < recovery.conf < /etc/default/nftban (legacy) < recovery.conf.local
#   (operator, via _source_local) < environment.
# Read in a subshell so the files never leak variables into the calling CLI.
# Sets CC_GRACE_CONF, CC_SSH_TEST, CC_SSH_PORT.
cc_recovery_settings() {
    local out
    out=$(
        e_g="${NFTBAN_REBOOT_GRACE_PERIOD:-}"; e_s="${NFTBAN_SSH_TEST_BEFORE_APPLY:-}"; e_p="${NFTBAN_SSH_TEST_PORT:-}"
        rc="${CC_CONFIG}/conf.d/recovery.conf"
        # shellcheck source=/dev/null
        [[ -r "$rc" ]] && source "$rc" >/dev/null 2>&1
        # shellcheck source=/dev/null
        [[ -r "${CC_LEGACY_DEFAULTS:-/etc/default/nftban}" ]] && source "${CC_LEGACY_DEFAULTS:-/etc/default/nftban}" >/dev/null 2>&1
        # shellcheck source=/dev/null
        declare -F _source_local >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/env.sh" >/dev/null 2>&1
        declare -F _source_local >/dev/null 2>&1 && _source_local "${rc}.local" >/dev/null 2>&1
        printf '%s %s %s' "${e_g:-${NFTBAN_REBOOT_GRACE_PERIOD:-300}}" \
            "${e_s:-${NFTBAN_SSH_TEST_BEFORE_APPLY:-true}}" "${e_p:-${NFTBAN_SSH_TEST_PORT:-22}}"
    )
    IFS=' ' read -r CC_GRACE_CONF CC_SSH_TEST CC_SSH_PORT <<<"$out"
    return 0
}

cc_grace_default() {
    cc_recovery_settings
    local g="${NFTBAN_CONFIRM_GRACE_SECONDS:-${CC_GRACE_CONF:-300}}"
    [[ "$g" =~ ^[0-9]+$ && "$g" -ge 30 && "$g" -le 86400 ]] || g=300
    printf '%s' "$g"
}

# The pre-v1.235 nftban-apply probe, kept with its meaning (NFTBAN_SSH_TEST_BEFORE_APPLY,
# NFTBAN_SSH_TEST_PORT): a LOCAL connect to 127.0.0.1:<port> right after the load.
# It proves sshd still accepts on that port locally; it does NOT prove that a remote
# client can reach SSH (loopback is always allowed). Returns 0 = passed or disabled.
cc_ssh_probe() {
    cc_recovery_settings
    [[ "${CC_SSH_TEST:-true}" == "true" ]] || { echo "  SSH probe disabled (NFTBAN_SSH_TEST_BEFORE_APPLY=false)"; return 0; }
    [[ "${CC_SSH_PORT:-}" =~ ^[0-9]+$ ]] || { echo "  SSH probe: invalid NFTBAN_SSH_TEST_PORT='${CC_SSH_PORT:-}'" >&2; return 1; }
    if timeout 3 bash -c "cat < /dev/null > /dev/tcp/127.0.0.1/${CC_SSH_PORT}" 2>/dev/null; then
        echo "  SSH probe passed: 127.0.0.1:${CC_SSH_PORT} accepts (local check only; test a NEW remote connection before confirming)"
        return 0
    fi
    echo "  SSH probe FAILED: nothing accepts on 127.0.0.1:${CC_SSH_PORT}" >&2
    return 1
}

# key=value record I/O (atomic write)
cc_get() { [[ -r "$CC_RECORD" ]] || return 0; sed -n "s/^$1=//p" "$CC_RECORD"; return 0; }
cc_write_record() {  # key=value ...
    local tmp
    mkdir -p "$CC_STATE_DIR" || return 1
    tmp=$(mktemp "${CC_RECORD}.XXXXXX") || return 1
    printf '%s\n' "$@" > "$tmp" && chmod 640 "$tmp" && mv -f "$tmp" "$CC_RECORD"
}
cc_set() {  # key value: update one key, keep the others
    local k="$1" v="$2" tmp
    tmp=$(mktemp "${CC_RECORD}.XXXXXX") || return 1
    { [[ -r "$CC_RECORD" ]] && grep -v "^${k}=" "$CC_RECORD"; printf '%s=%s\n' "$k" "$v"; } > "$tmp" \
        && chmod 640 "$tmp" && mv -f "$tmp" "$CC_RECORD"
}

# Config manifest: "sha256  ./relative/path" for every file under the config dir
# except generated/ (generated state is not configuration).
cc_manifest() {  # dir
    ( cd "$1" 2>/dev/null || exit 1
      find . -path ./generated -prune -o -type f -print0 | sort -z | xargs -0 -r sha256sum )
}

# A rules.d fragment rendered by nftban: "# Managed by nftband" in its header (v1.236).
cc_is_rendered_fragment() {  # file
    [[ -f "$1" ]] && awk 'NR > 5 { exit } /^# Managed by nftband/ { found = 1; exit } END { exit !found }' "$1"
}

# Copy the config inputs (excluding generated/) into a directory.
cc_copy_config() {  # src dst
    mkdir -p "$2" || return 1
    tar -C "$1" --exclude=./generated -cf - . 2>/dev/null | tar -C "$2" -xpf - 2>/dev/null
}

# -----------------------------------------------------------------------------
# Applied baseline: recorded after EVERY successful rule load that is not a pending
# candidate (plain rebuild, enable, installer rebuild) and at confirm.
# cc_record_applied_baseline <loaded_ruleset_file> [config_snapshot_dir]
# -----------------------------------------------------------------------------
cc_record_applied_baseline() {
    local loaded="$1" cfgsrc="${2:-$CC_CONFIG}" new proj
    mkdir -p "$CC_STATE_DIR" || return 1
    new=$(mktemp -d "${CC_BASE}.new.XXXXXX") || return 1
    cc_copy_config "$cfgsrc" "$new/config" || { rm -rf "$new"; return 1; }
    cc_manifest "$new/config" > "$new/manifest" || { rm -rf "$new"; return 1; }
    [[ -s "$loaded" ]] && cp -f "$loaded" "$new/ruleset.nft"
    proj="${CC_CONFIG}/generated/nftban-boot.nft"
    [[ -f "$proj" ]] && cp -f "$proj" "$new/projection.nft"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$new/meta"
    # No permission change here: mktemp -d creates "$new" 0700 (root-only), and the
    # stored files keep their ORIGINAL mode and owner (tar -p above, cp -p on restore),
    # so a rollback restores the metadata as well as the content.
    rm -rf "${CC_BASE}.old"
    [[ -d "$CC_BASE" ]] && mv -f "$CC_BASE" "${CC_BASE}.old"
    if mv -f "$new" "$CC_BASE"; then rm -rf "${CC_BASE}.old"; _cc_establish_trust || true; return 0; fi
    [[ -d "${CC_BASE}.old" ]] && mv -f "${CC_BASE}.old" "$CC_BASE"
    return 1
}

# -----------------------------------------------------------------------------
# v1.237 state boundary: rollback/confirm inputs are applied by root only when they are under the
# root-owned boundary. Re-owning a file does not make content written while state/ was writable by
# the service account trusted: inputs recorded before the boundary are refused (D10 hold + alarm),
# and a plain 'nftban firewall rebuild' records a new, trusted baseline.
# Tests may set CC_TRUST_UID (required owner uid) and CC_TRUST_TOP (top of the parent walk).
# -----------------------------------------------------------------------------
_cc_uid() { printf '%s' "${CC_TRUST_UID:-0}"; }
_cc_owned_ok() {  # path: required owner (or root), no group/other write, not a symlink
    # Two stat calls, no `read` field split: the CLI runs with IFS=$'\n\t' (strict mode).
    local p="$1" u m
    [[ -e "$p" && ! -L "$p" ]] || return 1
    u=$(stat -c '%u' -- "$p" 2>/dev/null) || return 1
    m=$(stat -c '%a' -- "$p" 2>/dev/null) || return 1
    [[ "$u" == "$(_cc_uid)" || "$u" == 0 ]] || return 1
    [[ "$m" =~ ^[0-7]+$ ]] && (( (8#$m & 8#022) == 0 ))
}
_cc_chain_ok() {  # dir: it and every parent up to / (or CC_TRUST_TOP)
    local d="$1"
    while :; do
        _cc_owned_ok "$d" || return 1
        [[ "$d" == / || "$d" == "${CC_TRUST_TOP:-/}" ]] && return 0
        d=$(dirname -- "$d")
    done
}
# RULE (v1.237, owner 2026-11-16): a rollback/confirm input is trusted only when the service account can
# neither MODIFY nor REPLACE it through ANY part of its path:
#   1. every directory from / down to the snapshot dir is root-owned with no group/other write
#      (_cc_chain_ok on the state dir; the snapshot dir itself via _cc_owned_ok) -> no entry can be
#      replaced or renamed by another account;
#   2. the snapshot dir (applied/, commit-confirm/) grants group and other NO access at all (0700; the
#      setgid bit inherited from state/ is allowed) -> no other account can even traverse to an entry, so
#      an entry's own mode bits (e.g. a copied 0664 /etc/nftban/suricata/config/profile.conf) cannot be
#      used to modify it; a snapshot dir with ANY group/other access is refused outright, never relaxed;
#   3. every entry below is owned by root (content written by root, not left by another account) and
#      none is a symbolic link (nothing redirects a root read or write).
_cc_tree_ok() {
    local d="$1" m bad
    [[ -d "$d" ]] && _cc_owned_ok "$d" || return 1
    m=$(stat -c %a -- "$d" 2>/dev/null) || return 1
    [[ "$m" =~ ^[0-7]+$ ]] && (( (8#$m & 8#0077) == 0 )) || return 1
    bad=$(find "$d" -mindepth 1 \( -type l -o ! -uid "$(_cc_uid)" \) -print -quit 2>/dev/null) || return 1
    [[ -z "$bad" ]]
}
_cc_trust_marker_ok() {
    [[ -f "$CC_TRUST" ]] && _cc_owned_ok "$CC_TRUST" \
        && [[ "$(stat -c %a -- "$CC_TRUST" 2>/dev/null)" == 600 ]] \
        && [[ "$(cat -- "$CC_TRUST" 2>/dev/null)" == "$CC_TRUST_CONTENT" ]]
}
# cc_inputs_trusted [base] [work] [record]: 0 when root may apply them; else sets CC_UNTRUSTED_WHY.
cc_inputs_trusted() {
    CC_UNTRUSTED_WHY=""
    _cc_chain_ok "$CC_STATE_DIR" || { CC_UNTRUSTED_WHY="$CC_STATE_DIR or a parent directory is not root-owned and closed to group/other writes"; return 1; }
    _cc_trust_marker_ok || { CC_UNTRUSTED_WHY="no valid trust marker: the recorded inputs predate the root-owned state boundary (v1.237)"; return 1; }
    local w
    for w in "$@"; do
        case "$w" in
            base)   _cc_tree_ok "$CC_BASE" || { CC_UNTRUSTED_WHY="applied baseline $CC_BASE failed ownership validation"; return 1; } ;;
            work)   _cc_tree_ok "$CC_WORK" || { CC_UNTRUSTED_WHY="apply work dir $CC_WORK failed ownership validation"; return 1; } ;;
            record) { [[ -f "$CC_RECORD" ]] && _cc_owned_ok "$CC_RECORD"; } || { CC_UNTRUSTED_WHY="record $CC_RECORD failed ownership validation"; return 1; } ;;
        esac
    done
    return 0
}
# Written after a fresh baseline is recorded, when the boundary holds and no apply is pending.
_cc_establish_trust() {
    _cc_chain_ok "$CC_STATE_DIR" || return 0
    [[ "$(cc_status)" == "pending" ]] && return 0
    _cc_trust_marker_ok && return 0
    local tmp
    rm -f -- "$CC_TRUST" 2>/dev/null
    tmp=$(umask 077; mktemp "${CC_TRUST}.XXXXXX") || return 1
    # root:root as declared (fhs-spec): the setgid state dir would give it group nftban otherwise.
    printf '%s' "$CC_TRUST_CONTENT" > "$tmp" && chmod 600 "$tmp" && chown root:root "$tmp" 2>/dev/null; \
        mv -f -- "$tmp" "$CC_TRUST" || { rm -f -- "$tmp"; return 1; }
}

# The shared lock (fd 9). Every apply / confirm / rollback / boot decision holds it.
# v1.237: created root-only (fhs-spec state/commit-confirm.lock 0600 root:root): a lock any other
# account can open can be held by it (flock works on a read-only descriptor).
cc_lock()   { mkdir -p "$CC_STATE_DIR" && { [[ -e "$CC_LOCK" ]] || (umask 077; : >> "$CC_LOCK"); } && exec 9>"$CC_LOCK" && flock -w 60 9; }
# NB: no redirection on the exec: `exec 9>&- 2>/dev/null` would permanently send the
# whole shell's stderr to /dev/null and hide every later refusal or alarm.
cc_unlock() { flock -u 9 2>/dev/null || true; exec 9>&-; return 0; }

cc_status() { cc_get status; }

# What the hold is, and the way out of it (texts: lifecycle_facts.sh).
_cc_hold_say() { "nftban_cc_hold_$1" "$2" "$(cc_get apply_id)" 2>/dev/null || printf 'a rollback hold is set'; }
_cc_hold_way() {
    case "$1" in
        failed|pending|stale|no-record) echo "  Next, as root: $(_cc_hold_say next "$1")" ;;
        *)
            echo "  The way out, as root:"
            echo "    1. nftban disable all    Without --flush-rules: the loaded rules stay. It ends with exit code 1 and a warning"
            echo "                             about the boot rules. That is expected here."
            echo "    2. nftban enable         It loads the rules again."
            echo "    3. Confirm it with the command that enable prints. Without that the rules are rolled back."
            echo "  Do not restart the server between these steps: until enable has ended, no NFTBan rule loads at a boot." ;;
    esac
    return 0
}

# Refusal used by every rule-loading path while a rollback has failed (owner D10:
# no silent change of the kernel state that recovery depends on).
_cc_hold_kind() { local k; k="$(nftban_cc_hold_kind "$CC_STATE_DIR" 2>/dev/null)" || k=unknown; printf '%s' "${k:-unknown}"; }
cc_refuse_if_rollback_failed() {
    local kind; kind="$(_cc_hold_kind)"
    [[ "$kind" != none ]] || return 0
    if [[ "$kind" != failed ]]; then
        echo "REFUSED: $1: $(_cc_hold_say text "$kind"); the current kernel state is kept." >&2
        _cc_hold_way "$kind" >&2
        return 1
    fi
    echo "REFUSED: $1: a commit-confirm ROLLBACK FAILED (apply $(cc_get apply_id)); the current kernel state is kept for recovery." >&2
    echo "  Reason: $(cc_get error)" >&2
    echo "  Recover: 'nftban firewall rollback $(cc_get apply_id)' (retry), or from the console" >&2
    echo "  'nftban disable all --flush-rules', or boot once with nftban=disabled." >&2
    return 1
}

# -----------------------------------------------------------------------------
# cc_apply_begin <grace>: called by `firewall rebuild --confirm` BEFORE it renders
# and loads. On success exports CC_APPLY_ID and returns 0; nothing has changed yet.
# -----------------------------------------------------------------------------
cc_apply_begin() {
    local grace="$1" id deadline now
    command -v flock >/dev/null 2>&1 && command -v systemd-run >/dev/null 2>&1 \
        || { echo "REFUSED: rebuild --confirm needs flock and systemd-run" >&2; return 1; }
    cc_lock || { echo "REFUSED: commit-confirm lock busy" >&2; return 1; }
    if [[ "$(_cc_hold_kind)" != none ]]; then cc_unlock; cc_refuse_if_rollback_failed "rebuild --confirm"; return 1; fi
    if [[ "$(cc_status)" == "pending" ]]; then
        echo "REFUSED: apply $(cc_get apply_id) is still pending (deadline $(cc_utc "$(cc_get deadline_epoch)")). Confirm or roll it back first:" >&2
        echo "  nftban firewall confirm $(cc_get apply_id)    |    nftban firewall rollback $(cc_get apply_id)" >&2
        cc_unlock; return 1
    fi
    if [[ ! -f "$CC_BASE/manifest" || ! -d "$CC_BASE/config" ]]; then
        echo "REFUSED: no applied baseline (the configuration that produced the running rules is not recorded)." >&2
        echo "  It is recorded by every successful plain 'nftban firewall rebuild', 'nftban enable' and the installer." >&2
        cc_unlock; return 1
    fi
    if ! cc_inputs_trusted base; then
        echo "REFUSED: the applied baseline is not trusted: ${CC_UNTRUSTED_WHY}." >&2
        echo "  Record a new baseline with a plain 'nftban firewall rebuild', then retry." >&2
        cc_unlock; return 1
    fi
    id="$(date -u +%Y%m%dT%H%M%SZ)-$$"
    # Root-only like the baseline: the work dir holds a config copy and the kernel dump
    # (its parent state dir is 0750 nftban:nftban, created by cc_lock). Created fresh,
    # 0700, this one directory only.
    rm -rf "$CC_WORK"; mkdir -m 0700 "$CC_WORK" || { cc_unlock; return 1; }
    # Previous kernel rules: the exact NFTBan tables, dumped BEFORE the change.
    # Dump whichever NFTBan tables exist (ip6 may be absent on IPv4-only hosts).
    local _t _fam _ok=0
    if _t=$(nft list tables 2>"$CC_WORK/dump.err"); then
        : > "$CC_WORK/kernel-before.nft"
        for _fam in ip ip6; do
            grep -qx "table $_fam nftban" < <(printf '%s\n' "$_t" 2>/dev/null) || continue
            nft list table "$_fam" nftban >> "$CC_WORK/kernel-before.nft" 2>>"$CC_WORK/dump.err" || { _ok=1; break; }
        done
        # v1.241 C3 (33_ §0.5, owner GO 2026-12-16): NO NFTBan table before the change is a
        # valid, recorded before-state (the first activation from the inert install, or an
        # enable after `disable all --flush-rules`). The rollback transaction always deletes
        # both NFTBan tables and then loads this file, so an empty file restores "no NFTBan
        # table". Only an unreadable table list or a failed dump refuses.
    else
        _ok=1
    fi
    if [[ $_ok -ne 0 ]]; then
        echo "REFUSED: the current NFTBan tables could not be read; nothing to roll back to: $(head -c 300 "$CC_WORK/dump.err")" >&2
        rm -rf "$CC_WORK"; cc_unlock; return 1
    fi
    # The candidate configuration as it is NOW (what this apply is about to load).
    cc_copy_config "$CC_CONFIG" "$CC_WORK/candidate-config" && cc_manifest "$CC_WORK/candidate-config" > "$CC_WORK/candidate-manifest" \
        || { echo "REFUSED: candidate configuration could not be recorded" >&2; rm -rf "$CC_WORK"; cc_unlock; return 1; }
    # Change set: paths whose content differs between the applied baseline and the candidate.
    LC_ALL=C join -j2 -a1 -a2 -e MISSING -o 0,1.1,2.1 \
        <(awk '{print $1" "$2}' "$CC_BASE/manifest" | LC_ALL=C sort -k2) \
        <(awk '{print $1" "$2}' "$CC_WORK/candidate-manifest" | LC_ALL=C sort -k2) \
      | awk '$2!=$3 {print $1"\t"$2"\t"$3}' > "$CC_WORK/changeset.all"
    # v1.236: rules.d fragments RENDERED by nftban are regenerated, with a new timestamp, on
    # every apply — the rebuild's own module re-apply rewrites them after the candidate is
    # recorded — so, like generated/, they are not configuration. In the change set they made
    # every rollback on a host with modules INCOMPLETE (lab2 2026-10-26: 9 "edited after the
    # apply" conflicts, writers held). Filtered here, not in cc_manifest, so a baseline
    # recorded by an older version does not reintroduce them.
    local _p _b _c
    : > "$CC_WORK/changeset"; : > "$CC_WORK/list-delta"
    while IFS=$'\t' read -r _p _b _c; do
        # v1.241: a list is in the change set only with the entries this apply puts in or out of force.
        if _cc_is_list "$_p" && ! _cc_list_delta "$_p" "$CC_BASE/config/${_p#./}" "$CC_WORK/candidate-config/${_p#./}"; then continue; fi
        if [[ "$_p" == ./rules.d/* ]] && { cc_is_rendered_fragment "$CC_WORK/candidate-config/$_p" \
                || cc_is_rendered_fragment "$CC_BASE/config/$_p"; }; then
            continue
        fi
        printf '%s\t%s\t%s\n' "$_p" "$_b" "$_c" >> "$CC_WORK/changeset"
    done < "$CC_WORK/changeset.all"
    # v1.242: the firewalls that 'nftban enable' switched off for this apply; every rollback starts them again.
    local prev_fw="${NFTBAN_PREVIOUS_FIREWALLS:-}"
    if ! _cc_previous_firewalls_valid "$prev_fw"; then
        echo "REFUSED: the state of the earlier firewall could not be recorded" >&2
        rm -rf "$CC_WORK"; cc_unlock; return 1
    fi
    now=$(cc_now); deadline=$(( now + grace ))
    cc_write_record "apply_id=$id" "status=pending" "deadline_epoch=$deadline" "grace=$grace" \
        "at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" "candidate_projection_sha=" "confirm_requested=" "conflicts=" "previous_firewalls=$prev_fw" \
        || { rm -rf "$CC_WORK"; cc_unlock; return 1; }
    # ARM before any change: the deadline rollback AND its bounded retries (v1.239.1, see
    # _cc_arm_retry). A failure to arm any of them aborts with nothing changed.
    # v1.239.1: systemd-run's own error is kept (it used to go to /dev/null).
    local _arm_err _k
    # v1.241 row 1313: the rollback units run with the nftban group (CC_ROLLBACK_GROUP), see cc_restore_changeset.
    # v1.242: systemd runs the start of the earlier firewall after the rollback program, see cc_previous_firewalls_after.
    local _post=()
    [[ -z "$prev_fw" ]] || _post=(--property="ExecStopPost=/bin/bash -c \". ${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/commit_confirm.sh && cc_previous_firewalls_after $id\"")
    local CC_TIMER
    _cc_timer_in "$grace"
    if ! _arm_err=$(systemd-run --quiet --property="$CC_ROLLBACK_GROUP" "${_post[@]}" --unit="nftban-commit-rollback-${id}" "${CC_TIMER[@]}" \
            --timer-property=AccuracySec=1s --description="NFTBan commit-confirm rollback for apply ${id}" \
            "$CC_NFTBAN_BIN" firewall rollback "$id" --auto 2>&1 >/dev/null); then
        echo "REFUSED: the automatic rollback could not be armed (systemd-run failed: $(_cc_oneline "$_arm_err")); nothing was changed." >&2
        rm -f "$CC_RECORD"; rm -rf "$CC_WORK"; cc_unlock; return 1
    fi
    for (( _k = 1; _k <= CC_RETRY_MAX; _k++ )); do
        if ! _arm_err=$(_cc_arm_retry "$id" "$_k" "$grace" "${_post[@]}" 2>&1 >/dev/null); then
            echo "REFUSED: retry ${_k}/${CC_RETRY_MAX} of the automatic rollback could not be armed (systemd-run failed: $(_cc_oneline "$_arm_err")); nothing was changed." >&2
            _cc_stop_rollback_timers "$id"
            rm -f "$CC_RECORD"; rm -rf "$CC_WORK"; cc_unlock; return 1
        fi
    done
    cc_unlock
    export CC_APPLY_ID="$id"
    return 0
}

# Called by the rebuild after the candidate LOADED: keep the candidate projection
# (never published here) and its hash, so confirm can commit it and a crash can be
# decided from durable facts.
cc_apply_loaded() {  # loaded_ruleset
    local loaded="$1"
    [[ -n "${CC_APPLY_ID:-}" ]] || return 1
    # shellcheck source=/dev/null
    declare -F nftban_boot_projection_publish >/dev/null 2>&1 || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/boot_projection.sh"
    # Row 1316: staged as a state copy (the boot type is asserted at confirm); the cause of a
    # failure reaches stderr (it was discarded, leaving only "could not be staged").
    nftban_boot_projection_publish "$loaded" "$CC_WORK/candidate-projection.nft" --stage >/dev/null || return 1
    cp -f "$loaded" "$CC_WORK/candidate-ruleset.nft" || return 1
    cc_lock || return 1
    cc_set candidate_projection_sha "$(cc_sha "$CC_WORK/candidate-projection.nft")"
    cc_unlock
    echo ""
    echo "  Applied as a PENDING change (apply ID ${CC_APPLY_ID})."
    echo "  It is rolled back automatically at $(cc_utc "$(cc_get deadline_epoch)") unless you confirm:"
    echo "      nftban firewall confirm ${CC_APPLY_ID}"
    echo "  Test access with a NEW connection before confirming. The boot projection is NOT updated until confirm."
    # v1.241: what a rollback would change is said before it happens.
    if [[ -s "$CC_WORK/changeset" ]]; then
        echo "  Without a confirm these files return to the last applied configuration:"
        cut -f1 "$CC_WORK/changeset" | sed -n -e 's|^\./|      |' -e '1,20p'
        local _n; _n=$(wc -l < "$CC_WORK/changeset"); (( _n > 20 )) && echo "      ... and $((_n - 20)) more"
    fi
    echo "  Bans, unbans, stored whitelist entries and ports already in force, or changed from now on, are kept."
    echo "  A plain 'nftban whitelist add' (not stored) is lost at the rollback; use --static or --ttl."
}

# The candidate failed to load (nft -f is atomic: nothing changed). Disarm and forget.
cc_apply_abort() {
    [[ -n "${CC_APPLY_ID:-}" ]] || return 0
    _cc_stop_rollback_timers "$CC_APPLY_ID"
    cc_lock && { rm -f "$CC_RECORD"; rm -rf "$CC_WORK"; cc_unlock; }
    return 0
}

# Promote the confirmed candidate to the applied baseline.
cc_promote_candidate() {
    cc_record_applied_baseline "$CC_WORK/candidate-ruleset.nft" "$CC_WORK/candidate-config"
}

# Commit point helper: atomic rename of the candidate projection onto the live path.
cc_commit_projection() {
    local proj="${CC_CONFIG}/generated/nftban-boot.nft" tmp
    tmp="${proj}.confirm.$$"
    cp -f "$CC_WORK/candidate-projection.nft" "$tmp" || { rm -f "$tmp"; return 1; }
    # v1.235 audit K1: ONE publication authority (mv + mode + owner + SELinux type, verified):
    # a bare mv keeps the temp file's type, which nftables.service cannot read on EL.
    declare -F _firewall_publish_conf >/dev/null 2>&1 \
        || { echo "ERROR: boot projection publication authority not loaded (_firewall_publish_conf)" >&2; rm -f "$tmp"; return 1; }
    _firewall_publish_conf "$tmp" "$proj" || { rm -f "$tmp"; return 1; }
    return 0
}

cc_projection_is_candidate() {
    local want; want="$(cc_get candidate_projection_sha)"
    [[ -n "$want" && "$(cc_sha "${CC_CONFIG}/generated/nftban-boot.nft")" == "$want" ]]
}

cc_finish_confirm() {  # (lock held)
    cc_set status confirmed
    cc_set at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    cc_promote_candidate || echo "WARNING: confirmed, but the applied baseline could not be updated" >&2
    _cc_stop_rollback_timers "$(cc_get apply_id)"
}

# nftban firewall confirm [apply_id]
cc_confirm() {
    local want="${1:-}" id now
    cc_lock || { echo "ERROR: commit-confirm lock busy" >&2; return 1; }
    id="$(cc_get apply_id)"
    if [[ "$(cc_status)" != "pending" ]]; then
        echo "Nothing to confirm (last apply ${id:-none}: $(cc_status || echo none))." >&2; cc_unlock; return 1
    fi
    if [[ -n "$want" && "$want" != "$id" ]]; then
        echo "REFUSED: apply ID $want is not the pending apply ($id)." >&2; cc_unlock; return 1
    fi
    now=$(cc_now)
    local dl; dl="$(cc_get deadline_epoch)"; [[ "$dl" =~ ^[0-9]+$ ]] || dl=0
    if (( now >= ${dl:-0} )); then
        echo "REFUSED: the confirm deadline of apply $id has passed; the automatic rollback is due." >&2; cc_unlock; return 1
    fi
    # v1.241: a failed activation removes the tables and leaves the apply pending. There is nothing to keep.
    local _tb; _tb=$(nft list tables 2>/dev/null) || _tb=""
    if [[ $'\n'"$_tb"$'\n' != *$'\ntable ip nftban\n'* ]]; then
        echo "CONFIRM REFUSED: no NFTBan firewall table could be read from the kernel, so there are no rules to keep. Apply $id is STILL PENDING." >&2
        echo "  Check: nftban status" >&2
        cc_unlock; return 1
    fi
    if ! cc_inputs_trusted record work base; then
        echo "CONFIRM REFUSED: ${CC_UNTRUSTED_WHY}. Apply $id is STILL PENDING; its rollback inputs are validated the same way." >&2
        cc_unlock; return 1
    fi
    # Proof of the administrator's confirm FOR THIS APPLY ID, recorded before the commit
    # point. A boot projection equal to the candidate is not proof on its own: the
    # candidate projection can be byte-identical to the baseline's.
    if ! cc_set confirm_requested "$id"; then
        echo "CONFIRM FAILED: the confirm could not be recorded. Apply $id is STILL PENDING." >&2
        cc_unlock; return 1
    fi
    # Commit point, while the rollback is still armed.
    if ! cc_commit_projection; then
        cc_set confirm_requested "" || true
        echo "CONFIRM FAILED: the boot projection could not be published. Apply $id is STILL PENDING;" >&2
        echo "  the automatic rollback stays armed and runs at $(cc_utc "$(cc_get deadline_epoch)")." >&2
        cc_unlock; return 1
    fi
    cc_finish_confirm
    cc_unlock
    echo "✅ Apply $id CONFIRMED: rules kept and made persistent (boot projection updated)."
}

# v1.241 row 1313 (owner 2026-12-20): a restore is correct only when content AND mode, owner,
# group, SELinux type and ACL equal the baseline. _cc_restore_meta_diff <live> <baseline copy>
# prints "<difference>\t<repair>" (nothing when equal). The SELinux type is compared with the
# file-context default (matchpathcon), the baseline copy itself living under the state dir; a
# context that cannot be looked up on an SELinux host is a difference (never assumed equal).
_cc_restore_meta_diff() {
    local live="$1" ref="$2" a b d="" r=""
    a=$(stat -c '%a %U:%G' "$live" 2>/dev/null) || a="unreadable"
    b=$(stat -c '%a %U:%G' "$ref" 2>/dev/null) || b="unreadable"
    if [[ "$a" != "$b" ]]; then
        d="mode/owner ${a} (baseline ${b})"
        r="chown ${b#* } '${live}' && chmod ${b%% *} '${live}'"
    fi
    if command -v getfacl >/dev/null 2>&1; then
        a=$(getfacl -cp "$live" 2>/dev/null) || a="unreadable"; b=$(getfacl -cp "$ref" 2>/dev/null) || b="unreadable"
        if [[ "$a" != "$b" ]]; then
            d="${d:+$d; }ACL differs from the baseline"
            r="${r:+$r && }setfacl --set-file=<(getfacl -cp '${ref}') '${live}'"
        fi
    fi
    if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled; then
        a=$(stat -c %C "$live" 2>/dev/null) || a=""; b=$(matchpathcon -n "$live" 2>/dev/null) || b=""
        if [[ -z "$a" || -z "$b" ]]; then
            d="${d:+$d; }SELinux context unverified (${a:-unreadable}; default ${b:-lookup failed})"
            r="${r:+$r && }restorecon -v '${live}'"
        elif [[ "$(cut -d: -f3 <<<"$a")" != "$(cut -d: -f3 <<<"$b")" ]]; then
            d="${d:+$d; }SELinux type $(cut -d: -f3 <<<"$a") (expected $(cut -d: -f3 <<<"$b"))"
            r="${r:+$r && }restorecon -v '${live}'"
        fi
    fi
    [[ -n "$d" ]] && printf '%s\t%s\n' "$d" "$r"
    return 0
}

# -----------------------------------------------------------------------------
# v1.241 ROLLBACK BOUNDARY (owner 2026-12-22): the rollback undoes what the apply did, not what was
# done before it or next to it.
#
# whitelist.d, blacklist.d and ports.d are LISTS whose entries are normally put in force by their own
# command (ban, unban, whitelist, port), without a rebuild. The applied baseline is older than those
# commands, so "different from the baseline" does not mean "changed by this apply": restoring the
# whole files lost bans and whitelist entries and brought removed bans back. For these files the
# question is asked per entry, against the kernel BEFORE the apply:
#   - added to the file and already in force        -> independent, stays;
#   - added to the file and not yet in force        -> the apply puts it in force: undone (and named);
#   - removed from the file and no longer in force  -> independent, stays removed;
#   - removed from the file and still in force      -> the apply drops it: put back (and named).
#     A single banned address is the exception: a rebuild keeps kernel bans, so it never drops one.
# Every change made to a list after the apply is independent and stays. All other files are
# configuration: they return to the applied baseline as before.
# -----------------------------------------------------------------------------
_cc_is_list() { [[ "$1" == ./whitelist.d/*.conf || "$1" == ./blacklist.d/*.conf || "$1" == ./ports.d/*.conf ]]; }

# _cc_list_entries <path> <file>: one line per entry: element, family, set, single|net|port, full line.
# Comments, expired session entries and host-owned addresses (never in force) are left out.
_cc_list_entries() {
    local path="$1" f="$2" line prev="" p="" tok fam set kind proto dir now exp
    [[ -f "$f" ]] || return 0
    now=$(cc_now)
    if [[ "$path" == ./whitelist.d/* ]] && ! declare -F nftban_whitelist_line_is_ownership_only >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_ipc.sh" >/dev/null 2>&1 || true
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        p="$prev"; prev="$line"
        tok="${line%%#*}"; tok="${tok//[[:space:]]/}"
        [[ -n "$tok" ]] || continue
        case "$path" in
            ./ports.d/*)
                IFS=/ read -r tok proto dir _ <<< "$tok"
                [[ "$tok" =~ ^[0-9]+$ ]] || continue
                case "${proto,,}" in u*) proto=udp ;; *) proto=tcp ;; esac
                case "${dir,,}" in o*) dir=out ;; *) dir=in ;; esac
                fam=ip; set="${proto}_ports_${dir}"; kind=port ;;
            *)
                if [[ "$line" == *EXPIRES_AT=* ]]; then
                    exp="${line#*EXPIRES_AT=}"; exp="${exp%%[[:space:]]*}"
                    exp=$(date -u -d "$exp" +%s 2>/dev/null) || exp=$((now + 1))
                    (( exp > now )) || continue
                fi
                if [[ "$tok" == *:* ]]; then fam=ip6; tok="${tok%/128}"; else fam=ip; tok="${tok%/32}"; fi
                kind=single; [[ "$tok" == */* ]] && kind=net
                if [[ "$path" == ./whitelist.d/* ]]; then
                    if declare -F nftban_whitelist_line_is_ownership_only >/dev/null 2>&1 \
                       && nftban_whitelist_line_is_ownership_only "${path##*/}" "$line" "$p"; then continue; fi
                    set="whitelist_ipv4"; [[ "$fam" == ip6 ]] && set="whitelist_ipv6"
                else
                    set="blacklist_ipv4"; [[ "$kind" == single ]] && set="blacklist_manual_ipv4"
                    [[ "$fam" == ip6 ]] && set="${set%4}6"
                fi ;;
        esac
        printf '%s\t%s\t%s\t%s\t%s\n' "$tok" "$fam" "$set" "$kind" "${line//$'\t'/ }"
    done < "$f"
}

# _cc_in_force <family> <set> <element>...: prints the elements the kernel set holds. One query for all;
# only when it fails (one is missing) the list is halved.
_cc_in_force() {
    local fam="$1" set="$2" h; shift 2
    (( $# )) || return 0
    if ( IFS=,; nft get element "$fam" nftban "$set" "{ $* }" ) >/dev/null 2>&1; then printf '%s\n' "$@"; return 0; fi
    (( $# == 1 )) && return 0
    h=$(( $# / 2 ))
    _cc_in_force "$fam" "$set" "${@:1:h}"; _cc_in_force "$fam" "$set" "${@:h+1}"
}

# _cc_list_delta <path> <base file> <candidate file> (before the apply): writes the entries that belong
# to the apply to $CC_WORK/list-delta as "<add|del> path element family set line". rc 0 = there are some.
# A set that is not in the pre-apply kernel dump is not judged: nothing can be told apart, so its entries
# stay as they are.
_cc_list_delta() {
    local path="$1" b="$2" c="$3" n=0 op src other fam set
    [[ -f "$CC_WORK/list-delta" ]] || : > "$CC_WORK/list-delta"
    _cc_list_entries "$path" "$b" > "$CC_WORK/.lb"; _cc_list_entries "$path" "$c" > "$CC_WORK/.lc"
    for op in add del; do
        if [[ $op == add ]]; then src="$CC_WORK/.lc"; other="$CC_WORK/.lb"; else src="$CC_WORK/.lb"; other="$CC_WORK/.lc"; fi
        awk -F'\t' -v o="$other" -v op="$op" 'BEGIN { while ((getline l < o) > 0) { split(l, a, "\t"); s[a[1] a[3]] = 1 } }
            !s[$1 $3]++ && !(op == "del" && $4 == "single" && $3 ~ /^blacklist_/)' "$src" > "$CC_WORK/.ld"
        while IFS=$'\t' read -r fam set; do
            [[ -n "$set" ]] || continue
            awk -v t="table $fam nftban" -v s="$set" 'index($0, "table ") == 1 { in_t = (index($0, t) == 1) } in_t && $1 == "set" && $2 == s { f = 1 } END { exit !f }' \
                "$CC_WORK/kernel-before.nft" 2>/dev/null || continue
            local -a els=()
            mapfile -t els < <(awk -F'\t' -v f="$fam" -v s="$set" '$2 == f && $3 == s { print $1 }' "$CC_WORK/.ld")
            : > "$CC_WORK/.lf"
            local i
            for (( i = 0; i < ${#els[@]}; i += 500 )); do _cc_in_force "$fam" "$set" "${els[@]:i:500}" >> "$CC_WORK/.lf"; done
            awk -F'\t' -v OFS='\t' -v k="$CC_WORK/.lf" -v f="$fam" -v s="$set" -v op="$op" -v p="$path" '
                BEGIN { while ((getline l < k) > 0) on[l] = 1 }
                $2 == f && $3 == s && ((op == "add") != ($1 in on)) { print op, p, $1, $2, $3, $5 }' "$CC_WORK/.ld" >> "$CC_WORK/list-delta"
        done < <(cut -f2,3 "$CC_WORK/.ld" | sort -u)
    done
    rm -f "$CC_WORK/.lb" "$CC_WORK/.lc" "$CC_WORK/.ld" "$CC_WORK/.lf"
    n=$(awk -F'\t' -v p="$path" '$2 == p' "$CC_WORK/list-delta" | wc -l)
    (( n > 0 ))
}

# _cc_restore_list <path> <live> <baseline copy>: undo the entries of this apply in the live list and
# leave every other line alone. The file keeps its owner and mode (written in place).
_cc_restore_list() {
    local path="$1" live="$2" ref="$3" tmp err md el line
    tmp=$(mktemp -p "$CC_WORK" .list.XXXXXX) || return 1
    awk -F'\t' -v p="$path" '$1 == "add" && $2 == p { print $6 }' "$CC_WORK/list-delta" > "$tmp.add"
    awk -F'\t' -v p="$path" '$1 == "del" && $2 == p { print $3 "\t" $6 }' "$CC_WORK/list-delta" > "$tmp.del"
    if [[ ! -f "$live" ]]; then
        [[ -s "$tmp.del" && -f "$ref" ]] || { rm -f "$tmp" "$tmp".*; return 0; }
        # The whole file was removed: its baseline copy (mode, owner) with the entries to put back.
        printf '%s\n' "$path" >> "$CC_WORK/recreated-lists"
        if ! err=$(mkdir -p "$(dirname "$live")" 2>&1 && cp -pf "$ref" "$live" 2>&1); then
            printf '%s\tcopy reported: %s\t%s\n' "${path#./}" "$(_cc_oneline "$err")" "cp -p '${ref}' '${live}'" >> "$CC_WORK/restore-meta"
            [[ -f "$live" ]] || { rm -f "$tmp" "$tmp".*; return 0; }
        fi
        cut -f2- "$tmp.del" > "$tmp.keep"
        awk -v k="$tmp.keep" 'BEGIN { while ((getline l < k) > 0) keep[l] = 1 }
            { t = $0; gsub(/\t/, " ", t); e = t; sub(/#.*/, "", e); gsub(/[ \r]/, "", e) } e == "" || (t in keep)' "$ref" > "$tmp"
    else
        awk -v k="$tmp.add" 'BEGIN { while ((getline l < k) > 0) drop[l] = 1 }
            { t = $0; gsub(/\t/, " ", t) } !(t in drop)' "$live" > "$tmp"
        while IFS=$'\t' read -r el line; do
            [[ -n "$el" ]] || continue
            awk -F'\t' -v e="$el" '$1 == e { f = 1 } END { exit !f }' < <(_cc_list_entries "$path" "$tmp") || printf '%s\n' "$line" >> "$tmp"
        done < "$tmp.del"
    fi
    if ! cmp -s "$tmp" "$live"; then
        if ! err=$(cat "$tmp" 2>&1 > "$live"); then
            printf '%s\twrite reported: %s\t%s\n' "${path#./}" "$(_cc_oneline "$err")" "nftban firewall rollback" >> "$CC_WORK/restore-meta"
        fi
    fi
    # A file this rollback re-created keeps the baseline metadata; checked again on every retry.
    if [[ -f "$live" && -f "$ref" ]] && grep -qxF -- "$path" "$CC_WORK/recreated-lists" 2>/dev/null; then
        md=$(_cc_restore_meta_diff "$live" "$ref")
        [[ -n "$md" ]] && printf '%s\t%s\n' "${path#./}" "$md" >> "$CC_WORK/restore-meta"
    fi
    # A file this apply brought and that holds nothing else is removed again.
    if [[ ! -f "$ref" && -f "$live" ]] && ! grep -qE '^[[:space:]]*[^#[:space:]]' "$live"; then rm -f "$live"; fi
    rm -f "$tmp" "$tmp".*
    return 0
}

# Sets whose elements come and go independently of a rebuild (bans by hand, by a detector, by the web
# protection): the rollback keeps them as they are NOW, not as they were before the apply.
CC_RUNTIME_SETS="blacklist_manual_ipv4 blacklist_manual_ipv6 http_bot_ban http_bot_ban6 http_bot_emergency http_bot_emergency6 campaign_prefix_ipv4"

# _cc_ban_ranges_now <file>: v1.242: blacklist_ipv4/_ipv6 hold the stored ranges (feeds, countries, files)
# and the timed network bans. Their content is made as for a reload, from the restored configuration:
# stored ranges and live timed bans with their remaining time. No file = not possible (reason on stdout).
_cc_ban_ranges_now() {
    local core="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/bin/nftban-core" why=""
    if [[ ! -x "$core" ]]; then why="nftban-core not found"
    elif ! "$core" ruleset content > "$1" 2> "$1.err" || ! grep -q '^RULESET_CONTENT ' "$1.err"; then why="$(_cc_oneline "$(tail -n 1 "$1.err" 2>/dev/null)")"; fi
    rm -f "$1.err"
    [[ -z "$why" ]] || { rm -f "$1"; printf '%s' "$why"; }
}

# _cc_rollback_lists_tx: the pre-apply tables with today's runtime sets, for the ONE rollback transaction.
# The old elements of a runtime set are left out of the dump. A 'flush set' after the table is created in
# the same file is not an option: nft 1.0.9 crashes on it (measured on Rocky 9.8, 2026-12-22).
_cc_rollback_lists_tx() {
    local fam set els now_f path el eset line op left adds="" skip=" " old_ifs="$IFS" ranges=""
    [[ ! -s "$CC_WORK/.ranges" ]] || ranges="blacklist_ipv4 blacklist_ipv6"
    IFS=' '
    for set in $CC_RUNTIME_SETS $ranges; do
        fam=ip; [[ "$set" == *6 ]] && fam=ip6
        awk -v t="table $fam nftban" -v s="$set" 'index($0, "table ") == 1 { in_t = (index($0, t) == 1) } in_t && $1 == "set" && $2 == s { f = 1 } END { exit !f }' \
            "$CC_WORK/kernel-before.nft" || continue
        if [[ -n "$ranges" && "$set" == blacklist_ipv[46] ]]; then
            skip+="$set "; adds+="$(grep -F "add element $fam nftban $set {" "$CC_WORK/.ranges" || true)"$'\n'
            continue
        fi
        now_f=$(nft list set "$fam" nftban "$set" 2>/dev/null) || continue
        els=$(printf '%s\n' "$now_f" | tr '\n\t' '  ' | sed -n 's/.*elements = {\([^}]*[^ }][^}]*\)}.*/\1/p')
        skip+="$set "
        [[ -n "$els" ]] && adds+="add element $fam nftban $set {$els}"$'\n'
        # Bans that only this apply put in force.
        while IFS=$'\t' read -r op path el _ eset line; do
            [[ "$op" == add && "$eset" == "$set" ]] || continue
            nft get element "$fam" nftban "$set" "{ $el }" >/dev/null 2>&1 && adds+="delete element $fam nftban $set { $el }"$'\n'
        done < <(cat "$CC_WORK/list-delta" 2>/dev/null)
        IFS=' '
    done
    IFS="$old_ifs"
    awk -v skip="$skip" '
        /^table /          { set = "" }
        $1 == "set"        { set = $2 }
        drop               { if (index($0, "}")) drop = 0; next }
        index(skip, " " set " ") && $1 == "elements" { if (!index($0, "}")) drop = 1; next }
        { print }' "$CC_WORK/kernel-before.nft"
    printf '%s' "$adds"
    # Whitelist entries, banned ranges and ports added after the apply (the daemon's sync follows; this closes the gap).
    while IFS= read -r path; do
        path="./${path#"$CC_CONFIG"/}"
        while IFS=$'\t' read -r el fam set _ line; do
            [[ "${1:-}" == no-whitelist && "$set" == whitelist_* ]] && continue
            [[ -n "$ranges" && "$set" == blacklist_ipv[46] ]] && continue   # already in the content above
            if [[ "$line" == *EXPIRES_AT=* ]]; then
                left="${line#*EXPIRES_AT=}"; left=$(date -u -d "${left%%[[:space:]]*}" +%s 2>/dev/null) || continue
                left=$((left - $(cc_now))); (( left > 0 )) || continue
                printf 'add element %s nftban %s { %s timeout %ss }\n' "$fam" "$set" "$el" "$left"
            elif [[ "$set" == blacklist_manual_* ]]; then continue   # kept from the kernel above
            elif [[ "$set" == *_ports_* ]]; then
                printf 'add element ip nftban %s { %s }\nadd element ip6 nftban %s { %s }\n' "$set" "$el" "$set" "$el"
            else printf 'add element %s nftban %s { %s }\n' "$fam" "$set" "$el"; fi
        done < <(_cc_list_entries "$path" "$CC_WORK/candidate-config/${path#./}" > "$CC_WORK/.lc"
                 _cc_list_entries "$path" "$CC_CONFIG/${path#./}" | awk -F'\t' -v o="$CC_WORK/.lc" '
                     BEGIN { while ((getline l < o) > 0) { split(l, a, "\t"); s[a[1] a[3]] = 1 } } !s[$1 $3]++')
    done < <(find "$CC_CONFIG/whitelist.d" "$CC_CONFIG/blacklist.d" "$CC_CONFIG/ports.d" -maxdepth 1 -name '*.conf' -type f 2>/dev/null)
    rm -f "$CC_WORK/.lc"
    return 0
}

# One line per entry this apply had changed, for the operator.
_cc_list_report() {
    [[ -s "$CC_WORK/list-delta" ]] || return 0
    awk -F'\t' '{ f = $2; sub(/^\.\//, "", f); print "   " ($1 == "add" ? "removed again (only this apply put it in force): " : "put back (this apply had dropped it): ") $3 "  [" f "]" }' "$CC_WORK/list-delta"
}

# Restore the change set from the applied baseline, never overwriting a file edited
# again after the apply. Prints conflicts (comma-separated) on stdout. v1.241 row 1313: every
# file in the change set that should exist is verified after the restore (also one that is
# already at the baseline content, so a retry after a repair re-checks it); a failed copy or a
# metadata difference is written to $CC_WORK/restore-meta as "<path>\t<difference>\t<repair>".
cc_restore_changeset() {
    local path base cand cur conflicts="" err md
    : > "$CC_WORK/restore-meta"
    while IFS=$'\t' read -r path base cand; do
        [[ -n "$path" ]] || continue
        local live="${CC_CONFIG}/${path#./}" ref="$CC_BASE/config/${path#./}"
        # An apply armed by an older version has no list-delta: its lists are restored as files.
        if _cc_is_list "$path" && [[ -f "$CC_WORK/list-delta" ]]; then
            _cc_restore_list "$path" "$live" "$ref" || conflicts="${conflicts:+$conflicts,}${path#./}"
            continue
        fi
        cur=MISSING; [[ -f "$live" ]] && cur="$(cc_sha "$live")"
        if [[ "$cur" != "$base" ]]; then
            if [[ "$cur" != "$cand" ]]; then
                conflicts="${conflicts:+$conflicts,}${path#./}"; continue
            fi
            if [[ "$base" == "MISSING" ]]; then
                rm -f "$live"; continue
            fi
            if ! err=$(mkdir -p "$(dirname "$live")" 2>&1 && cp -pf "$ref" "$live" 2>&1); then
                printf '%s\tcopy reported: %s\t%s\n' "${path#./}" "$(_cc_oneline "$err")" "cp -p '${ref}' '${live}'" >> "$CC_WORK/restore-meta"
            fi
        fi
        [[ "$base" == "MISSING" ]] && continue
        md=$(_cc_restore_meta_diff "$live" "$ref")
        [[ -n "$md" ]] && printf '%s\t%s\n' "${path#./}" "$md" >> "$CC_WORK/restore-meta"
    done < "$CC_WORK/changeset"
    printf '%s' "$conflicts"
}

# v1.239 (BUG-COMMIT-CONFIRM-LOCK-BUSY-LEAVES-PENDING-WITHOUT-HOLD-OR-ALARM): the deadline rollback
# is ONE transient timer; a busy lock used to leave the apply pending with no hold and no alarm until
# the next boot. In --auto mode a busy lock now leaves the apply to the next retry for the SAME apply
# ID, a bounded number of times; the attempt number travels in the unit's environment (v1.239.1: the
# retries are armed with the apply, see _cc_arm_retry). Internal constants, not configuration. Each attempt also waits up to 60 s for the lock (cc_lock), so the whole window
# is about CC_RETRY_MAX x (CC_RETRY_INTERVAL + 60) s after the deadline.
CC_RETRY_MAX=5
# v1.241 row 1313 (owner 2026-12-20): a rollback unit runs confined (nftband_t on EL9) without
# CAP_CHOWN, so `cp -p` could not give a re-created file its group: measured 640 root:nftban ->
# 600 root:root, operator read denied, rollback reported clean. A member of the group sets it
# without CAP_CHOWN, so the units carry the group; no SELinux grant. Same line in
# nftban-commit-confirm-boot.service.
CC_ROLLBACK_GROUP="SupplementaryGroups=nftban"
CC_RETRY_INTERVAL=60

# v1.242: the time of a one-time rollback unit, as the systemd-run option in CC_TIMER. 'systemctl daemon-reload'
# (every package installation runs it) starts an --on-active countdown again from zero, so the time is counted
# from the boot: a reload has nothing to start again and a changed clock does not move it. Rounded up, never
# early. /proc/timer_list has the clock that systemd uses; /proc/uptime also counts a suspend. In a container
# systemd counts the boot from its own start: there the wall clock is used. One option only: a timer with two
# of them runs its program twice.
_cc_timer_in() {  # seconds from now
    local up=""
    CC_TIMER=()
    if ! systemd-detect-virt --quiet --container 2>/dev/null; then
        up=$(awk '/^now at [0-9]+ nsecs/ { printf "%d", $3 / 1000000000 + 1; exit }' /proc/timer_list 2>/dev/null) || up=""
        [[ "$up" =~ ^[0-9]+$ ]] || up=$(awk '{ printf "%d", $1 + 1; exit }' /proc/uptime 2>/dev/null) || up=""
    fi
    if [[ "$up" =~ ^[0-9]+$ ]]; then CC_TIMER=(--on-boot="$(( up + $1 ))s")
    else CC_TIMER=(--on-calendar="$(date -u -d "@$(( $(cc_now) + $1 + 1 ))" '+%Y-%m-%d %H:%M:%S UTC')"); fi
}

# v1.239.1 (S1-retry, lab 2026-12-04): the v1.239.0 retry was armed by the FAILED attempt itself,
# i.e. by `systemd-run` called from inside the rollback unit. On EL9 that unit runs confined
# (/usr/sbin/nftban = nftband_exec_t -> nftband_t) and systemd refuses it: "Failed to start
# transient timer unit: Access denied" (Rocky 9.9 Enforcing, systemd 252; EL10 worked only because its
# /usr/sbin/nftban is labelled bin_t, so the unit ran unconfined). Granting the confined daemon
# domain the right to start transient units would let it run any command outside its domain, so
# the retries are now armed WITH the apply, by the same caller and in the same step as the deadline
# rollback (cc_apply_begin, before any change): retry k fires at grace + k x (CC_RETRY_INTERVAL +
# 60) s, i.e. as the v1.239.0 chain did at the latest (each attempt waits up to 60 s for the lock).
# A retry acts only while ITS apply is still pending (owner rule 2026-11-30, unchanged); confirm,
# a finished rollback and an abort stop them; one that still fires changes nothing.
# stdout/stderr are systemd-run's own.
_cc_arm_retry() {  # apply_id k grace [more systemd-run options]
    local id="$1" k="$2" grace="$3" CC_TIMER
    _cc_timer_in "$(( grace + k * (CC_RETRY_INTERVAL + 60) ))"
    systemd-run --quiet --property="$CC_ROLLBACK_GROUP" "${@:4}" --unit="nftban-commit-rollback-${id}-retry${k}" \
        "${CC_TIMER[@]}" --timer-property=AccuracySec=1s --setenv="_NFTBAN_CC_ROLLBACK_ATTEMPT=${k}" \
        --description="NFTBan commit-confirm rollback for apply ${id} (retry ${k}/${CC_RETRY_MAX})" \
        "$CC_NFTBAN_BIN" firewall rollback "$id" --auto
}
# Stop the deadline timer and every retry timer of an apply (best effort: from the confined
# rollback unit this may be refused, and a retry that still fires leaves a non-pending apply alone).
_cc_stop_rollback_timers() {  # apply_id
    local id="$1" k u=()
    [[ -n "$id" ]] || return 0
    u+=("nftban-commit-rollback-${id}.timer")
    for (( k = 1; k <= CC_RETRY_MAX; k++ )); do u+=("nftban-commit-rollback-${id}-retry${k}.timer"); done
    systemctl stop "${u[@]}" >/dev/null 2>&1 || true
}
# v1.241 (RC1 pre-staging O2): once an apply is RESOLVED (rolled back by a later attempt, or abandoned),
# the failed state of its earlier rollback units is stale; `systemctl --failed` kept reporting it until a
# manual reset-failed. Cleared here, best effort, per unit (an unloaded name must not stop the others).
# Never called while the apply is held: the failed unit stays visible during a D10 hold.
_cc_reset_failed_units() {  # apply_id
    local id="$1" k
    [[ -n "$id" ]] || return 0
    systemctl reset-failed "nftban-commit-rollback-${id}.service" >/dev/null 2>&1 || true
    for (( k = 1; k <= CC_RETRY_MAX; k++ )); do
        systemctl reset-failed "nftban-commit-rollback-${id}-retry${k}.service" >/dev/null 2>&1 || true
    done
}

# Lock busy in --auto mode (lock NOT held). Owner acceptance rule 2026-11-30: a retry belongs to the
# apply ID it was armed for; when that apply is no longer the pending change (confirmed, rolled back,
# or a NEWER apply is pending) it leaves everything alone (rc 0); while it is still pending it leaves
# it to the next (already armed) retry; when the retries are exhausted it enters the D10 hold + auth.crit alarm, as the
# other failure paths of cc_rollback. The record is read without the lock only to make that decision.
_cc_rollback_lock_busy() {  # apply_id [what is busy]
    local id="$1" what="${2:-commit-confirm lock busy}" n="${_NFTBAN_CC_ROLLBACK_ATTEMPT:-0}" rec_id st next why msg
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    rec_id="$(cc_get apply_id)"; st="$(cc_status)"
    if [[ -z "$id" || "$id" != "$rec_id" || "$st" != "pending" ]]; then
        echo "${what}; apply ${id:-?} is not the pending change (record: ${rec_id:-none}, ${st:-none}); nothing to retry, nothing changed." >&2
        return 0
    fi
    if (( n < CC_RETRY_MAX )); then
        # v1.239.1: retry n+1 was armed with the apply (_cc_arm_retry); nothing is armed from here.
        next=$(( n + 1 ))
        echo "${what}: the rollback of apply $id stays pending; retry ${next}/${CC_RETRY_MAX} is armed (since the apply) and runs at $(cc_utc "$(( $(cc_get deadline_epoch) + next * (CC_RETRY_INTERVAL + 60) ))")." >&2
        return 0
    fi
    why="the lock stayed busy on all $(( CC_RETRY_MAX + 1 )) attempts"
    # D10 hold: marker first (writers are held at once), then the record. Kernel and files unchanged.
    : > "$CC_FAILED_MARK"
    cc_set status rollback-failed
    cc_set error "${what}: $why"
    cc_set at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    cc_set kernel "candidate still active (the rollback never started: ${what})"
    msg="NFTBan commit-confirm ROLLBACK FAILED for apply $id: ${what} ($why); the candidate is still active. NFTBan writers are held."
    logger -t nftban -p auth.crit "$msg" 2>/dev/null || true
    echo "❌ $msg" >&2
    echo "   Recover: retry 'nftban firewall rollback $id'; or from the console 'nftban disable all --flush-rules';" >&2
    echo "   or boot once with the kernel parameter nftban=disabled." >&2
    return 1
}

# v1.239.1 (S1 timing): the deadline timer is armed BEFORE the rebuild (by design: a rebuild that
# hangs or locks the operator out is still rolled back). A deadline shorter than the rebuild used to
# fire WHILE the rebuild was still loading and re-applying modules: the rollback restored the kernel,
# the rebuild then kept writing (R2 EL10: --confirm=30, rebuild 75 s -> rollback-failed). The rebuild
# holds the canonical nft operations lock (nft_operations.lock, fd 8) for its whole run, and takes the
# commit-confirm lock only INSIDE it; the rollback now takes the same outer lock first (same order:
# nft operations, then commit-confirm), so it runs after the rebuild has finished, never during it.
# --auto: busy -> the existing bounded retry (#1557). Skipped at boot (no kernel write; the daemon
# is not up) and when the caller already holds it (NFTBAN_NFTLOCK_HELD: the rebuild's own abort path).
CC_NFTLOCK_FD=""
CC_NFTLOCK_WAIT=60   # internal constant (as CC_RETRY_INTERVAL), not configuration
_cc_nftlock_take() {
    local p
    p="$(nftban_root_lock_path nft_operations.lock)"
    nftban_root_lock_dir_ready
    { exec {CC_NFTLOCK_FD}>>"$p"; } 2>/dev/null || { CC_NFTLOCK_FD=""; return 1; }
    flock -w "$CC_NFTLOCK_WAIT" "$CC_NFTLOCK_FD" && return 0
    exec {CC_NFTLOCK_FD}>&-; CC_NFTLOCK_FD=""; return 1
}
_cc_nftlock_drop() {
    [[ -n "$CC_NFTLOCK_FD" ]] || return 0
    exec {CC_NFTLOCK_FD}>&-; CC_NFTLOCK_FD=""; return 0
}

# v1.241 GAP-1: the stored choice (NFTBAN_ENABLED, services.conf then .local, last wins) through the
# ONE reader (lib/service_control.sh). on | off | invalid | unknown; a reader that cannot be loaded
# is "unknown" (never read as on).
_cc_switch() {
    if ! declare -F nftban_master_switch_state >/dev/null 2>&1; then
        # shellcheck source=/usr/lib/nftban/lib/service_control.sh
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" 2>/dev/null || true
    fi
    declare -F nftban_master_switch_state >/dev/null 2>&1 || { printf 'unknown'; return 0; }
    local s; s="$(nftban_master_switch_state 2>/dev/null)" || s=unknown
    s="${s%%$'\t'*}"
    case "$s" in on|off|invalid) printf '%s' "$s" ;; *) printf 'unknown' ;; esac
}

# _cc_whitelist_exact <conflicts>: after an accepted rollback transaction, the stored whitelist (already
# restored) is written exactly (see nftban_whitelist_exact_stored). Not while a whitelist.d file is in
# conflict: the kernel stays at the baseline then. A failure is logged and does not change the rollback result: the sync is the second chance. rc 1 = not written.
_cc_whitelist_exact() {
    local why
    [[ ",$1" == *",whitelist.d/"* ]] && return 1
    why="$(nftban_whitelist_exact_stored)" && return 0
    logger -t nftban -p daemon.warning "commit-confirm rollback: whitelist not written exactly ($why); the loaded entries stay, the next sync corrects them" 2>/dev/null || true
    return 1
}

# _cc_previous_firewalls_valid <list>: empty, or only known firewall names with their state.
_cc_previous_firewalls_valid() {
    local one='(firewalld|ufw|iptables|ip6tables):(enabled|disabled):active'
    [[ -z "$1" || "$1" =~ ^$one(,$one)*$ ]]
}

# _cc_start_previous_firewalls <mode>: v1.242. The rollback took the NFTBan rules back; the firewalls that
# this apply had switched off (trusted record) are started again, also when a file of the rollback is
# still in conflict, because the kernel has no rules of the apply any more. rc 1 = not all are active.
_cc_start_previous_firewalls() {
    local out rc=0 old_ifs="$IFS"
    [[ -n "$CC_PREVIOUS_FW" ]] || return 0
    if ! declare -F _nftban_restore_firewalls >/dev/null 2>&1; then
        # shellcheck source=/usr/lib/nftban/lib/service_control.sh
        source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" 2>/dev/null || true
    fi
    if ! _cc_previous_firewalls_valid "$CC_PREVIOUS_FW"; then
        out="The record of the earlier firewall is not a valid list; nothing was started. Start the earlier firewall by hand."; rc=1
    elif ! declare -F _nftban_restore_firewalls >/dev/null 2>&1; then
        out="Previous firewall NOT started again: $CC_PREVIOUS_FW (service library not loaded). Start it by hand."; rc=1
    else
        IFS=,
        # shellcheck disable=SC2206  # closed word list, checked above
        _NFTBAN_FW_DISABLED=($CC_PREVIOUS_FW)
        IFS="$old_ifs"
        out="$(_nftban_restore_firewalls "$1" 2>&1)" || rc=1
    fi
    printf '%s\n' "$out"
    # The checked result, for 'nftban status' and the record.
    if cc_lock; then
        [[ "$1" == --boot ]] || cc_set previous_firewall_due ""
        cc_set previous_firewall_result "$(_cc_oneline "$(sed 's/^[^A-Za-z]*//; /^Starting the previous/d' <<<"$out")")"
        cc_unlock
    fi
    # At boot the start is only requested. The same step runs again when the services are up: it checks,
    # writes the result and tries once more.
    if [[ "$1" == --boot ]]; then
        # In the background: this runs before sysinit.target, the timer starts after it, and systemd-run waits
        # for the timer also with --no-block. In the foreground the boot would wait for ever.
        local CC_TIMER
        _cc_timer_in 60
        ( systemd-run --quiet --unit="nftban-previous-firewall-check" "${CC_TIMER[@]}" \
            --description="NFTBan: check the earlier firewall after the rollback at boot" /bin/bash -c \
            ". ${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/commit_confirm.sh && cc_previous_firewalls_after $(cc_get apply_id)" \
            || logger -t nftban -p auth.crit "commit-confirm rollback: the later check of the earlier firewall could not be planned" ) </dev/null >/dev/null 2>&1 &
    fi
    if (( rc )); then logger -t nftban -p auth.crit "commit-confirm rollback: $(_cc_oneline "$out")" 2>/dev/null || true
    else logger -t nftban -p auth.notice "commit-confirm rollback: $(_cc_oneline "$out")" 2>/dev/null || true; fi
    return "$rc"
}

# cc_previous_firewalls_after <apply_id|--boot>: run by systemd as the last step of the deadline unit, of its
# retries and of the boot unit. The rollback program itself runs there in a domain that must not start
# units (SELinux on EL9). It starts only what the trusted record names, and only when the rollback has
# marked it as due: never after a confirm, a deferred decision or a refused rollback.
cc_previous_firewalls_after() {
    local mode="--auto"
    [[ -r "$CC_RECORD" ]] || return 0
    if [[ "$1" == --boot ]]; then mode="--boot"; elif [[ "$1" != "$(cc_get apply_id)" ]]; then return 0; fi
    [[ "$(cc_get previous_firewall_due)" == "$(cc_get apply_id)" ]] || return 0
    if ! cc_inputs_trusted record; then
        echo "The earlier firewall was NOT started: the record is not trusted (${CC_UNTRUSTED_WHY})." >&2
        return 1
    fi
    CC_PREVIOUS_FW="$(cc_get previous_firewalls)"
    _cc_start_previous_firewalls "$mode"
}

# nftban firewall rollback <apply_id> [--auto|--boot]   (--enable: called by `nftban enable` only)
cc_rollback() {
    local id="${1:-}" mode="${2:-manual}" rc=0
    CC_RESTART_DAEMON="" CC_PREVIOUS_FW=""
    if [[ "$mode" != "--boot" && "$mode" != "--enable" && -z "${NFTBAN_NFTLOCK_HELD:-}" ]] && ! _cc_nftlock_take; then
        if [[ "$mode" == "--auto" ]]; then
            _cc_rollback_lock_busy "$id" "nft operations lock busy (a rebuild or reconciliation is still running)" && return 0
            return 1
        fi
        echo "ERROR: nft operations lock busy (a rebuild or reconciliation is running); nothing was changed, retry the rollback." >&2
        return 1
    fi
    _cc_rollback_locked "$id" "$mode" || rc=$?
    _cc_nftlock_drop
    # --auto and --boot: systemd does it after this program (cc_previous_firewalls_after).
    [[ "$mode" != manual ]] || _cc_start_previous_firewalls "$mode" || rc=1
    # The daemon re-reads the restored configuration; after the nft lock is released, because the
    # daemon's start-up reconciliation takes that lock too.
    if [[ -n "$CC_RESTART_DAEMON" ]] && systemctl is-active --quiet nftband.service 2>/dev/null; then
        systemctl restart nftband.service >/dev/null 2>&1 || true
    fi
    return "$rc"
}

_cc_rollback_locked() {
    local id="${1:-}" mode="${2:-manual}" rec_id st conflicts tx err tables proj_fail="" lists_note="" tx_failed="" wl_left=""
    if ! cc_lock; then
        if [[ "$mode" == "--auto" ]]; then
            _cc_rollback_lock_busy "$id" && return 0
            return 1
        fi
        echo "ERROR: commit-confirm lock busy" >&2; return 1
    fi
    rec_id="$(cc_get apply_id)"; st="$(cc_status)"
    if [[ -z "$rec_id" || ( -n "$id" && "$id" != "$rec_id" ) ]]; then
        echo "Nothing to roll back for apply ${id:-?} (current record: ${rec_id:-none})." >&2; cc_unlock; return 0
    fi
    # v1.239.1: the retries are armed with the apply, so an automatic attempt may find a rollback that
    # already FAILED (D10 hold). That hold is resolved only by the operator (retry or --abandon): an
    # automatic attempt leaves it alone.
    if [[ "$mode" == "--auto" && "$st" == "rollback-failed" ]]; then
        echo "Apply $rec_id: rollback-failed hold stands; it is resolved by the operator, nothing done." >&2; cc_unlock; return 0
    fi
    case "$st" in
        confirmed|rolled-back|abandoned) echo "Apply $rec_id is already $st; nothing to do."; cc_unlock; return 0 ;;
        pending|rollback-failed) : ;;
        *) echo "Unknown commit-confirm state '$st'; nothing done." >&2; cc_unlock; return 1 ;;
    esac
    # Owner D10 / audit H2: a FAILED rollback is resolved only by the operator (retry or
    # --abandon), never by a boot. The boot path re-raises the alarm (cc_boot) and returns.
    if [[ "$st" == "rollback-failed" && "$mode" == "--boot" ]]; then
        cc_unlock; return 0
    fi
    # v1.241 GAP-1 (owner 2026-12-15): the administrator's stored choice overrides every automatic
    # activation path. While it is not ON, no rollback/confirm decision is taken here, because each
    # one would load (kernel transaction) or republish (boot projection) NFTBan rules: the record
    # keeps its status, and the change set, baseline and snapshots stay as evidence. `nftban enable`
    # decides the apply first (--enable), before it renders or loads anything.
    if [[ "$mode" != "--enable" ]]; then
        local sw; sw="$(_cc_switch)"
        if [[ "$sw" != on ]]; then
            cc_set deferred "NFTBan ${sw} (stored choice): decided by the next 'nftban enable'"
            cc_set deferred_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
            cc_unlock
            local dmsg="NFTBan commit-confirm: apply $rec_id ($st) NOT decided: NFTBan is ${sw} (stored choice). Nothing was loaded or republished; the change and its evidence are kept. 'nftban enable' decides it first."
            logger -t nftban -p auth.warning "$dmsg" 2>/dev/null || true
            echo "$dmsg" >&2
            [[ "$mode" == "manual" ]] && return 1
            return 0
        fi
    fi
    # v1.237 state boundary: nothing recorded is applied by root unless it is under the root-owned
    # boundary. Untrusted inputs -> D10 hold + alarm, kernel and files unchanged.
    if ! cc_inputs_trusted record work base; then
        cc_set status rollback-failed
        cc_set error "rollback inputs not trusted: ${CC_UNTRUSTED_WHY}"
        cc_set at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        cc_set kernel "unchanged (rollback inputs refused)"
        : > "$CC_FAILED_MARK"
        cc_unlock
        local umsg="NFTBan commit-confirm rollback of apply $rec_id REFUSED: inputs not trusted (${CC_UNTRUSTED_WHY}); kernel and configuration unchanged. NFTBan writers are held."
        logger -t nftban -p auth.crit "$umsg" 2>/dev/null || true
        echo "❌ $umsg" >&2
        echo "   Recover from the console: 'nftban disable all --flush-rules', or boot once with nftban=disabled; then 'nftban firewall rollback --abandon'." >&2
        return 1
    fi
    # A crash after confirm's commit point: complete the confirm, never roll back. Both
    # are required: the recorded confirm for THIS apply ID and the candidate projection.
    if [[ "$st" == "pending" && "$(cc_get confirm_requested)" == "$rec_id" ]] && cc_projection_is_candidate; then
        cc_finish_confirm; cc_unlock
        echo "Apply $rec_id had passed its commit point (confirm recorded, boot projection = candidate): confirm completed."
        return 0
    fi
    # 1. Config: only the change set, never overwriting a later independent edit.
    conflicts="$(cc_restore_changeset)"
    # 2. Kernel (not at boot: the old projection is what loaded): ONE transaction,
    #    NFTBan tables only; foreign tables are never part of it.
    if [[ "$mode" != "--boot" && "$mode" != "--enable" ]]; then
        # v1.237: the transaction file lives in the root-owned state dir, not /tmp. The automatic
        # rollback runs as a transient unit whose ExecStart (/usr/sbin/nftban, nftband_exec_t)
        # transitions to nftband_t, which may not create files in /tmp on EL Enforcing (measured on
        # AlmaLinux 9.8: "mktemp: ... /tmp/tmp.XXXXXXXXXX: Permission denied", no AVC logged). That
        # failure used to return silently with the apply still pending and the candidate active.
        if ! tx=$(mktemp -p "$CC_STATE_DIR" .rollback-tx.XXXXXX); then
            cc_set status rollback-failed
            cc_set error "rollback transaction file could not be created in $CC_STATE_DIR"
            cc_set at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
            cc_set kernel "unchanged (rollback could not start)"
            : > "$CC_FAILED_MARK"
            cc_unlock
            local tmsg="NFTBan commit-confirm ROLLBACK FAILED for apply $rec_id: transaction file could not be created; the candidate is still active. NFTBan writers are held."
            logger -t nftban -p auth.crit "$tmsg" 2>/dev/null || true
            echo "❌ $tmsg" >&2
            return 1
        fi
        { printf 'add table ip nftban\ndelete table ip nftban\nadd table ip6 nftban\ndelete table ip6 nftban\n'
        } > "$tx.head"
        cat "$tx.head" "$CC_WORK/kernel-before.nft" > "$tx"
        # v1.241: bans, unbans, whitelist entries and ports changed during the confirmation window stay.
        # If the kernel refuses that addition, the pre-apply tables alone are loaded, as before v1.241.
        # nft can refuse a stored and a timed neighbour added in one file ("File exists", 1.0.9): the
        # whitelist additions alone are then left to the exact write below, so the bans stay.
        # v1.242: read and written in one section, so no ban of the daemon falls between the two.
        local ranges_why="" ranges_t0 exact_why
        ranges_t0=$(cc_now)   # before the render: the lifetimes in it count from here
        rm -f "$CC_WORK/.ranges"
        if nftban_writers_acquire 2>"$tx.err"; then ranges_why="$(_cc_ban_ranges_now "$CC_WORK/.ranges")"
        else ranges_why="$(_cc_oneline "$(cat "$tx.err" 2>/dev/null)")"; fi
        if { { cat "$tx.head"; _cc_rollback_lists_tx; } > "$tx.lists" && nftban_nft_write -f "$tx.lists" >"$tx.err" 2>&1; }; then :
        elif { { cat "$tx.head"; _cc_rollback_lists_tx no-whitelist; } > "$tx.lists" && nftban_nft_write -f "$tx.lists" >/dev/null 2>&1; }; then wl_left=1
        elif [[ -s "$CC_WORK/.ranges" ]] && { rm -f "$CC_WORK/.ranges"; { cat "$tx.head"; _cc_rollback_lists_tx no-whitelist; } > "$tx.lists" && nftban_nft_write -f "$tx.lists" >/dev/null 2>&1; }; then
            wl_left=1; ranges_why="$(_cc_oneline "$(head -c 300 "$tx.err" 2>/dev/null)")"
        else
            lists_note="Bans and unbans made during the confirmation window could not be kept in the kernel; entries stored in files return with the next sync. Check: nftban list banned. Reason: $(_cc_oneline "$(head -c 300 "$tx.err" 2>/dev/null)")"
            err=$(nftban_nft_write -f "$tx" 2>&1) || tx_failed=1
        fi
        # .ranges is still there: its content was made and nothing in the chain above gave it up.
        if [[ -s "$CC_WORK/.ranges" && -z "$lists_note" && -z "$tx_failed" ]]; then
            exact_why="$(nftban_ban_ranges_exact "$CC_WORK/.ranges" "$ranges_t0")" \
                || logger -t nftban -p daemon.warning "commit-confirm rollback: neighbouring network bans can have one common lifetime ($exact_why)" 2>/dev/null || true
        fi
        nftban_writers_release
        [[ -z "$ranges_why" || -n "$lists_note" ]] \
            || lists_note="Timed bans of networks are those from before the apply: the ones made or lifted during the confirmation window could not be kept. Check: nftban list banned. Reason: $ranges_why"
        rm -f "$tx.head" "$tx.lists" "$tx.err" "$CC_WORK/.ranges"
        if [[ -n "$tx_failed" ]]; then
            rm -f "$tx"
            # Owner D10: KEEP the current kernel state + ALARM. Never auto-delete protection.
            cc_set status rollback-failed
            cc_set error "$(printf '%s' "$err" | tr '\n' ' ' | cut -c1-500)"
            cc_set conflicts "$conflicts"
            cc_set at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
            if tables=$(nft list tables 2>&1); then
                if grep -qxE 'table (ip|ip6) nftban' < <(printf '%s\n' "$tables" 2>/dev/null); then
                    cc_set kernel "candidate still active (rollback transaction rejected; kernel unchanged)"
                else
                    cc_set kernel "no NFTBan table present"
                fi
            else
                cc_set kernel "UNKNOWN (kernel tables could not be read)"
            fi
            : > "$CC_FAILED_MARK"
            cc_unlock
            local msg="NFTBan commit-confirm ROLLBACK FAILED for apply $rec_id: $err"
            logger -t nftban -p auth.crit "$msg" 2>/dev/null || true
            command -v nftban_send_alert >/dev/null 2>&1 && nftban_send_alert "commit-confirm rollback failed" "$msg" 2>/dev/null || true
            echo "❌ $msg" >&2
            echo "   Kernel: $(cc_get kernel). Baseline, snapshots and this record are KEPT." >&2
            echo "   Recover: retry 'nftban firewall rollback $rec_id'; or from the console 'nftban disable all --flush-rules';" >&2
            echo "   or boot once with the kernel parameter nftban=disabled." >&2
            return 1
        fi
        rm -f "$tx"
        _cc_whitelist_exact "$conflicts" || [[ -z "$wl_left" ]] \
            || lists_note="Whitelist entries added during the confirmation window could not be kept in the kernel; the stored ones return with the next sync. Check: nftban whitelist verify."
    fi
    # The NFTBan rules of this apply are out of the kernel now (at boot: they were never loaded).
    if [[ "$mode" != "--enable" ]]; then
        CC_PREVIOUS_FW="$(cc_get previous_firewalls)"
        [[ -z "$CC_PREVIOUS_FW" ]] || cc_set previous_firewall_due "$rec_id"
    fi
    # 3. Projection: it was never published; make sure it is the baseline's. (--enable: not here;
    #    enable publishes the projection of the restored configuration itself.)
    if [[ "$mode" != "--enable" ]] && [[ -f "$CC_BASE/projection.nft" ]] && [[ "$(cc_sha "${CC_CONFIG}/generated/nftban-boot.nft")" != "$(cc_sha "$CC_BASE/projection.nft")" ]]; then
        # v1.235 audit K1: through the single publication authority (see cc_commit_projection).
        if declare -F _firewall_publish_conf >/dev/null 2>&1 \
           && cp -f "$CC_BASE/projection.nft" "${CC_CONFIG}/generated/nftban-boot.nft.rb.$$"; then
            _firewall_publish_conf "${CC_CONFIG}/generated/nftban-boot.nft.rb.$$" "${CC_CONFIG}/generated/nftban-boot.nft" \
                || { rm -f "${CC_CONFIG}/generated/nftban-boot.nft.rb.$$"; proj_fail="baseline boot projection NOT republished (publication failed)"; }
        else
            proj_fail="baseline boot projection NOT republished (publication authority not loaded)"
        fi
    fi
    _cc_stop_rollback_timers "$rec_id"
    # Owner 2026-10-07: an UNRESOLVED conflict means the rollback could not restore the
    # whole change set. The later edit is kept (never overwritten), but the writers that
    # would apply it (nftband sync, maintenance, autoheal rebuild) must not resume on
    # their own: this is the D10 hold. The kernel is already the baseline. The operator
    # resolves the file(s) and retries the rollback, or accepts them with --abandon.
    # v1.235 audit K1-a: a baseline projection that could not be republished is an INCOMPLETE
    # rollback too (the next boot would load a projection that is not the baseline): D10 hold,
    # never "rolled-back" with rc 0.
    if [[ -n "$proj_fail" ]]; then
        cc_set status rollback-failed
        cc_set error "${proj_fail}${conflicts:+; unresolved conflicts: ${conflicts//,/, }}"
        cc_set conflicts "$conflicts"
        if [[ "$mode" == "--boot" || "$mode" == "--enable" ]]; then cc_set kernel "unchanged (${mode#--} mode: no kernel transaction)"
        else cc_set kernel "baseline restored (NFTBan tables of the applied baseline)"; fi
        cc_set at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        : > "$CC_FAILED_MARK"
        cc_unlock
        local msg="NFTBan commit-confirm rollback of apply $rec_id INCOMPLETE: ${proj_fail}; the next boot would load a projection that is not the applied baseline. NFTBan writers are held."
        logger -t nftban -p auth.crit "$msg" 2>/dev/null || true
        echo "⚠️  $msg" >&2
        echo "   Resolve: retry 'nftban firewall rollback $rec_id' (republishes the baseline projection), or accept the current state: 'nftban firewall rollback --abandon'." >&2
        return 1
    fi
    # v1.241 row 1313 (owner 2026-12-20): a file restored with other metadata than the baseline
    # (mode, owner, group, SELinux type, ACL) or whose copy failed is NOT a successful rollback:
    # same D10 hold as a conflict, with the exact difference and the repair per file. After the
    # repair, retrying the rollback re-verifies the files (a file at the baseline content is still
    # checked) and completes.
    local _meta="" _mp _md _mr _rep=""
    if [[ -s "$CC_WORK/restore-meta" ]]; then
        while IFS=$'\t' read -r _mp _md _mr; do
            [[ -n "$_mp" ]] || continue
            _meta="${_meta:+$_meta | }${_mp}: ${_md}"; _rep="${_rep}      ${_mr}"$'\n'
        done < "$CC_WORK/restore-meta"
    fi
    if [[ -n "$_meta" && -z "$conflicts" ]]; then
        cc_set status rollback-failed
        cc_set error "restored with a difference from the baseline: ${_meta}"
        cc_set restore_diff "$(cut -f1 "$CC_WORK/restore-meta" | sort -u | paste -sd, -)"
        cc_set kernel "baseline restored (NFTBan tables of the applied baseline)"
        cc_set at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        : > "$CC_FAILED_MARK"
        cc_unlock
        local mmsg="NFTBan commit-confirm rollback of apply $rec_id INCOMPLETE: kernel restored to the baseline, but restored files differ from the baseline: ${_meta}. NFTBan writers are held."
        logger -t nftban -p auth.crit "$mmsg" 2>/dev/null || true
        echo "⚠️  $mmsg" >&2
        printf '   Repair, as root:\n%s   then: nftban firewall rollback %s   (re-verifies; or accept as is: nftban firewall rollback --abandon)\n' "$_rep" "$rec_id" >&2
        return 1
    fi
    if [[ -n "$conflicts" ]]; then
        [[ -n "$_meta" ]] && echo "   Also restored with a difference from the baseline: ${_meta}" >&2
        cc_set status rollback-failed
        cc_set error "unresolved conflicts: files edited after the apply: ${conflicts//,/, }${_meta:+; restored with a difference: ${_meta}}"
        cc_set conflicts "$conflicts"
        if [[ "$mode" == "--enable" ]]; then cc_set kernel "unchanged (enable mode: no kernel transaction)"
        else cc_set kernel "baseline restored (NFTBan tables of the applied baseline)"; fi
        cc_set at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        : > "$CC_FAILED_MARK"
        cc_unlock
        local msg="NFTBan commit-confirm rollback of apply $rec_id INCOMPLETE: kernel restored to the baseline, but these files were edited after the apply and were NOT restored: ${conflicts//,/, }. NFTBan writers are held."
        logger -t nftban -p auth.crit "$msg" 2>/dev/null || true
        echo "⚠️  $msg" >&2
        echo "   Resolve: bring each file back to what you want, then 'nftban firewall rollback $rec_id' (a file equal to the baseline is no longer a conflict)," >&2
        echo "   or accept the files as they are now: 'nftban firewall rollback --abandon'." >&2
        return 1
    fi
    cc_set status rolled-back
    cc_set conflicts ""
    cc_set restore_diff ""
    cc_set error ""
    [[ -n "$(cc_get deferred)" ]] && cc_set deferred "decided by ${mode#--} after the deferral"
    cc_set at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    rm -f "$CC_FAILED_MARK"
    cc_unlock
    # 4. The daemon re-reads the restored configuration (not at boot: it starts after us);
    #    restarted by cc_rollback once the nft operations lock is released.
    [[ "$mode" != "--boot" && "$mode" != "--enable" ]] && CC_RESTART_DAEMON=1
    _cc_reset_failed_units "$rec_id"
    echo "↩️  Apply $rec_id ROLLED BACK to the applied baseline."
    echo "   Bans, unbans, stored whitelist entries and ports set before this apply or during it are kept."
    _cc_list_report
    [[ -n "$lists_note" ]] && echo "⚠️  $lists_note" >&2
    [[ -s "$CC_WORK/list-delta" ]] && logger -t nftban -p auth.warning "NFTBan commit-confirm rollback of apply $rec_id: list entries undone: $(_cc_oneline "$(_cc_list_report)")" 2>/dev/null
    return 0
}

# nftban-commit-confirm-boot.service: decide a pending apply BEFORE the daemon/timers.
# Owner D10: while a rollback has FAILED, every boot raises the alarm again (the
# other NFTBan units are held back by their condition, so this is the one that speaks).
cc_boot() {
    [[ -r "$CC_RECORD" ]] || return 0
    if [[ -e "$CC_FAILED_MARK" ]]; then
        local msg
        msg="NFTBan commit-confirm ROLLBACK FAILED for apply $(cc_get apply_id) (since $(cc_get at)); kernel: $(cc_get kernel). NFTBan units are held until recovery."
        logger -t nftban -p auth.crit "$msg" 2>/dev/null || true
        echo "❌ $msg" >&2
        cc_refuse_if_rollback_failed "boot" || true
        return 0
    fi
    [[ "$(cc_status)" == "pending" ]] || return 0
    cc_rollback "$(cc_get apply_id)" --boot
}

# Removes the hold: the name only, no link is followed. Says so and returns 1 when it is still there.
_cc_remove_hold() {
    rm -f -- "$CC_FAILED_MARK" 2>/dev/null
    [[ -e "$CC_FAILED_MARK" || -L "$CC_FAILED_MARK" ]] || return 0
    echo "ERROR: the hold could not be removed and stays: $CC_FAILED_MARK" >&2
    return 1
}
_cc_firewall_now() { local s; s="$("$CC_NFTBAN_BIN" status --brief 2>/dev/null </dev/null 9>&-)" || true; printf '%s' "${s:-UNKNOWN (not read; see: nftban status)}"; }

# A hold without a record and without a trace of an apply (lock held by the caller): the facts of the file
# go to the journal and the screen, then its name is removed. No rule, no record and no unit is changed.
_cc_abandon_no_record() {
    local facts
    facts="$(TZ=UTC LC_ALL=C stat -c '%F, owner %U:%G, mode %a, %s bytes, changed %y' -- "$CC_FAILED_MARK" 2>/dev/null)" || facts="owner, mode, size and time could not be read"
    echo "Hold: $(_cc_hold_say text no-record)."
    echo "  File: $CC_FAILED_MARK ($facts)"
    echo "  Firewall before: $(_cc_firewall_now)"
    logger -t nftban -p auth.warning "NFTBan rollback hold without a record removed by the operator: $CC_FAILED_MARK ($facts)" 2>/dev/null || true
    _cc_remove_hold || return 1
    echo "Removed. No firewall rule was changed."
    echo "  Firewall now: $(_cc_firewall_now)"
    echo "  Services that were held do not start by themselves. See: nftban status"
}

# Explicit abandon of a failed rollback (operator decision after recovery). By hand only: no unit, timer,
# repair or package script calls it (tests/rollback_hold_abandon_v1242_test.sh).
cc_abandon() {
    local id="${1:-}" kind rc=0
    [[ "$EUID" == "$(_cc_uid)" ]] || { echo "ERROR: nftban firewall rollback --abandon works only as root; nothing was changed." >&2; return 1; }
    cc_lock || { echo "ERROR: commit-confirm lock busy; nothing was changed. Try again." >&2; return 1; }
    kind="$(_cc_hold_kind)"
    case "$kind" in
        none|failed|stale) ;;
        no-record)
            if [[ -n "$id" ]]; then
                echo "REFUSED: there is no record of an apply, so the ID $id cannot be checked. Nothing was changed." >&2
                echo "  Next, as root: nftban firewall rollback --abandon" >&2
                cc_unlock; return 1
            fi
            _cc_abandon_no_record || rc=1
            cc_unlock; return "$rc" ;;
        *)
            echo "REFUSED: $(_cc_hold_say text "$kind"). The hold stays and nothing was changed." >&2
            [[ "$kind" != traces ]] || nftban_cc_hold_traces "$CC_STATE_DIR" | sed 's/^/  Found: /' >&2
            _cc_hold_way "$kind" >&2
            cc_unlock; return 1 ;;
    esac
    # v1.239: the lock-busy hold (_cc_rollback_lock_busy) is written without the lock; a confirm or
    # rollback that held it may finish afterwards and leave the record confirmed/rolled-back with the
    # marker still present. That hold is stale: clear it here, so no file has to be removed by hand.
    local st smsg; st="$(cc_status)"
    # Only a RESOLVED record makes the hold stale. A marker beside a still-pending record means the hold
    # was interrupted before its record writes: the change is live and unreverted, so the hold stays.
    if [[ "$kind" == stale ]]; then
        _cc_remove_hold || { cc_unlock; return 1; }
        cc_unlock
        _cc_stop_rollback_timers "$(cc_get apply_id)"; _cc_reset_failed_units "$(cc_get apply_id)"
        smsg="Cleared a stale rollback-failed hold for apply $(cc_get apply_id): the record shows ${st:-no status}; normal operation may resume."
        logger -t nftban -p auth.warning "$smsg" 2>/dev/null || true
        echo "$smsg"
        return 0
    fi
    if [[ "$st" != "rollback-failed" || ( -n "$id" && "$id" != "$(cc_get apply_id)" ) ]]; then
        echo "Nothing to abandon." >&2; cc_unlock; return 1
    fi
    cc_set status abandoned; cc_set at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    _cc_remove_hold || { cc_unlock; return 1; }
    cc_unlock
    # v1.241 (RC1 pre-staging O4): an abandoned apply is resolved: its remaining retry timers are stopped
    # (they used to stay armed and fire as no-ops) and the failed state of its rollback units cleared.
    _cc_stop_rollback_timers "$(cc_get apply_id)"; _cc_reset_failed_units "$(cc_get apply_id)"
    echo "Failed rollback of apply $(cc_get apply_id) abandoned by the operator; normal operation may resume."
}
