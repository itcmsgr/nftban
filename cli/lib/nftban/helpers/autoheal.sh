#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="autoheal"
# meta:type="helper"
# meta:version="1.78.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="Automatically fixes common configuration issues using FHS spec"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""

set -Eeuo pipefail
IFS=$'\n\t'

# Bootstrap paths
: "${NFTBAN_CONFIG_DIR:=/etc/nftban}"
: "${NFTBAN_DATA_DIR:=/var/lib/nftban}"

# Source central config for canonical paths (NO HARDCODED FALLBACKS)
# shellcheck source=/etc/nftban/nftban.conf
source "${NFTBAN_CONFIG_DIR}/nftban.conf" 2>/dev/null || true

# v1.236: direct nft writes go through the write boundary.
# shellcheck source=/usr/lib/nftban/lib/nft_writers.sh
source "${BASH_SOURCE[0]%/*}/../lib/nft_writers.sh"

# CRITICAL: Load FHS spec - single source of truth for directory structure
# shellcheck source=/usr/lib/nftban/core/nftban_fhs_spec.sh
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_fhs_spec.sh" ]]; then
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_fhs_spec.sh" || return 1
else
    echo "[AUTOHEAL] ERROR: FHS spec not found - cannot proceed" >&2
    exit 1
fi

# Colors for output
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly RED='\033[0;31m'
readonly NC='\033[0m'

log_info() {
    echo -e "${GREEN}[AUTOHEAL]${NC} $*"
}

log_warn() {
    echo -e "${YELLOW}[AUTOHEAL]${NC} $*"
}

log_error() {
    echo -e "${RED}[AUTOHEAL]${NC} $*"
}

# v1.241 FS-NOFOLLOW-001 (D13/D14): _ah_as_dir_owner DIR COMMAND...
# Runs COMMAND as the account that owns DIR, so root writes nothing by name in a directory that
# another account can change. Returns 3 when this process may not switch account (EL maintenance unit).
_ah_as_dir_owner() {
    local ids
    ids="$(stat -c '%u %U' -- "$1" 2>/dev/null)" || return 1
    shift
    if [ "${ids%% *}" = "$EUID" ]; then (cd / && "$@"); return; fi
    runuser -u "${ids#* }" -- true >/dev/null 2>&1 </dev/null || return 3
    (cd / && runuser -u "${ids#* }" -- "$@")
}

# Check if running as root
if [ "$(id -u)" -ne 0 ]; then
    log_error "PolicyKit/polkit authorization failed or insufficient privileges"
    exit 1
fi

log_info "Starting NFTBan Auto-Heal..."

# =============================================================================
# 1. Verify and create all FHS directories FROM SPEC (single source of truth)
# =============================================================================
log_info "Checking FHS directory structure from specification..."

# Use the FHS spec (already loaded above) - iterate through ALL defined paths
fixed_dirs=0
for path in "${!NFTBAN_FHS_DIRECTORIES[@]}"; do
    spec="${NFTBAN_FHS_DIRECTORIES[$path]}"

    # Parse spec: mode|owner|group|description
    IFS='|' read -r exp_mode exp_owner exp_group _description <<< "$spec"

    # Create directory if missing
    if [ ! -d "$path" ]; then
        install -d -o "$exp_owner" -g "$exp_group" -m "$exp_mode" "$path" 2>/dev/null || {
            log_warn "Failed to create: $path"
            continue
        }
        log_info "Created missing directory: $path"
        # v1.19.20 FIX
        ((fixed_dirs++)) || true
    fi
done

log_info "FHS directory check complete ($fixed_dirs directories created)"

# =============================================================================
# 2. Fix permissions FROM FHS SPEC (single source of truth)
# =============================================================================
log_info "Fixing permissions from FHS specification..."

fixed_perms=0
for path in "${!NFTBAN_FHS_DIRECTORIES[@]}"; do
    spec="${NFTBAN_FHS_DIRECTORIES[$path]}"

    # Parse spec: mode|owner|group|description
    IFS='|' read -r exp_mode exp_owner exp_group _description <<< "$spec"

    # Skip if directory doesn't exist
    [ ! -d "$path" ] && continue

    # Get actual values
    act_mode=$(stat -c "%a" "$path" 2>/dev/null || echo "000")
    act_owner=$(stat -c "%U" "$path" 2>/dev/null || echo "nobody")
    act_group=$(stat -c "%G" "$path" 2>/dev/null || echo "nogroup")

    # Normalize expected mode (strip leading 0)
    exp_mode_norm="${exp_mode#0}"

    # Fix ownership if wrong
    # v1.19.26: Check if user/group exist before chown to avoid silent failures
    if [ "$act_owner" != "$exp_owner" ] || [ "$act_group" != "$exp_group" ]; then
        # Verify user exists (skip if not - e.g., suricata user on non-Suricata systems)
        if id "$exp_owner" &>/dev/null || [ "$exp_owner" = "root" ]; then
            if getent group "$exp_group" &>/dev/null; then
                chown "$exp_owner:$exp_group" "$path" 2>/dev/null && {
                    log_info "Fixed ownership: $path → $exp_owner:$exp_group"
                    ((fixed_perms++)) || true
                }
            else
                log_warn "Group '$exp_group' does not exist, skipping ownership fix for $path"
            fi
        else
            log_warn "User '$exp_owner' does not exist, skipping ownership fix for $path"
        fi
    fi

    # Fix permissions if wrong
    if [ "$act_mode" != "$exp_mode_norm" ]; then
        # v1.19.26: Remove ACLs first - ACL mask can override chmod and prevent fixes
        if getfacl "$path" 2>/dev/null | grep -q "^mask::"; then
            setfacl -b "$path" 2>/dev/null || true
            log_info "Removed ACL from $path (was blocking chmod)"
        fi
        chmod "$exp_mode" "$path" 2>/dev/null && {
            log_info "Fixed permissions: $path → $exp_mode_norm"
            ((fixed_perms++)) || true
        }
    fi
done

log_info "Permission fixes complete ($fixed_perms items fixed)"

# Additional file-level fixes not in FHS spec (which only covers directories)
# =============================================================================
# CRITICAL: Fix config file permissions (BUG-001)
# =============================================================================
# DEB packaging creates /etc/nftban/nftban.conf with group 'root'
# but nftban user needs to read it for queue processor and other services.
log_info "Fixing config file permissions..."
if [ -f "${NFTBAN_CONFIG_DIR}/nftban.conf" ]; then
    conf_group=$(stat -c "%G" "${NFTBAN_CONFIG_DIR}/nftban.conf" 2>/dev/null || echo "root")
    if [ "$conf_group" != "nftban" ]; then
        chgrp nftban "${NFTBAN_CONFIG_DIR}/nftban.conf" 2>/dev/null || true
        chmod 640 "${NFTBAN_CONFIG_DIR}/nftban.conf" 2>/dev/null || true
        log_info "✅ Fixed ${NFTBAN_CONFIG_DIR}/nftban.conf (group root → nftban, mode 640)"
    fi
