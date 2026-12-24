#!/usr/bin/env bash
# =============================================================================
# NFTBan - boot projection authority (v1.229.12 P12-FPA Phase 1)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="boot_projection"
# meta:type="library"
# meta:version="1.1.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-08-28"
# meta:description="Single authority for the NFTBan BOOT PROJECTION: the generated, persistent, early-boot executable nftables artifact that nftables.service includes. Owns its path, its DO-NOT-EDIT header, its generation from the canonical schema, and its validation. It DOES NOT substitute placeholders itself — it requires _firewall_substitute_placeholders (cmd_firewall.sh) and FAILS CLOSED when that authority is absent, because a local fallback would be the second firewall authority P12-FPA exists to remove. PHASE 1: generation and validation only. NOTHING here repoints a live boot include. v1.241: also owns the emergency ruleset E1 (nftban-emergency.nft), rendered from the same rendered candidate (ssh_ports + whitelist set blocks copied verbatim; input/forward drop, output accept, lo, established, ICMPv6 ND, DHCP client), checked with its own nft -c and published right after the projection (never ahead of it): a candidate whose E1 cannot be rendered or validated publishes nothing, so the last good E1 stays. v1.241 crash consistency: the projection and E1 carry the same generation line (# NFTBAN-GENERATION: 16 hex of the candidate sha256); boot-content loads E1 only when the generations match."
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
# v1.241: nftban_mktemp / nftban_mktemp_dir (scratch temporaries that also work from a unit,
# lib/nft_writers.sh). Idempotent; a no-op when env.sh already loaded it.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
declare -F nftban_mktemp >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/nft_writers.sh" || true

# Prevent double-loading
# Load-mark rule: lib/nft_writers.sh (the mark counts only with the functions loaded on demand).
[[ -n "${NFTBAN_BOOT_PROJECTION_LOADED:-}" ]] \
    && declare -F nftban_boot_content_state_repair >/dev/null && return 0
NFTBAN_BOOT_PROJECTION_LOADED=1
# nftban_exec_stdio_only (restorecon must not inherit the nft lock descriptors)
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
source "${BASH_SOURCE[0]%/*}/nft_writers.sh"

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

    # v1.241 row 1281 (EL10 Enforcing): from a unit, nft runs in iptables_t and may not stat or
    # open NFTBan files, so the file is read here completely and fed on stdin. An unreadable or
    # empty file is INVALID; nft never sees a partial read.
    local buf=""
    buf="$(cat -- "$file" && printf x)" || { echo "[NFTBan ERROR] $label: cannot read $file" >&2; return 1; }
    buf="${buf%x}"
    [[ -n "$buf" ]] || { echo "[NFTBan ERROR] $label: empty: $file" >&2; return 1; }
    if err=$(printf '%s' "$buf" | nft -c -f - 2>&1); then return 0; fi
    if grep -qiE 'permission|not permitted|netlink' < <(printf '%s\n' "$err" 2>/dev/null) \
       && command -v unshare >/dev/null 2>&1; then
        if err=$(printf '%s' "$buf" | unshare -rn nft -c -f - 2>&1); then return 0; fi
    fi
    if grep -qiE 'permission|not permitted|netlink' < <(printf '%s\n' "$err" 2>/dev/null); then
        echo "[NFTBan WARN] $label: nft -c could not run (privileges) — NOT validated" >&2
        return 2
    fi
    echo "[NFTBan ERROR] $label: nft -c REJECTED the ruleset:" >&2
    head -5 < <(printf '%s\n' "$err" 2>/dev/null) >&2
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

    tmp_render=$(nftban_mktemp) || return 1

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
    # v1.241 UX-13c: a directory that this account may not enter is "not read", not "missing".
    [[ -d "${f%/*}" && ! -x "${f%/*}" ]] && { echo unknown; return 0; }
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
    tmp=$(nftban_mktemp) || return 1
    nftban_boot_projection_inert_body > "$tmp"
    nftban_boot_projection_publish "$tmp" "$out" || rc=$?   # errexit-safe
    rm -f "$tmp"
    return "$rc"
}

