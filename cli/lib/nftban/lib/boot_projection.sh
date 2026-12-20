#!/usr/bin/env bash
# =============================================================================
# NFTBan - boot projection authority (v1.229.12 P12-FPA Phase 1)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="boot_projection"
# meta:type="library"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-08-28"
# meta:description="Single authority for the NFTBan BOOT PROJECTION: the generated, persistent, early-boot executable nftables artifact that nftables.service includes. Owns its path, its DO-NOT-EDIT header, its generation from the canonical schema, and its validation. It DOES NOT substitute placeholders itself — it requires _firewall_substitute_placeholders (cmd_firewall.sh) and FAILS CLOSED when that authority is absent, because a local fallback would be the second firewall authority P12-FPA exists to remove. PHASE 1: generation and validation only. NOTHING here repoints a live boot include."
# meta:input="canonical schema (nftables.conf.tpl); _firewall_substitute_placeholders"
# meta:output="validated boot projection at the requested path"
# meta:depends="bash,nft,mktemp,mv"
# meta:inventory.files="/etc/nftban/generated/nftban-boot.nft"
# meta:inventory.binaries="nft,mktemp,mv"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root (writes under /etc/nftban)"
# =============================================================================

# Prevent double-loading
[[ -n "${NFTBAN_BOOT_PROJECTION_LOADED:-}" ]] && return 0
NFTBAN_BOOT_PROJECTION_LOADED=1

# -----------------------------------------------------------------------------
# PATH AUTHORITY.
#
# /etc/nftban/generated/ is a DELIBERATE FHS EXCEPTION, frozen by owner ruling
# 2026-08-28. nftables.service may run BEFORE a separate /var is mounted on
# Debian-family systems (DefaultDependencies=no, ordered only after -.mount), so
# the boot projection must live on the root filesystem. DO NOT "fix" this by
# moving it to /var/lib without first changing and PROVING the nftables.service
# mount-order contract — a projection that can be missing at boot is a worse
# defect than an FHS placement exception.
#
# This is NOT a configuration file. It is generated executable state.
# -----------------------------------------------------------------------------
nftban_boot_projection_dir()  { printf '%s/generated' "${NFTBAN_CONFIG_DIR:-/etc/nftban}"; }
nftban_boot_projection_path() { printf '%s/nftban-boot.nft' "$(nftban_boot_projection_dir)"; }

# -----------------------------------------------------------------------------
# HEADER AUTHORITY (frozen).
#
# Deliberately carries NO timestamp and NO hostname: the projection must be
# byte-reproducible from the same inputs, or drift detection cannot tell a
# regeneration from a modification.
# -----------------------------------------------------------------------------
nftban_boot_projection_header() {
    cat <<'HDR'
# NFTBAN GENERATED BOOT PROJECTION
# Owner: NFTBan
# Lifecycle: persistent early-boot nftables projection
# Source: canonical NFTBan firewall schema + effective configuration
# DO NOT EDIT
# Operator overrides belong in /etc/nftban/conf.d/*.conf.local
HDR
}

# -----------------------------------------------------------------------------
# nftban_boot_projection_validate <file> [label]
#
# nft -c parses without committing. On an unprivileged host nft still opens
# netlink, so retry inside a user+net namespace. A privilege failure is
# reported as UNKNOWN (rc=2), never as success: an unrunnable check is not a
# passed check.
#   rc=0 valid · rc=1 INVALID · rc=2 UNKNOWN (could not be checked)
# -----------------------------------------------------------------------------
nftban_boot_projection_validate() {
    local file="$1" label="${2:-boot projection}" err=""
    [[ -f "$file" ]] || { echo "[NFTBan ERROR] $label: not found: $file" >&2; return 1; }
    command -v nft >/dev/null 2>&1 || { echo "[NFTBan WARN] $label: nft absent — NOT validated" >&2; return 2; }

    if err=$(nft -c -f "$file" 2>&1); then return 0; fi
    if grep -qiE 'permission|not permitted|netlink|Operation not' <<<"$err" \
       && command -v unshare >/dev/null 2>&1; then
        if err=$(unshare -rn nft -c -f "$file" 2>&1); then return 0; fi
    fi
    if grep -qiE 'permission|not permitted|netlink|Operation not' <<<"$err"; then
        echo "[NFTBan WARN] $label: nft -c could not run (privileges) — NOT validated" >&2
        return 2
    fi
    echo "[NFTBan ERROR] $label: nft -c REJECTED the ruleset:" >&2
    head -5 <<<"$err" >&2
    return 1
}