fi
# v1.240 (PERF-AUTOHEAL-UNCONDITIONAL-CHMOD-DAEMON-RELOAD-DUPLICATE-HEALTH-EVERY-PASS): the
# conf.d/*.conf, /usr/lib/nftban *.sh + bin/, /var/lib/nftban file (state/ + feeds/ pruned, the
# generated state policy) and nftban-core CAP_NET_ADMIN repairs that stood here are done by
# `nftban permissions enforce` below (core/nftban_permissions.sh perms_enforce_etc_files,
# perms_enforce_lib_files, perms_enforce_var_files), which runs later in every pass that reaches
# them: autoheal's only caller (cron/maintenance.sh) runs it only with firewall authority, so the
# authority gate below never stops a maintenance pass before that call. Running both repaired
# every file twice per pass, one fork per file.

# =============================================================================
# v1.239 (BUG-ETC-TMPFILES-NFTBAN-CONF-MASKS-PACKAGED-FHS-SPEC): an obsolete NFTBan copy of
# /etc/tmpfiles.d/nftban.conf replaces the packaged directory rules at every boot. The shared
# check (also `nftban health check`) removes only a VERIFIED obsolete copy (sha256 shipped by an
# earlier release), after a backup into the root-only state/tmpfiles-override, then applies the
# packaged rules once. Any other override is preserved and reported. Runs after the FHS
# directory fixes above, so the backup's parent (state/) is root-owned again.
# =============================================================================
_ah_tmpf="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/tmpfiles_override.sh"
if [ -r "$_ah_tmpf" ]; then
    # shellcheck source=/usr/lib/nftban/lib/tmpfiles_override.sh
    source "$_ah_tmpf"
    _ah_tmpf_rc=0
    _ah_tmpf_out="$(nftban_tmpfiles_override_check heal)" || _ah_tmpf_rc=$?
    if [ -n "$_ah_tmpf_out" ]; then
        while IFS= read -r _ah_tmpf_line; do
            if [ "$_ah_tmpf_rc" -eq 0 ]; then log_info "$_ah_tmpf_line"; else log_warn "$_ah_tmpf_line"; fi
        done <<< "$_ah_tmpf_out"
    fi
    # v1.239.1 B2: a verified obsolete copy that could NOT be removed keeps masking the packaged
    # rules at the next boot (RC R1: /run/nftban-writers missing, nftband did not start). That is
    # a failed heal: the run ends non-zero below, so maintenance never logs "Auto-heal: OK".
    # A preserved custom override (also rc 1) is a report, not a failed heal.
    case "$_ah_tmpf_out" in *"NOT removed:"*) _ah_tmpf_failed=1 ;; esac
    unset _ah_tmpf_rc _ah_tmpf_out _ah_tmpf_line
else
    log_warn "tmpfiles override check not found: $_ah_tmpf"
fi

# =============================================================================
# v1.240 (P12-E01, owner 2026-12-06): displaced package-manager config (.rpmsave/.rpmorig/
# .dpkg-old under /etc/nftban). The shared check (also the package scriptlets, `nftban health
# fix displaced` and `nftban health diagnostics`) re-bans blacklist entries missing from the
# active blacklist through `nftban ban` (refusals logged, never forced), archives the other
# copies into the root-only /var/lib/nftban/backups/displaced, and only REPORTS displaced
# whitelist entries (needs review). Idempotent; never fails the pass (a failed entry stays in
# place and the next pass retries it).
# =============================================================================
_ah_dsp="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/displaced_config.sh"
if [ -r "$_ah_dsp" ]; then
    # shellcheck source=/usr/lib/nftban/lib/displaced_config.sh
    source "$_ah_dsp"
    _ah_dsp_out="$(nftban_displaced_config_check heal)" || true
    if [ -n "$_ah_dsp_out" ]; then
        while IFS= read -r _ah_dsp_line; do
            case "$_ah_dsp_line" in
                WARNING:*|REFUSED*|FAILED*|KEPT*|*"needs review"*) log_warn "$_ah_dsp_line" ;;
                *) log_info "$_ah_dsp_line" ;;
            esac
        done <<< "$_ah_dsp_out"
    fi
    unset _ah_dsp_out _ah_dsp_line
fi
unset _ah_dsp
# Fix HTML templates (not covered by permissions enforce). Only files whose mode differs, batched.
find "${NFTBAN_SHARE_DIR:-/usr/share/nftban}/templates" -type f -name "*.html" ! -perm 644 \
    -exec chmod 644 {} + 2>/dev/null || true

# =============================================================================
# CRITICAL: Fix log directory and ALL log files for nftban-auditor access
# =============================================================================

# Determine audit group (prefer nftban-auditor for compliance, fallback to nftban)
AUDIT_GROUP="nftban"
if getent group nftban-auditor >/dev/null 2>&1; then
    AUDIT_GROUP="nftban-auditor"
    log_info "Using nftban-auditor group for log file access"
fi

# v1.240: the log DIRECTORY is not re-owned here. It is an FHS spec directory (nftban:nftban 0750,
# core/nftban_fhs_spec.sh) restored by section 2 above and by `permissions enforce` below; the
# nftban:$AUDIT_GROUP chown that stood here was overwritten by both in every pass.

# Fix ALL log files (including those created by root like cloudflare.log, portscan.log)
# This ensures auditors can read all logs for compliance
# v1.240: only files whose owner/group/mode differs, batched (no fork per file, no ctime churn).
log_info "Fixing log file ownership (including root-owned logs)..."
if [ -d "${NFTBAN_LOG_DIR}" ]; then
    PATH=/usr/sbin:/usr/bin:/sbin:/bin find "${NFTBAN_LOG_DIR}" -type f -links 1 \( -name "*.log" -o -name "*.log-*" -o -name "*.gz" \) \
        \( ! -user nftban -o ! -group "$AUDIT_GROUP" \) \
        -execdir chown -h nftban:"$AUDIT_GROUP" -- {} + 2>/dev/null || true

    find "${NFTBAN_LOG_DIR}" -type f \( -name "*.log" -o -name "*.log-*" \) ! -perm 640 \
        -exec chmod 640 {} + 2>/dev/null || true

    # Compressed logs can be read-only
    find "${NFTBAN_LOG_DIR}" -type f -name "*.gz" ! -perm 440 \
        -exec chmod 440 {} + 2>/dev/null || true

    log_info "✅ All log files now accessible to $AUDIT_GROUP group"