# -----------------------------------------------------------------------------
# v1.241 BOOT-RULESET-LOAD-FAILURE (doc 21 §3, owner U-2/U-3/U-5/U-7, 2026-12-14):
# the EMERGENCY RULESET E1, nftban-emergency.nft next to the boot projection.
#
# It is NOT a second firewall authority: it is derived from the SAME rendered projection
# in the SAME publication transaction (render -> nft -c -> atomic install), and copies its
# ssh_ports and whitelist set definitions verbatim (the detected SSH-port union and the
# canonical whitelist set type), so it is exactly as current as the projection.
# nftban-boot-content loads it only when the projection did not install the NFTBan base
# chains (switch on, no bypass). Contents (per family, ip and ip6 tables, one nft -f
# transaction that replaces only the NFTBan tables; foreign tables are untouched):
#   input   hook input policy drop: lo, ICMPv6 ND (ip6), DHCP client, established/related,
#           invalid drop, whitelist (permanent + session, loaded by boot-content), SSH ports,
#           ICMP errors. Marker: rule comment "nftban:emergency" (the validator's E1 check).
#   forward hook forward policy drop: established/related only (U-3), tagged "nftban:fwd:ct".
#   output  hook output policy accept.
# Not in E1: bans/feeds, public service ports (U-2), forwarding (U-3).
#
# SELinux: E1 is never read by nftables.service (only streamed by the boot-content shell
# to `nft -f -`), so it keeps the directory's nftban_conf_t; the narrow
# nftban_nftables_conf_t rule for nftban-boot.nft is unchanged.
# -----------------------------------------------------------------------------
NFTBAN_BOOT_EMERGENCY_MARKER='nftban:emergency'

nftban_boot_emergency_path() { printf '%s/nftban-emergency.nft' "$(nftban_boot_projection_dir)"; }

nftban_boot_emergency_header() {
    cat <<'HDR'
# NFTBAN GENERATED EMERGENCY RULESET (E1)
# Owner: NFTBan
# Lifecycle: loaded only by nftban-boot-content when the boot projection did not load
# Source: the boot projection published with it (same render, same transaction)
# DO NOT EDIT
HDR
}

# v1.241 E1 crash consistency: the projection and E1 rendered from one candidate carry the SAME
# generation line. They are two files published one after the other; a crash or a failure
# between the two renames leaves a new projection next to the previous E1 (which may admit an
# obsolete SSH port). Boot-content loads E1 only when its generation equals the projection's.
NFTBAN_BOOT_GENERATION_PREFIX='# NFTBAN-GENERATION: '
# nftban_boot_generation <rendered>: 16 hex of the candidate's sha256 (deterministic: the same
# candidate always gets the same id, so a byte-identical re-publication stays identical).
nftban_boot_generation() {
    local h
    h="$(sha256sum < "$1")" || return 1   # sha256sum reads to EOF: no EPIPE
    printf '%s' "${h:0:16}"
}