# -----------------------------------------------------------------------------
# nftban_boot_projection_generate <canonical_schema> <output_path>
#
# TRANSACTION ORDER (frozen): render -> assert fully rendered -> nft -c ->
# abort on error -> install atomically. The output path is only ever written by
# an atomic rename, so a reader (including nftables.service mid-boot) sees
# either the previous projection or the new one, never a partial file.
#
# FAIL-CLOSED on a missing render authority. Substituting here instead would
# create exactly the duplicated firewall authority this lane exists to remove,
# and scripts/ci/check-firewall-projection-authority.sh P2 fails the build for it.
# -----------------------------------------------------------------------------
#
# v1.234 R-11 (BUG-BOOT-PROJECTION-CARRIES-ONLY-TEMPLATE-PORTS): the render now
# ALSO completes the service-port sets through _firewall_complete_service_ports —
# the SAME effective-port authority `firewall rebuild` uses (nftban-core ports
# render-effective = ports.d + enabled panels + the SSH safeguard + the configured
# inbound floor). Before this, the projection carried the template literals
# `{ __SSH_PORT__, 80, 443 }`, so every boot came up with the panel/service ports
# CLOSED until the daemon's delayed auto-sync, and an administrator's removal of
# 80/443 was reversed at every boot. There is NO template fallback: if the
# effective ports cannot be rendered, nothing is published.
# -----------------------------------------------------------------------------
nftban_boot_projection_generate() {
    local schema="$1" out="$2"
    local tmp_render rc

    if [[ ! -f "$schema" ]]; then
        echo "[NFTBan ERROR] boot projection: canonical schema not found: $schema" >&2
        return 1
    fi
    local fn
    for fn in _firewall_substitute_placeholders _firewall_publish_conf _firewall_complete_service_ports; do
        declare -F "$fn" >/dev/null 2>&1 && continue
        echo "[NFTBan ERROR] boot projection: required authority $fn is NOT loaded." >&2
        echo "[NFTBan ERROR]   Source the firewall command file first. This function MUST NOT re-derive" >&2
        echo "[NFTBan ERROR]   placeholder substitution, service-port completion or SELinux-aware publication —" >&2
        echo "[NFTBan ERROR]   a second path is the duplicated firewall authority P12-FPA exists to remove." >&2
        return 1
    done

    tmp_render=$(mktemp) || return 1

    # 1. render through the single substitution authority
    if ! _firewall_substitute_placeholders "$schema" "$tmp_render"; then
        echo "[NFTBan ERROR] boot projection: render failed — existing projection preserved" >&2
        rm -f "$tmp_render"
        return 1
    fi
    # 1b. complete the service-port sets through the single effective-port authority
    if ! _firewall_complete_service_ports "$tmp_render"; then
        echo "[NFTBan ERROR] boot projection: effective service ports could not be rendered — existing projection preserved (no template fallback)" >&2
        rm -f "$tmp_render"
        return 1
    fi

    nftban_boot_projection_publish "$tmp_render" "$out"; rc=$?
    rm -f "$tmp_render"
    return "$rc"
}

# -----------------------------------------------------------------------------
# v1.235 row 486 (owner U1, 2026-10-06): while NFTBan is DISABLED the boot
# projection is INERT: it defines no table, so the operator's nftables.service
# loads its own rules at boot and no NFTBan rule. The distro config and
# nftables.service are never touched (owner: NFTBan's disable does not change
# another manager's service or boot enablement). `nftban enable` re-publishes
# the active projection through the normal render path.
#
# The header stays FROZEN and byte-identical; the state lives in the body as one
# exact marker line that status/health read. An ACTIVE projection carries no
# marker (unchanged since v1.234). The same body ships as
# /usr/lib/nftban/data/nftban-boot-inert.nft for the per-boot emergency bypass
# (kernel parameter nftban=disabled; nftban-boot-bypass.service).
# -----------------------------------------------------------------------------
NFTBAN_BOOT_PROJECTION_INERT_MARKER='# NFTBAN-PROJECTION-STATE: inert'