fi

# =============================================================================
# 3. Generate system.conf if missing
# =============================================================================
log_info "Checking system.conf..."

SYSTEM_CONF="${NFTBAN_DATA_DIR}/config/system.conf"
if [ ! -f "$SYSTEM_CONF" ]; then
    log_info "Generating system.conf..."

    # NFTBan v1.0 simplified 2-group model
    NFTBAN_UID=$(id -u nftban)
    NFTBAN_GID=$(getent group nftban | cut -d: -f3)
    NFTBAN_AUDITORS_GID=$(getent group nftban-auditor | cut -d: -f3)

    # Same way as nftban_health_fix_system_config (core/nftban_health_fixes.sh); a link is refused.
    _ah_rc=0
    # shellcheck disable=SC2016  # expanded by the inner shell
    [ ! -L "$SYSTEM_CONF" ] && _ah_as_dir_owner "${SYSTEM_CONF%/*}" sh -c '
        t=$(mktemp "$1.XXXXXX") || exit 1
        if cat > "$t" && chmod 0644 "$t" && mv -fT "$t" "$1"; then exit 0; fi
        rm -f "$t"; exit 1' _ "$SYSTEM_CONF" <<EOF || _ah_rc=$?
# NFTBan System Configuration
# Auto-generated during installation
# v1.0 simplified 2-group model: nftban + nftban-auditor
NFTBAN_UID=$NFTBAN_UID
NFTBAN_GID=$NFTBAN_GID
NFTBAN_AUDITORS_GID=$NFTBAN_AUDITORS_GID
EOF

    if [ "$_ah_rc" -eq 0 ]; then
        log_info "Created $SYSTEM_CONF"
    elif [ -L "$SYSTEM_CONF" ]; then
        log_warn "Not written: $SYSTEM_CONF is a link (ls -l $SYSTEM_CONF)"
    elif [ "$_ah_rc" -eq 3 ]; then
        log_warn "Not written: $SYSTEM_CONF (this process may not switch account). From a root shell: nftban health fix config"
    else
        log_warn "Cannot write $SYSTEM_CONF"
    fi
fi

# =============================================================================
# v1.235 (owner 2026-10-10): everything below enables timers, starts the daemon or
# rebuilds the firewall. A repair never grants itself authority and never undoes an
# operator's disable: without firewall authority it stops here and changes nothing.
# Fail closed: a decision that cannot be loaded is a refusal.
# =============================================================================
_ah_auth="DENIED check-unavailable lib/service_control.sh"
# shellcheck source=/dev/null
if source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/service_control.sh" 2>/dev/null \
        && declare -F nftban_firewall_authority >/dev/null 2>&1; then
    _ah_auth="$(nftban_firewall_authority)" || true
fi
if [[ "$_ah_auth" != GRANTED* ]]; then
    log_warn "SKIPPED timers/daemon/rebuild repair: NFTBan has no firewall authority on this host (${_ah_auth#DENIED })"
    log_info "Health: NOT ASSESSED — repair of the firewall layer is not permitted in this state"
    echo ""
    exit 0
fi

# =============================================================================
# 4. Enable and start critical systemd timers
# =============================================================================
log_info "Configuring critical systemd timers..."

# Critical timers that must always be enabled
# These are auto-enabled by the health check mechanism
CRITICAL_TIMERS=(
    "nftban-maintenance.timer"   # CRITICAL: SSH/IP lockout prevention
    "nftban-health.timer"        # Health checks and auto-heal
)