# _nftban_boot_extract_set <rendered> <family> <set>: prints the `set <set> { ... }` block of
# `table <family> nftban` verbatim (rc=1 when absent). Braces are counted outside quoted
# strings and comments.
_nftban_boot_extract_set() {
    awk -v fam="$2" -v name="$3" '
        function clean(s) { gsub(/"[^"]*"/, "", s); sub(/#.*/, "", s); return s }
        function delta(s,   o, c) { o = gsub(/\{/, "{", s); c = gsub(/\}/, "}", s); return o - c }
        { c = clean($0) }
        !intable && c ~ ("^[[:space:]]*table[[:space:]]+" fam "[[:space:]]+nftban[[:space:]]*[{]") {
            d = delta(c); if (d > 0) { intable = 1; depth = d }; next
        }
        intable {
            if (!inset && depth == 1 && c ~ ("^[[:space:]]*set[[:space:]]+" name "[[:space:]]*[{]")) { inset = 1 }
            if (inset) print
            depth += delta(c)
            if (inset && depth == 1) { found = 1; exit }
            if (depth <= 0) intable = 0
        }
        END { exit (found ? 0 : 1) }' "$1"
}

# nftban_boot_emergency_render <rendered_projection> <output>: rc=1 (nothing usable written)
# when either family lacks its ssh_ports or whitelist set.
nftban_boot_emergency_render() {  # <rendered> <out> [generation]
    local rendered="$1" out="$2" gen="${3:-}" fam wl saddr ssh_blk wl_blk
    {
        echo '#!/usr/sbin/nft -f'
        nftban_boot_emergency_header
        [[ -n "$gen" ]] && printf '%s%s\n' "$NFTBAN_BOOT_GENERATION_PREFIX" "$gen"
        for fam in ip ip6; do
            if [[ "$fam" == ip ]]; then wl=whitelist_ipv4; saddr="ip saddr"; else wl=whitelist_ipv6; saddr="ip6 saddr"; fi
            ssh_blk="$(_nftban_boot_extract_set "$rendered" "$fam" ssh_ports)" || { echo "[NFTBan ERROR] emergency ruleset: no ssh_ports set in the $fam projection" >&2; return 1; }
            wl_blk="$(_nftban_boot_extract_set "$rendered" "$fam" "$wl")" || { echo "[NFTBan ERROR] emergency ruleset: no $wl set in the $fam projection" >&2; return 1; }
            printf 'table %s nftban { }\ndelete table %s nftban\n' "$fam" "$fam"
            printf 'table %s nftban {\n%s\n%s\n' "$fam" "$ssh_blk" "$wl_blk"
            printf '    chain input {\n        type filter hook input priority 0; policy drop;\n'
            printf '        iif "lo" accept comment "%s"\n' "$NFTBAN_BOOT_EMERGENCY_MARKER"
            if [[ "$fam" == ip6 ]]; then
                printf '        icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert, nd-router-solicit, nd-router-advert, packet-too-big, destination-unreachable, time-exceeded, parameter-problem } accept\n'
                printf '        udp sport 547 udp dport 546 accept comment "DHCPv6 client"\n'
            else
                printf '        udp sport 67 udp dport 68 accept comment "DHCPv4 client"\n'
            fi
            printf '        ct state established,related accept\n        ct state invalid drop\n'
            printf '        %s @%s accept\n        tcp dport @ssh_ports accept\n' "$saddr" "$wl"
            [[ "$fam" == ip ]] && printf '        icmp type { destination-unreachable, time-exceeded } accept\n'
            printf '    }\n'
            # Row 1309: the forward rule carries the template's owner tag, or the upgrade consent
            # gate (nftban_forward_unmanaged_rules) reads it as a hand-added rule and stops.
            printf '    chain forward {\n        type filter hook forward priority 0; policy drop;\n        ct state established,related accept comment "nftban:fwd:ct"\n    }\n'
            printf '    chain output {\n        type filter hook output priority 0; policy accept;\n    }\n}\n'
        done
    } > "$out"
}

# _nftban_boot_emergency_install <tmp> <out>: atomic rename in the same directory, mode 0640
# root:nftban like the projection, default SELinux context of the path.
_nftban_boot_emergency_install() {
    chmod 640 "$1" 2>/dev/null || true
    chown root:nftban "$1" 2>/dev/null || true
    mv -f -- "$1" "$2" || { echo "[NFTBan ERROR] emergency ruleset: publication to $2 failed" >&2; return 1; }
    # No inherited nft lock descriptor (FD-LEAK-NFT-OPS-LOCK): the caller holds it.
    command -v restorecon >/dev/null 2>&1 && nftban_exec_stdio_only restorecon -F "$2" 2>/dev/null
    return 0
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

    # 3. header + rendered schema (the schema keeps its own #! line first), with the
    #    generation shared with E1 (v1.241 crash consistency).
    local gen
    gen="$(nftban_boot_generation "$tmp_render")" || { echo "[NFTBan ERROR] boot projection: generation id could not be computed" >&2; return 1; }
    {
        head -1 "$tmp_render"
        nftban_boot_projection_header
        printf '%s%s\n' "$NFTBAN_BOOT_GENERATION_PREFIX" "$gen"
        tail -n +2 "$tmp_render"
    } > "$tmp_out"

    # 3b. v1.241: the emergency ruleset E1 from the same rendered candidate (not for an inert
    #     projection). Rendered and validated BEFORE anything is published; published together
    #     with the projection, E1 first. If E1 cannot be produced, NOTHING is published.
    local e1_out="" e1_tmp="" e1rc=0
    if ! grep -qxF -- "$NFTBAN_BOOT_PROJECTION_INERT_MARKER" "$tmp_render" 2>/dev/null; then
        e1_out="${out_dir}/nftban-emergency.nft"
        e1_tmp=$(mktemp "${e1_out}.tmp.XXXXXX") || return 1
        # shellcheck disable=SC2064  # expand the paths now, on purpose
        trap "rm -f '$tmp_out' '$e1_tmp'; trap - RETURN" RETURN
        if ! nftban_boot_emergency_render "$tmp_render" "$e1_tmp" "$gen"; then
            echo "[NFTBan ERROR] boot projection: emergency ruleset could not be rendered — nothing published" >&2
            return 1
        fi
        nftban_boot_projection_validate "$e1_tmp" "candidate emergency ruleset"; e1rc=$?
        case "$e1rc" in
            0) : ;;
            2)  # same contract as the projection: UNKNOWN may only preserve an identical artifact
                if [[ -s "$e1_out" ]] && cmp -s "$e1_tmp" "$e1_out"; then
                    rm -f "$e1_tmp"; e1_tmp=""
                else
                    echo "[NFTBan ERROR] boot projection: emergency ruleset validity could NOT be established — REFUSING to publish" >&2
                    return 1
                fi ;;
            *) echo "[NFTBan ERROR] boot projection: emergency ruleset REJECTED — nothing published" >&2; return 1 ;;
        esac
    fi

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
            if [[ -n "$e1_tmp" && "$stage" != "--stage" ]]; then
                _nftban_boot_emergency_install "$e1_tmp" "$e1_out" || return 1
            fi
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
    # E1 was rendered and validated above (nothing is staged if it cannot be produced); a
    # staging never installs it.
    if [[ "$stage" == "--stage" ]]; then
        mv -f -- "$tmp_out" "$out" || { echo "[NFTBan ERROR] boot projection: cannot stage the candidate at $out" >&2; return 1; }
        [[ -n "$e1_tmp" ]] && rm -f "$e1_tmp"
        trap - RETURN
        return 0
    fi
    # Order: the projection first, then E1. E1 is never newer than the published
    # projection: if the projection fails, nothing changes; if E1's install then fails,
    # the previous E1 (from the previously published candidate) stays and this returns 1.
    if ! _firewall_publish_conf "$tmp_out" "$out"; then
        echo "[NFTBan ERROR] boot projection: publication failed — existing projection and emergency ruleset preserved" >&2
        return 1
    fi
    if [[ -n "$e1_tmp" ]]; then
        _nftban_boot_emergency_install "$e1_tmp" "$e1_out" || { echo "[NFTBan ERROR] boot projection: published, but the emergency ruleset publication failed — the previous emergency ruleset stays" >&2; return 1; }
    fi
    trap - RETURN
    return 0
}