nftban_boot_projection_inert_body() {
    printf '%s\n' '#!/usr/sbin/nft -f' \
        "$NFTBAN_BOOT_PROJECTION_INERT_MARKER" \
        '# NFTBan is disabled (or bypassed for this boot): no NFTBan table is defined.' \
        '# Foreign rules loaded by the distro nftables.service are not affected.'
}

# nftban_boot_projection_state [file] -> active | inert | missing | unknown
nftban_boot_projection_state() {
    local f="${1:-$(nftban_boot_projection_path)}"
    [[ -e "$f" ]] || { echo missing; return 0; }
    [[ -r "$f" ]] || { echo unknown; return 0; }
    if grep -qxF -- "$NFTBAN_BOOT_PROJECTION_INERT_MARKER" "$f" 2>/dev/null; then echo inert; return 0; fi
    if grep -qE '^[[:space:]]*table[[:space:]]+(ip|ip6)[[:space:]]+nftban([[:space:]]|\{|$)' "$f" 2>/dev/null; then echo active; return 0; fi
    echo unknown
}

# nftban_boot_projection_publish_inert [output_path]
# Same publication transaction as an active projection (header, nft -c, atomic
# SELinux-aware install). Only the body differs.
nftban_boot_projection_publish_inert() {
    local out="${1:-$(nftban_boot_projection_path)}" tmp rc=0
    tmp=$(mktemp) || return 1
    nftban_boot_projection_inert_body > "$tmp"
    nftban_boot_projection_publish "$tmp" "$out" || rc=$?   # errexit-safe
    rm -f "$tmp"
    return "$rc"
}