# Conditionally add feeds timer only if feeds are enabled (save resources)
# Same canonical parser as nftban_module_effective_enabled / feeds update_all.
# This required exactly "true" while update_all required exactly "YES", so no
# configured value satisfied both readers.
if { declare -f nftban_bool_is_true >/dev/null 2>&1 \
     || source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh" 2>/dev/null; } \
   && nftban_bool_is_true "${NFTBAN_FEEDS_ENABLED:-}"; then
    CRITICAL_TIMERS+=("nftban-core-feeds.timer")
fi

# v1.240: reload systemd only when a loaded NFTBan unit's file or drop-in changed on disk
# (systemd's own NeedDaemonReload property). A unit file that was never loaded needs no
# reload: list-unit-files, enable and start below read it from disk. If the property cannot
# be read, reload as before.
_ah_ndr=""
if ! _ah_ndr="$(systemctl show --property=NeedDaemonReload --value 'nftban*' 2>/dev/null)" \
        || [[ "$_ah_ndr" == *yes* ]]; then
    systemctl daemon-reload 2>/dev/null || true
fi
unset _ah_ndr

for timer in "${CRITICAL_TIMERS[@]}"; do
    if systemctl list-unit-files "$timer" --no-legend 2>/dev/null | grep -q "^$timer"; then
        # Timer unit exists - check if enabled
        if ! systemctl is-enabled --quiet "$timer" 2>/dev/null; then
            log_warn "$timer not enabled - auto-enabling..."
            if systemctl enable "$timer" 2>/dev/null; then
                log_info "AUTO-FIXED: Enabled $timer"
            else
                log_error "Failed to enable $timer"
            fi
        fi

        # Check if active (running)
        if ! systemctl is-active --quiet "$timer" 2>/dev/null; then
            log_warn "$timer not active - auto-starting..."
            if systemctl start "$timer" 2>/dev/null; then
                log_info "AUTO-FIXED: Started $timer"
            else
                log_error "Failed to start $timer"
            fi
        else
            log_info "✅ $timer is active"
        fi
    else
        log_warn "$timer not installed - reinstall the nftban-core package from a root shell (it ships the timers)"
    fi
done

# =============================================================================
# 5. Check and auto-start nftband daemon (CRITICAL for feeds and bans)
# =============================================================================
log_info "Checking nftband daemon status..."

# Check nftband.socket first (socket activation)
if systemctl list-unit-files nftband.socket &>/dev/null 2>&1; then
    if ! systemctl is-active --quiet nftband.socket 2>/dev/null; then
        log_warn "nftband.socket not active - attempting to start..."
        nftban_service_clear_failed "nftband.socket" 2>/dev/null || true
        if systemctl start nftband.socket 2>/dev/null; then
            log_info "AUTO-FIXED: Started nftband.socket"
        else
            log_error "Failed to start nftband.socket - check: journalctl -u nftband.socket"
        fi
    else
        log_info "✅ nftband.socket is active"
    fi
fi

# Check nftband.service (main daemon)
if systemctl list-unit-files nftband.service &>/dev/null 2>&1; then
    if ! systemctl is-active --quiet nftband.service 2>/dev/null; then
        log_warn "nftband daemon not running - feeds and bans will not work!"
        log_warn "Attempting to start nftband.service..."
        nftban_service_clear_failed "nftband.service" 2>/dev/null || true
        if systemctl start nftband.service 2>/dev/null; then
            sleep 2
            if systemctl is-active --quiet nftband.service 2>/dev/null; then
                log_info "AUTO-FIXED: Started nftband daemon"
            else
                log_error "nftband daemon failed to start - check: journalctl -u nftband.service"
            fi
        else
            log_error "Failed to start nftband daemon"
        fi
    else
        log_info "✅ nftband daemon is running"
    fi
else
    log_warn "nftband.service not installed - daemon functionality unavailable"
fi

# =============================================================================
# 6. Create default configuration if missing
# =============================================================================
log_info "Checking configuration files..."

if [ ! -f "${NFTBAN_CONFIG_DIR}/nftban.conf" ]; then
    log_warn "Main configuration missing: ${NFTBAN_CONFIG_DIR}/nftban.conf. Restore it from a backup or from the NFTBan package."
fi

# =============================================================================
# 7. Test nftables access
# =============================================================================
log_info "Testing nftables access..."

# PERFORMANCE FIX: Use 'nft -t list tables' (terse mode) to avoid dumping
# all IP sets which can cause 30+ second hangs with large feed sets
if command -v nft &>/dev/null; then
    if nft -t list tables &>/dev/null; then
        log_info "nftables access: OK"
    else
        log_warn "nftables access: FAILED - check permissions"
    fi
else
    log_warn "nftables (nft command) not found"
fi

# =============================================================================
# 8. Auto-fix cPanel/iptables-nft legacy rules (v1.17.5)
# =============================================================================
# cPanel and some systems create iptables-nft rules with "xt target REDIRECT"
# that modern nftables cannot load. This causes nftables.service to fail
# and can lock out servers during install/update.
log_info "Checking for incompatible xt target rules..."

NFT_CONFIG=""
# Use distro config if available, fallback to filesystem detection
if [[ -f "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_distro_config.sh" ]]; then
    # shellcheck source=/usr/lib/nftban/lib/nftban_distro_config.sh
    source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nftban_distro_config.sh" 2>/dev/null || true
    if declare -f nftban_distro_get_path &>/dev/null; then
        NFT_CONFIG=$(nftban_distro_get_path "nftables_conf")
    fi
fi
# Fallback: filesystem detection if distro config unavailable or returned empty
if [[ -z "$NFT_CONFIG" ]]; then
    if [ -f "/etc/sysconfig/nftables.conf" ]; then
        NFT_CONFIG="/etc/sysconfig/nftables.conf"
    elif [ -f "/etc/nftables.conf" ]; then
        NFT_CONFIG="/etc/nftables.conf"
    fi
fi

if [ -n "$NFT_CONFIG" ]; then
    # Test if config can be loaded without errors
    NFT_CHECK=$(nft -c -f "$NFT_CONFIG" 2>&1 || true)
    if echo "$NFT_CHECK" | grep -qE "xt target|xtables compat"; then
        log_warn "Detected incompatible xt target rules in $NFT_CONFIG"
        # =====================================================================
        # v1.229.13 Lane 3E rule P7 — THIS NO LONGER REWRITES THE DISTRO CONFIG.
        #
        # It used to replace $NFT_CONFIG wholesale with a heredoc containing a
        # bare unfenced include of the LEGACY NFTBan path. That was wrong three
        # ways, and Lane 3D.4 made the third one load-bearing:
        #
        #   1. THIRD INCLUDE MECHANISM. The managed include is owned by
        #      render.IntegrateSystemConf, which fences it in BEGIN/END markers.
        #      This wrote an UNFENCED include, so neither the Go writer nor the
        #      postrm / %postun strip twin could see or remove it.
        #   2. DESTROYED OPERATOR CONTENT. Every non-NFTBan rule in the distro
        #      file was replaced; a timestamped backup is not preservation.
        #   3. RESURRECTED A RETIRED AUTHORITY. Since Lane 3D.4 the boot include
        #      is /etc/nftban/generated/nftban-boot.nft. Rewriting the file with
        #      the legacy path silently REVERTS boot authority and undoes the
        #      migration on any host that trips this branch — and this runs from
        #      nftban-maintenance.timer, so it is scheduled, not incidental.
        #
        # The canonical authority is Go, invoked by the installer, and is not
        # reachable from a shell helper. So this branch DETECTS AND REPORTS: a
        # helper must fail safely rather than invent a competing mechanism.
        # ⛔ DO NOT REINSTATE AN AUTO-REWRITE HERE. scripts/ci/
        # check-system-include-writer-authority.sh fails the build if it returns.
        # =====================================================================
        log_warn "NOT auto-fixing: rewriting that file would discard operator rules and"
        log_warn "  write an unfenced include outside NFTBan's managed marker block."
        log_info "  Affected file : $NFT_CONFIG"
        log_info "  Symptom       : nftables.service fails to load (xt target / xtables compat)"
        log_info "  Repair        : /usr/lib/nftban/bin/nftban-installer --repair"
        # v1.234 R-11: never `systemctl restart nftables.service` — it re-loads the
        # boot projection and drops live bans/ports/whitelist without reconciling.
        log_info "  Manual review : remove the xt target rules from $NFT_CONFIG, then"
        log_info "                  nftban nftables restart   (atomic rebuild; state preserved)"
        AUTOHEAL_XT_UNRESOLVED=1
        export AUTOHEAL_XT_UNRESOLVED
    else
        log_info "✅ No incompatible xt target rules detected"
    fi
else
    log_info "No system nftables.conf found (using NFTBan direct)"
fi

# =============================================================================
# 9. Classify and clean ghost nftables tables (PR26.6 / 6A)
# =============================================================================
# TAKEOVER-PRESERVES-NON-NFTBAN-AUTHORITY-001 — replaces prior
# allowlist-sweep that silently deleted operator-retained tables such
# as `inet ssh_safety`. Default policy is WARN-and-preserve for
# OPERATOR_SAFETY; only EXTERNAL_AUTHORITY_GHOST is deleted.
log_info "Classifying nft tables (preserve operator safety)..."

_NFTBAN_TABLE_CLASSIFY_LIB="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/core/nftban_table_classify.sh"
if [[ -f "$_NFTBAN_TABLE_CLASSIFY_LIB" ]]; then
    # shellcheck source=/dev/null
    source "$_NFTBAN_TABLE_CLASSIFY_LIB" 2>/dev/null || true
fi

# Get all tables
ALL_TABLES=$(nft list tables 2>/dev/null || true)

GHOST_COUNT=0
SAFETY_COUNT=0
while IFS= read -r table_line; do
    [[ -z "$table_line" ]] && continue
    TABLE_SPEC="${table_line#table }"
    _class=""
    if declare -f nftban_classify_table_line &>/dev/null; then
        _class="$(nftban_classify_table_line "$table_line")"
    fi
    case "$_class" in
        "$TC_EXTERNAL_AUTHORITY_GHOST")
            # v1.228.11 (OPEN_FIREWALL_REBUILD_DELETES_POPULATED_FOREIGN_NFT_TABLES):
            # same by-name deletion as the rebuild loop and the Go Class-1 path.
            # Autoheal runs unattended, so deleting a populated foreign table here
            # would be silent operator data loss. Content gates the delete.
            _cclass="$TC_CONTENT_UNREADABLE"
            if declare -f nftban_table_content_class &>/dev/null; then
                _cclass="$(nftban_table_content_class "${TABLE_SPEC%% *}" "${TABLE_SPEC#* }")"
            fi
            case "$_cclass" in
                "$TC_CONTENT_EMPTY")
                    log_warn "Detected external-authority ghost table: $table_line"
                    if nftban_nft_write delete table "$TABLE_SPEC" 2>/dev/null; then
                        log_info "✅ Deleted external-authority ghost table: $TABLE_SPEC (empty skeleton)"
                        GHOST_COUNT=$((GHOST_COUNT + 1))
                    else
                        log_error "Failed to delete ghost table: $TABLE_SPEC"
                    fi
                    ;;
                "$TC_CONTENT_POPULATED")
                    log_warn "Populated '$TABLE_SPEC' NOT removed — foreign or unattributed ownership (preserved)."
                    ;;
                "$TC_CONTENT_UNREADABLE")
                    log_warn "Could not classify '$TABLE_SPEC' — PRESERVED; cleanup safety UNVERIFIED."
                    ;;
                *) : ;;
            esac
            ;;
        "$TC_OPERATOR_SAFETY")
            # PR26.6 invariant — preserve operator-retained tables.
            log_warn "Preserving non-nftban operator table: $TABLE_SPEC (TAKEOVER-PRESERVES-NON-NFTBAN-AUTHORITY-001)"
            SAFETY_COUNT=$((SAFETY_COUNT + 1))
            ;;
        "$TC_NFTBAN_OWNED"|"$TC_KERNEL_DEFAULT")
            : ;;
        *)
            log_warn "Table classifier unavailable; preserving: $TABLE_SPEC"
            ;;
    esac