# -----------------------------------------------------------------------------
# nftban_boot_content_state_repair [quiet]
# v1.241 BUG-HEALTH-FIX-CHOWNS-ROOT-BOOT-CONTENT-STATE. /run/nftban/boot-content.state is written
# by root at boot (install/helpers/nftban-boot-early.sh record()); the validator trusts it only as
# a root-owned regular file (internal/validator/boot_content.go readBootContentState), otherwise
# VAL-BOOT-002 and every rebuild ends FAILED until a reboot. `health fix` before v1.241 re-owned
# it to the service account. A chown back would launder content that account could have changed,
# and removing it would read as "no outcome recorded" and could hide a real content-failed. So the
# untrusted record is REPLACED by a root-written one that claims nothing: outcome=content-failed,
# which makes the validator require positive kernel evidence (every durable ban element present)
# before it passes. Only the validator reads this file.
# Nothing happens when the file is absent or already a regular file owned by the trusted uid.
# Write safety in the service-account-owned directory: the new record is created with O_EXCL
# (noclobber) and written through that same open, then renamed over the old entry. A name swapped
# in between ends as a non-root file or a symlink there, which the validator refuses: fail closed.
# v1.241 FS-RUN-ROOT: the record moved to the root-only /run/nftban-writers (same dir as the boot
# helper). The validator no longer reads the old /run/nftban record, and an absent or untrusted
# record already falls back to the kernel comparison, so this repair is defence in depth only; the
# old /run/nftban file is never touched (no chown, no delete, no replace).
# Tests: NFTBAN_BOOT_STATE_DIR (same override as the boot helper), NFTBAN_BOOT_STATE_TRUST_UID.
# Returns 0 when nothing was needed or the record was replaced, 1 when the replace failed.
# -----------------------------------------------------------------------------
nftban_boot_content_state_repair() {
    local quiet="${1:-}" dir="${NFTBAN_BOOT_STATE_DIR:-/run/nftban-writers}" trust="${NFTBAN_BOOT_STATE_TRUST_UID:-0}" f u tmp
    f="$dir/boot-content.state"
    [[ -e "$f" || -L "$f" ]] || return 0
    if [[ -f "$f" && ! -L "$f" ]]; then
        u=$(stat -c '%u' -- "$f" 2>/dev/null) || u=""
        [[ "$u" == "$trust" ]] && return 0
    fi
    tmp="$dir/.boot-content.state.repair.$$.${RANDOM}${RANDOM}"
    if ! ( set -C; umask 022
           { echo "outcome=content-failed"
             echo "at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
             echo "monotonic_us=$(awk '{printf "%d", $1*1000000}' /proc/uptime 2>/dev/null)"
             echo "detail=recorded outcome not trusted: the file was not a root-owned regular file (re-owned by health fix before v1.241); restoration is re-verified against the kernel"
           } > "$tmp" ) 2>/dev/null || ! mv -f -- "$tmp" "$f" 2>/dev/null; then
        rm -f -- "$tmp" 2>/dev/null
        echo "  ⚠ $f is not a root-owned regular file and could not be replaced: the validator reports VAL-BOOT-002 until a reboot" >&2
        return 1
    fi
    [[ "$quiet" == quiet ]] || echo "  ✓ $f was not root-owned: replaced by a root record; restoration is re-verified against the kernel"
    return 0
}