# -----------------------------------------------------------------------------
# nftban_boot_projection_publish <rendered_ruleset> <output_path>
#
# Steps 2-5 of the frozen transaction order, for a ruleset that is ALREADY fully
# rendered by the render authorities (substitution + service-port completion):
# assert fully rendered -> header -> nft -c -> atomic publication.
#
# v1.234 R-11: `firewall rebuild` calls this with the exact file it has just
# validated and loaded, so the boot projection carries the same effective state
# the kernel was given — one render, two consumers, no second render path. It
# never renders and never loads.
# -----------------------------------------------------------------------------
nftban_boot_projection_publish() {  # <rendered> <out> [--stage]
    # --stage (v1.241 row 1316): <out> is the commit-confirm STAGING copy in the state
    # directory, not the boot authority. It is rendered and validated exactly as below; only
    # the final install differs (see step 5).
    local rendered="$1" out="$2" stage="${3:-}"
    local out_dir tmp_out rc

    if [[ ! -s "$rendered" ]]; then
        echo "[NFTBan ERROR] boot projection: rendered ruleset not found or empty: $rendered" >&2
        return 1
    fi
    if ! declare -F _firewall_publish_conf >/dev/null 2>&1; then
        echo "[NFTBan ERROR] boot projection: required authority _firewall_publish_conf is NOT loaded." >&2
        return 1
    fi

    out_dir="$(dirname "$out")"
    if [[ ! -d "$out_dir" ]]; then
        mkdir -p "$out_dir" || { echo "[NFTBan ERROR] boot projection: cannot create $out_dir" >&2; return 1; }
    fi
    [[ -w "$out_dir" ]] || { echo "[NFTBan ERROR] boot projection: not writable: $out_dir" >&2; return 1; }

    tmp_out=$(mktemp "${out}.tmp.XXXXXX") || return 1
    # shellcheck disable=SC2064  # expand the path now, on purpose
    # Self-clearing: a RETURN trap outlives the function that set it, and this one
    # is reached from inside `firewall rebuild`, whose later returns must not keep
    # firing it. The CALLER's rendered file is never removed here.
    trap "rm -f '$tmp_out'; trap - RETURN" RETURN
    local tmp_render="$rendered"

    # 2. a partially rendered projection must never reach disk: nft would reject
    #    __CT_LIMIT_SSH__ at boot and the host would come up with no NFTBan table.
    local leftover
    leftover=$(grep -oE '__[A-Z0-9_]+__' "$tmp_render" | sort -u | tr '\n' ' ')
    if [[ -n "${leftover// /}" ]]; then
        echo "[NFTBan ERROR] boot projection: unrendered placeholders remain: ${leftover% }" >&2
        return 1
    fi

    # 3. header + rendered schema (the schema keeps its own #! line first)
    {
        head -1 "$tmp_render"
        nftban_boot_projection_header
        tail -n +2 "$tmp_render"
    } > "$tmp_out"

    # 4. validate BEFORE install
    nftban_boot_projection_validate "$tmp_out" "candidate boot projection"; rc=$?
    case "$rc" in
        0) : ;;
        2)
            # ⛔ UNKNOWN MUST NOT AUTHORIZE NEW BOOT AUTHORITY.
            #
            # The publication contract is:
            #   rc=0  valid                        -> publication PERMITTED
            #   rc=1  invalid                      -> publication FORBIDDEN
            #   rc=2  validity CANNOT BE ESTABLISHED
            #           existing == candidate      -> no mutation required, no-op OK
            #           existing != candidate      -> publication FORBIDDEN
            #           existing absent            -> publication FORBIDDEN
            #
            # UNKNOWN may PRESERVE an already-established identical artifact. It may
            # never CREATE or CHANGE one. "No previous projection exists" does not
            # make an unverified candidate safe -- it only means there is nothing to
            # compare it against, which is strictly less evidence, not more.
            #
            # MEASURED FAIL-OPEN, v1.229.13 Lane 3B. This branch previously installed
            # unconditionally with a warning. Where `nft -c` cannot run at all -- nft
            # not installed, which is the CI runner -- EVERY candidate is UNKNOWN, so
            # a syntactically INVALID projection silently replaced a known-good one.
            # Reproduced exactly: forcing this rc turned fpa_render_boot from
            # pass=12 fail=0 into pass=10 fail=2 on the two CI messages verbatim.
            #
            # This matters more after the distro include is repointed at this
            # artifact (Lane 3D): today the legacy include still cushions a bad
            # projection; afterwards this path is boot-critical.
            if [[ ! -s "$out" ]]; then
                echo "[NFTBan ERROR] boot projection: validity could NOT be established and there is NO existing projection — REFUSING to publish" >&2
                echo "[NFTBan ERROR]   an unverified artifact must not become the boot authority" >&2
                echo "[NFTBan ERROR]   install nftables (nft) so the candidate can be checked" >&2
                return 1
            fi
            if ! cmp -s "$tmp_out" "$out"; then
                echo "[NFTBan ERROR] boot projection: validity could NOT be established and the candidate DIFFERS from the existing projection — REFUSING to replace it" >&2
                echo "[NFTBan ERROR]   existing: $out" >&2
                echo "[NFTBan ERROR]   install nftables (nft) so the candidate can be checked, or remove the existing projection deliberately" >&2
                return 1
            fi
            echo "[NFTBan WARN] boot projection: validity could NOT be established, but the candidate is BYTE-IDENTICAL to the existing projection — nothing to publish" >&2
            trap - RETURN; rm -f "$tmp_out"; return 0
            ;;
        *) echo "[NFTBan ERROR] boot projection: candidate REJECTED — existing projection preserved" >&2; return 1 ;;
    esac

    # 5. atomic install THROUGH the existing publication authority.
    #
    # ⛔ DO NOT REPLACE THIS WITH `mv`. A rename PRESERVES the source file's SELinux
    # type, so a projection published by a bare mv carries nftban_conf_t — which the
    # distro nftables.service (nft in iptables_t) is NOT allowed to read. It fails at
    # boot with a misleading "File not found", the FAILED_NO_FIREWALL class proven on
    # Rocky 9.7. _firewall_publish_conf() owns the mv + mode + ownership + restorecon
    # and verifies the resulting type is nftban_nftables_conf_t.
    #
    # Row 1316: a STAGING copy is not the boot authority and lives in the state directory,
    # whose type is not nftban_nftables_conf_t, so that verification refused EVERY staging on
    # EL with the NFTBan SELinux module (the pending apply then printed no apply ID and could
    # never be confirmed). The boot type is asserted where the boot path is written: confirm
    # publishes the staged copy through _firewall_publish_conf (cc_commit_projection).
    if [[ "$stage" == "--stage" ]]; then
        mv -f -- "$tmp_out" "$out" || { echo "[NFTBan ERROR] boot projection: cannot stage the candidate at $out" >&2; return 1; }
        trap - RETURN
        return 0
    fi
    if ! _firewall_publish_conf "$tmp_out" "$out"; then
        echo "[NFTBan ERROR] boot projection: publication failed — existing projection preserved" >&2
        return 1
    fi
    trap - RETURN
    return 0
}