done < <(printf '%s\n' "$ALL_TABLES" 2>/dev/null)

if [[ $GHOST_COUNT -eq 0 && $SAFETY_COUNT -eq 0 ]]; then
    log_info "✅ No ghost tables, no operator-safety tables — schema clean"
else
    log_info "Cleaned $GHOST_COUNT ghost table(s); preserved $SAFETY_COUNT operator-safety table(s)"
fi

# =============================================================================
# 10. Validate and auto-repair NFT schema (v1.17.7)
# =============================================================================
log_info "Validating NFT schema..."

NFTBAN_CMD="${NFTBAN_BIN:-/usr/sbin/nftban}"

# v1.228.4 PR-3 typed probe authority — PRESENT | ABSENT | CANNOT_READ.
# shellcheck source=/dev/null
source "${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/nft_probe.sh"

# v1.228.4 PR-3: TYPED probe. The previous form collapsed EVERY non-zero nft exit
# into "table missing" and rebuilt on it. On 11/11 measured hosts that produced a
# false absent verdict ~900 times each, ~900 futile rebuilds, and ~900 emissions of
# `reset --force` — destructive advice aimed at an intact firewall.
#
# CANNOT_READ is not a weaker ABSENT. It is a different fact and may not mutate.
NFTBAN_AUTOHEAL_PROBE_FAILED=0
nftban_nft_probe_table ip nftban autoheal || true

if [[ "$NFTBAN_NFT_PROBE_VERDICT" == "CANNOT_READ" ]]; then
    # Existence is UNKNOWN. Do not rebuild. Do not recommend a reset. Surface the
    # evidence the old code discarded, and mark the component failed so the caller
    # cannot report success.
    log_error "Cannot read the nftables ruleset — firewall state is UNKNOWN, NOT absent."
    log_error "$(nftban_nft_probe_diagnostic)"
    log_error "No rebuild attempted: a rebuild requires a VERIFIED absent table."
    log_error "Diagnose first — inspect the unit sandbox and the retained nft stderr above."
    NFTBAN_AUTOHEAL_PROBE_FAILED=1

elif nftban_nft_probe_may_rebuild; then
    # Verified ABSENT — the ruleset was read successfully and the table is not in it.
    log_warn "NFTBan IPv4 table verified ABSENT - attempting rebuild..."
    # v1.228.5: rebuild returns non-zero with the CAUSE on stderr (e.g. the durable
    # whitelist.d layer could not be projected). The previous form sent that stderr
    # to /dev/null and then told the operator "manual intervention required" with no
    # cause at all. Capture it; report a BOUNDED excerpt. Pass/fail is unchanged.
    _ah1_rc=0
    _ah1_out="$("$NFTBAN_CMD" firewall rebuild --quiet 2>&1)" || _ah1_rc=$?
    if [[ $_ah1_rc -eq 0 ]]; then
        log_info "✅ Schema rebuilt successfully"
    else
        log_error "Schema rebuild failed (exit $_ah1_rc) - manual intervention required"
        if [[ -n "$_ah1_out" ]]; then
            while IFS= read -r _ah1_line; do
                if [[ -n "$_ah1_line" ]]; then
                    log_error "  rebuild: $_ah1_line"
                fi
            done <<< "$(printf '%s\n' "$_ah1_out" | tail -n 5)"
        fi
        NFTBAN_AUTOHEAL_PROBE_FAILED=1
    fi
    unset _ah1_rc _ah1_out _ah1_line

else
    # IPv4 PRESENT — now check IPv6 with the same typed authority.
    nftban_nft_probe_table ip6 nftban autoheal || true
    if [[ "$NFTBAN_NFT_PROBE_VERDICT" == "CANNOT_READ" ]]; then
        log_error "Cannot read the nftables ruleset for ip6 — state UNKNOWN, NOT absent."
        log_error "$(nftban_nft_probe_diagnostic)"
        NFTBAN_AUTOHEAL_PROBE_FAILED=1
    elif nftban_nft_probe_may_rebuild; then
        log_warn "NFTBan IPv6 table verified ABSENT - attempting rebuild..."
        # v1.228.5: retain the reason (see IPv4 site above). This site stays a
        # WARNING — IPv6 support is optional and this must not become an error.
        _ah2_rc=0
        _ah2_out="$("$NFTBAN_CMD" firewall rebuild --quiet 2>&1)" || _ah2_rc=$?
        if [[ $_ah2_rc -eq 0 ]]; then
            log_info "✅ Schema rebuilt successfully"
        else
            log_warn "IPv6 schema rebuild failed (exit $_ah2_rc) (IPv6 support optional)"
            if [[ -n "$_ah2_out" ]]; then
                while IFS= read -r _ah2_line; do
                    if [[ -n "$_ah2_line" ]]; then
                        log_warn "  rebuild: $_ah2_line"
                    fi
                done <<< "$(printf '%s\n' "$_ah2_out" | tail -n 5)"
            fi
        fi
        unset _ah2_rc _ah2_out _ah2_line
    fi
fi

# Consult the MONOTONIC latch, not the last VERDICT: a later successful probe
# must never recover the component after an earlier unreadable one.
if [[ "$NFTBAN_AUTOHEAL_PROBE_FAILED" -eq 0 ]] && ! nftban_nft_probe_session_degraded; then
    # Tables exist - validate schema structure
    SCHEMA_ERRORS=$("$NFTBAN_CMD" firewall validate --quiet 2>&1 | grep -c "ERROR" || true)
    SCHEMA_ERRORS=${SCHEMA_ERRORS:-0}
    if [[ "$SCHEMA_ERRORS" -gt 0 ]]; then
        log_warn "Schema validation found $SCHEMA_ERRORS error(s) - attempting rebuild..."
        # v1.228.5: retain the reason (see IPv4 site above). No probe-failed flag is
        # set here — this site never set one and its semantics are unchanged.
        _ah3_rc=0
        _ah3_out="$("$NFTBAN_CMD" firewall rebuild --quiet 2>&1)" || _ah3_rc=$?
        if [[ $_ah3_rc -eq 0 ]]; then
            log_info "✅ Schema rebuilt after validation errors"
        else
            log_error "Schema rebuild failed (exit $_ah3_rc) - manual intervention required"
            if [[ -n "$_ah3_out" ]]; then
                while IFS= read -r _ah3_line; do
                    if [[ -n "$_ah3_line" ]]; then
                        log_error "  rebuild: $_ah3_line"
                    fi
                done <<< "$(printf '%s\n' "$_ah3_out" | tail -n 5)"
            fi
        fi
        unset _ah3_rc _ah3_out _ah3_line
    else
        log_info "✅ NFT schema validation passed"
    fi
fi

# =============================================================================
# Automatically fix common issues
# =============================================================================
log_info "Running automated fixes..."

# Use centralized NFTBAN_BIN path
NFTBAN_CMD="${NFTBAN_BIN:-/usr/sbin/nftban}"

# v1.241 (BUG-AUTOHEAL-PERMISSIONS-ENFORCE-SILENT-FAIL-REPORTS-OK): a failing enforce is REPORTED.
# It used to run as `>/dev/null 2>&1 || true`. On EL9 Enforcing, a pass that runs in
# nftband_t cannot chown nftban-owned files and enforce exits 1; the pass still ended OK.
# nftban-maintenance.service starts through flock, runs in unconfined_service_t and repairs normally
# (measured on EL9). What enforce repairs is unchanged here (D27); only the
# verdict is honest: the failure is logged with the command to run, and the pass exits non-zero
# through the same HEALTH_STATUS=ERROR path as the tmpfiles override.
_ah_perm_rc=0
_ah_perm_out="$("$NFTBAN_CMD" permissions enforce 2>&1)" || _ah_perm_rc=$?
# v1.241: rows this process may not change (EL9 nftband_t: no chown, no account switch) are "not
# applied" lines. When every counted error is one, the pass warns with the rows and the command for
# a root shell instead of reporting an error each time; it never says OK. No drift, no line.
_ah_perm_na=$(grep -c 'not applied: ' <<< "$_ah_perm_out" || true)
if [ "$_ah_perm_rc" -ne 0 ] && [ "$_ah_perm_na" -gt 0 ] \
    && grep -q "completed with $_ah_perm_na error(s)" <<< "$_ah_perm_out"; then
    _ah_perm_refused=1
    log_warn "Permissions NOT fully applied: $_ah_perm_na row(s) not applied"
    while IFS= read -r _ah_perm_line; do
        case "$_ah_perm_line" in *"not applied: "*) log_warn "  $_ah_perm_line" ;; esac
    done < <(printf '%s\n' "$_ah_perm_out")
elif [ "$_ah_perm_rc" -ne 0 ]; then
    _ah_perm_failed=1
    log_error "Permission enforcement FAILED (nftban permissions enforce: exit $_ah_perm_rc); FHS modes/ownership NOT confirmed"
    _ah_perm_n=0
    while IFS= read -r _ah_perm_line; do
        case "$_ah_perm_line" in
            *[Ee]rror*|*[Ff]ail*|*"not permitted"*|*"ermission denied"*|*"not applied"*)
                _ah_perm_n=$((_ah_perm_n + 1)); [ "$_ah_perm_n" -le 5 ] && log_error "  enforce: $_ah_perm_line" ;;
        esac
    done < <(printf '%s\n' "$_ah_perm_out")
    log_error "  Fix: nftban permissions enforce"
fi
unset _ah_perm_out _ah_perm_line _ah_perm_n _ah_perm_na

# v1.240: no `health check --auto-heal` here. `health check` is the read-only truth path and
# ignores --auto-heal (cli/cmd_health.sh, check case); its output was discarded. The one health
# check of this pass is the final one below, whose result sets HEALTH_STATUS.

# =============================================================================
# Check and auto-heal Suricata IDS (replaces fail2ban in v1.0)
# =============================================================================
log_info "Checking Suricata IDS configuration..."

# Check if Suricata service exists
if systemctl list-unit-files suricata.service &>/dev/null 2>&1; then
    # Suricata is installed - verify it's running
    if ! systemctl is-active --quiet suricata.service 2>/dev/null; then
        log_warn "Suricata service not running - attempting to start..."
        if systemctl start suricata.service 2>/dev/null; then
            log_info "✅ Started Suricata service"
        else
            log_error "Failed to start Suricata - check logs: journalctl -u suricata.service"
        fi
    else
        log_info "✅ Suricata service is running"
    fi

    # Verify eve-alerts.json exists and is being written (use central config path)
    EVE_LOG="${NFTBAN_SURICATA_EVE_LOG:-/var/log/nftban/suricata/eve-alerts.json}"
    EVE_DIR=$(dirname "$EVE_LOG")

    # The directory comes from the FHS spec (section 1 and `permissions enforce` above). The file is
    # created when it is missing: with a running Suricata the health check reports an error without it,
    # and Suricata 7.x with threaded:yes creates it only on the first event.
    # v1.241 FS-NOFOLLOW-001 (D13/D14): created new (never through a link) by the owner of the directory.
    _ah_rc=0
    if [ ! -f "$EVE_LOG" ]; then
        # shellcheck disable=SC2016  # expanded by the inner shell
        _ah_as_dir_owner "$EVE_DIR" bash -c '[ ! -e "$1" ] && umask 0137 && set -C && : > "$1"' _ "$EVE_LOG" 2>/dev/null || _ah_rc=$?
        if [ "$_ah_rc" -eq 0 ]; then log_info "Created Suricata EVE log file: $EVE_LOG"; fi
    fi

    if [ -f "$EVE_LOG" ]; then
        # Check if file is recent (modified in last 5 minutes)
        if [ "$(find "$EVE_LOG" -mmin -5 2>/dev/null)" ]; then
            log_info "✅ Suricata eve-alerts.json is actively writing"
        else
            log_warn "Suricata eve-alerts.json not recently updated - may not be capturing traffic"
        fi
    elif [ "$_ah_rc" -eq 3 ]; then
        log_warn "Not created: $EVE_LOG (this process may not switch account); Suricata creates it on its first event"
    else
        log_warn "Failed to create Suricata eve-alerts.json at $EVE_LOG"
    fi
else
    log_warn "Suricata not installed - IDS protection disabled"
fi

# NFTBan Suricata integration daemon — RETIRED v1.228.2 (owner ruling D1).
#
# This block used to try to START nftban-suricata.service on every auto-heal
# run, first chowning ${NFTBAN_LOG_DIR}/suricata-events.log to root:nftban. The
# unit no longer exists: it is removed from newly built packages and converged
# away on upgrade (build/deprecated-units.yaml, policy stop_disable_remove).
#
# The start attempt is not merely obsolete, it was actively dangerous. The unit
# carried ExecStartPre=+/usr/sbin/nftban suricata rules verify --quiet — a CLI
# token deleted by ff1865b4 — with Type=simple, Restart=on-failure and no
# SuccessExitStatus. Auto-heal was therefore the recurring trigger that would
# have turned an honest non-zero exit into a restart loop.
#
# Nothing replaces it. Auto-heal must not start, enable, create or chown
# anything for a dormant surface, so this is a deliberate no-op. The upstream
# Suricata checks above and below are untouched — they observe an external
# installation and never modify it.
log_info "NFTBan Suricata integration is dormant (retired v1.228.2) - no action"

# Verify Suricata filter configuration (already set above in autoheal section)
if [ -f "${FILTERS_CONF:-/etc/suricata/filters.conf}" ]; then
    log_info "✅ Suricata filters configuration found"
else
    log_warn "Missing ${FILTERS_CONF:-/etc/suricata/filters.conf} - Suricata integration may not work"
fi

# =============================================================================
# Auto-fix metrics exporters (node_exporter + VictoriaMetrics)
# =============================================================================
log_info "Checking metrics exporters configuration..."

# Fix node_exporter textfile collector directory permissions
# NOTE: This is INTENTIONAL external tool integration, NOT managed by nftban FHS spec
# node_exporter is a Prometheus exporter owned by its own package
# nftban writes metrics to textfile_collector; node_exporter reads them
if [ -d "/var/lib/node_exporter" ]; then
    # Parent directory: node_exporter package default (755 root:root)
    # We don't change ownership - just ensure readable
    chmod 755 /var/lib/node_exporter 2>/dev/null || true

    # Textfile collector directory - shared between node_exporter (read) and nftban (write)
    # Permission model: node_exporter:nftban 775 allows both services access
    if [ -d "/var/lib/node_exporter/textfile_collector" ]; then
        if id node_exporter &>/dev/null; then
            chown node_exporter:nftban /var/lib/node_exporter/textfile_collector 2>/dev/null || true
            chmod 775 /var/lib/node_exporter/textfile_collector 2>/dev/null || true
            log_info "Fixed node_exporter textfile collector permissions (node_exporter:nftban 775)"
        fi
    fi
fi

# Fix VictoriaMetrics scrape configuration (conflicting metric_relabel_configs)
VICTORIA_SCRAPE_CONF="/etc/victoriametrics/scrape.yml"
if [ -f "$VICTORIA_SCRAPE_CONF" ]; then
    # Check if config has the conflicting double-keep pattern
    if grep -q "action: keep" "$VICTORIA_SCRAPE_CONF" 2>/dev/null; then
        # Count how many "action: keep" lines exist
        KEEP_COUNT=$(grep -c "action: keep" "$VICTORIA_SCRAPE_CONF" 2>/dev/null || true)
        KEEP_COUNT=${KEEP_COUNT:-0}

        if [ "$KEEP_COUNT" -gt 1 ]; then
            log_info "Fixing VictoriaMetrics scrape config (conflicting rules)..."

            # Backup original
            cp "$VICTORIA_SCRAPE_CONF" "${VICTORIA_SCRAPE_CONF}.bak" 2>/dev/null || true

            # Write corrected config
            cat > "$VICTORIA_SCRAPE_CONF" <<'VICTORIA_EOF'
global:
  scrape_interval: 60s

scrape_configs:
  - job_name: 'nftban'
    static_configs:
      - targets: ['localhost:9100']
    metric_relabel_configs:
      # Keep NFTBan metrics and essential node_exporter metrics
      - source_labels: [__name__]
        regex: '(nftban_.*|node_(cpu|memory|disk|network).*)'
        action: keep
VICTORIA_EOF

            # Restart VictoriaMetrics if running
            if systemctl is-active --quiet victoriametrics 2>/dev/null; then
                systemctl restart victoriametrics 2>/dev/null || true
                log_info "Restarted VictoriaMetrics with fixed config"
            fi
        fi
    fi
fi

# =============================================================================
# Auto-fix login monitor issues
# =============================================================================
log_info "Checking login monitor configuration..."

LOGIN_CONFIG="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf"
LOGIN_CONFIG_LOCAL="${NFTBAN_CONFIG_DIR}/conf.d/login_alert.conf.local"
LOGIN_ISSUES_FOUND=0
LOGIN_ISSUES_FIXED=0

# Check if login monitor is configured (either config exists)
if [ -f "$LOGIN_CONFIG" ] || [ -f "$LOGIN_CONFIG_LOCAL" ]; then

    # 1. Check log directory exists
    LOGIN_LOG_DIR="${NFTBAN_LOG_DIR}"
    if [ ! -d "$LOGIN_LOG_DIR" ]; then
        mkdir -p "$LOGIN_LOG_DIR" || return 1
        chown -h nftban:nftban "$LOGIN_LOG_DIR" 2>/dev/null || true
        chmod 750 "$LOGIN_LOG_DIR"
        log_info "Created login log directory: $LOGIN_LOG_DIR"
        # v1.19.20 FIX
        ((LOGIN_ISSUES_FIXED++)) || true
    fi

    # 2. Check core module exists
    if [ ! -f "${NFTBAN_LIB_DIR}/core/nftban_login_alert.sh" ]; then
        log_warn "Login alert core module not found"
        # v1.19.20 FIX
        ((LOGIN_ISSUES_FOUND++)) || true
    fi

    # 3. Check if service should be running but isn't
    login_monitor_svc="${NFTBAN_SERVICE_LOGIN_MONITOR:-nftban-login-monitor.service}"
    if [ -f "/etc/systemd/system/$login_monitor_svc" ]; then
        if systemctl is-enabled --quiet "$login_monitor_svc" 2>/dev/null; then
            if ! systemctl is-active --quiet "$login_monitor_svc" 2>/dev/null; then
                log_warn "Login monitor service enabled but not running - attempting restart"
                if systemctl start "$login_monitor_svc" 2>/dev/null; then
                    log_info "✅ Started login monitor service"
                    # v1.19.20 FIX
                    ((LOGIN_ISSUES_FIXED++)) || true
                else
                    log_warn "Failed to start login monitor service"
                    # v1.19.20 FIX
                    ((LOGIN_ISSUES_FOUND++)) || true
                fi
            else
                log_info "✅ Login monitor service is running"
            fi
        fi
    fi

    # Summary
    if [ "$LOGIN_ISSUES_FIXED" -gt 0 ]; then
        log_info "Fixed $LOGIN_ISSUES_FIXED login monitor issues"
    fi
    if [ "$LOGIN_ISSUES_FOUND" -gt 0 ]; then
        log_warn "Login monitor has $LOGIN_ISSUES_FOUND issues requiring attention"
    fi
    if [ "$LOGIN_ISSUES_FOUND" -eq 0 ] && [ "$LOGIN_ISSUES_FIXED" -eq 0 ]; then
        log_info "✅ Login monitor is healthy"
    fi
else
    log_info "Login monitor not configured (optional module)"
fi

# =============================================================================
# Run final health check - only report real errors, not warnings
# =============================================================================
# v1.240 (BUG-HEALTH-AUTOHEAL-CALLERS-REPAIR-NOTHING): the verdict is the EXIT CODE of
# `nftban health check` (read-only protection truth: 0 protected/idle/converging, 1 degraded,
# 2 down or not collected). This block used to match "Overall Status:.*ERROR", a line that
# command never prints, so every pass ended "Health: OK (system ready)" whatever the check said.
# The exit code of this helper is unchanged by the health result (only the text names it).
AH_HEALTH_RC=0
"$NFTBAN_CMD" health check >/dev/null 2>&1 || AH_HEALTH_RC=$?
HEALTH_STATUS="OK"
if [ "${_ah_tmpf_failed:-0}" = "1" ]; then
    log_warn "Obsolete /etc/tmpfiles.d/nftban.conf NOT removed: the next boot applies it instead of the packaged rules (see the TMPFILES-OVERRIDE lines above)"
    HEALTH_STATUS="ERROR"
fi
if [ "${_ah_perm_failed:-0}" = "1" ]; then
    log_warn "Permission enforcement failed this pass (see the enforce lines above). Fix: nftban permissions enforce"
    HEALTH_STATUS="ERROR"
elif [ "${_ah_perm_refused:-0}" = "1" ] && [ "$HEALTH_STATUS" = "OK" ]; then
    HEALTH_STATUS="NOT_APPLIED"
fi

# =============================================================================
# Summary
# =============================================================================
echo ""
log_info "================================================================="
log_info "Auto-Heal Complete!"
log_info "================================================================="
echo ""
log_info "✅ FHS directories verified from specification (${#NFTBAN_FHS_DIRECTORIES[@]} paths)"
if [ "${_ah_perm_failed:-0}" = "1" ]; then
    log_error "❌ Permissions NOT enforced from FHS spec (nftban permissions enforce failed)"
elif [ "${_ah_perm_refused:-0}" = "1" ]; then
    log_warn "Permissions from FHS spec: some rows NOT applied (see 'not applied' above)"
else
    log_info "✅ Permissions enforced from FHS spec (single source of truth)"
fi
log_info "✅ System configuration generated"
log_info "✅ Systemd timer configured"
echo ""

# v1.228.4 PR-3: VERDICT HONESTY.
# Previously this printed "Health: OK (system ready)" and exited 0 even when the
# nft-access and schema stages had both failed. On 11/11 measured hosts that OK
# was emitted in the same cycle as "nftables access: FAILED" and "Schema rebuild
# failed" — a confident success whose subject was not what the reader assumed.
#
# A component that could not read the firewall may not report that the system is
# ready, and may not exit 0.
if [ "${NFTBAN_AUTOHEAL_PROBE_FAILED:-0}" -ne 0 ] || nftban_nft_probe_session_degraded; then
    log_error "Health: DEGRADED — the nftables ruleset could not be read this run."
    log_error "System readiness is UNKNOWN and is NOT being asserted."
    echo ""
    exit 1
fi

# Only show health status line if errors exist
if [ "${HEALTH_STATUS:-OK}" = "ERROR" ]; then
    log_warn "Health: ${HEALTH_STATUS} (some issues need attention)"
    echo ""
    exit 1
elif [ "${HEALTH_STATUS:-OK}" = "NOT_APPLIED" ]; then
    log_warn "Health check: exit ${AH_HEALTH_RC}; some permissions not applied. Administrator command: nftban permissions enforce"
    echo ""
    exit 1
elif [ "$AH_HEALTH_RC" -eq 0 ]; then
    log_info "Health: OK (nftban health check: exit 0)"
elif [ "$AH_HEALTH_RC" -eq 1 ]; then
    log_warn "Health: degraded (nftban health check: exit 1). Details: nftban health"
else
    log_warn "Health: down or not collected (nftban health check: exit ${AH_HEALTH_RC}). Details: nftban health"
fi
echo ""

exit 0
