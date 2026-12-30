#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# =============================================================================
# NFTBan - Distro Config Validation Script
# =============================================================================
# meta:name="validate_distro_configs"
# meta:type="test"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="Validate distribution configuration files"
# meta:inventory.files=""
# meta:inventory.binaries="bash"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
# Purpose: Validate distribution configuration files
# Usage: ./validate_distro_configs.sh [config_dir]
#
# Tests:
# - INI syntax validity
# - Required sections present
# - Required fields in each section
# - Value format validation
# =============================================================================

set -Eeuo pipefail

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Configuration
CONFIG_DIR="${1:-./}"
ERRORS=0
WARNINGS=0
PASSED=0
# v1.230.0 PR-5a-2: subjects discovered but NOT of the distro family. Counted
# SEPARATELY and never as PASSED — a skip is not a pass.
SKIPPED_NOT_DISTRO_FAMILY=0
VALIDATED_DISTRO_FAMILY=0
DISCOVERED_DISTRO_FAMILY=0

# Required sections
REQUIRED_SECTIONS=("distro" "package_manager" "packages" "services" "paths")

# Required fields per section
declare -A REQUIRED_FIELDS
REQUIRED_FIELDS[distro]="id name version family"
REQUIRED_FIELDS[package_manager]="type install_cmd update_cmd"
# v2.1: fail2ban removed - use native login monitoring
REQUIRED_FIELDS[packages]="nftables curl bash systemd mail golang"
REQUIRED_FIELDS[services]="cron rsyslog nftables sshd"
REQUIRED_FIELDS[paths]="nft systemctl journalctl auth_log maillog exim_log dovecot_log directadmin_login_log directadmin_security_log"

# BUG-19 (v1.79.3): DirectAdmin officially supports Debian and Ubuntu.
# DA path keys are now UNIVERSAL — required on every distro family with a
# real path. The v1.79.2 "n/a on Debian" assumption was wrong; srv3
# (Ubuntu 22 + DA) proved it. The DEBIAN_NA_PATHS array is removed.

# =============================================================================
# VALIDATION FUNCTIONS
# =============================================================================

print_header() {
    echo ""
    echo "═══════════════════════════════════════════════════════════"
    echo "  NFTBan Distribution Config Validator"
    echo "═══════════════════════════════════════════════════════════"
    echo ""
}

print_summary() {
    echo ""
    echo "═══════════════════════════════════════════════════════════"
    echo "  Validation Summary"
    echo "═══════════════════════════════════════════════════════════"
    echo ""
    echo -e "${GREEN}✓ Passed: ${PASSED}${NC}"
    echo -e "${YELLOW}⚠ Warnings: ${WARNINGS}${NC}"
    echo -e "${RED}✗ Errors: ${ERRORS}${NC}"
    echo -e "  Distro-family subjects discovered: ${DISCOVERED_DISTRO_FAMILY}"
    echo -e "  Distro-family subjects validated:  ${VALIDATED_DISTRO_FAMILY}"
    echo -e "  Skipped (other family): ${SKIPPED_NOT_DISTRO_FAMILY}"
    echo ""

    # ⛔ FLOOR ASSERTION. A run that validated ZERO distro-family subjects must never
    #    read as success — that is an enumeration failure, not a clean tree.
    # ⛔ NON-VACUITY: every DISCOVERED authoritative distro subject must have been
    #    VALIDATED. The population identity is
    #        discovered distro subjects == validated + invalid
    #    and explicitly NOT "files containing [distro] == distro subjects".
    if [[ $DISCOVERED_DISTRO_FAMILY -ne $VALIDATED_DISTRO_FAMILY ]]; then
        echo -e "${RED}FAIL: ${DISCOVERED_DISTRO_FAMILY} distro subjects discovered but ${VALIDATED_DISTRO_FAMILY} validated — a family member escaped validation${NC}"
        return 1
    fi

    if [[ $VALIDATED_DISTRO_FAMILY -eq 0 ]]; then
        echo -e "${RED}FAIL: zero distro-family subjects validated (${SKIPPED_NOT_DISTRO_FAMILY} skipped) — enumeration is broken, not the tree${NC}"
        return 1
    fi

    if [[ $ERRORS -eq 0 ]]; then
        echo -e "${GREEN}All validations passed!${NC}"
        return 0
    else
        echo -e "${RED}Validation failed with ${ERRORS} error(s)${NC}"
        return 1
    fi
}

# =============================================================================
# FAMILY ROUTING (v1.230.0 PR-5a-2)
# =============================================================================
# BUG-VALIDATE-DISTRO-CONFIGS-WRONG-FILE-FAMILY: discovery was an unfiltered
# `find -name "*.conf"` over CONFIG_DIR (default "./"), so ANY .conf in the tree
# was evaluated against distro INI grammar. A valid systemd tmpfiles.d record
# (`d /var/lib/nftban 0750 root nftban -`) matches neither "[section]" nor
# "key=value" and was reported as a syntax ERROR — a wrong-family verdict, not a
# real defect. The validator must know which family it is validating.
#
# ⛔ MEMBERSHIP MUST NOT DEPEND ON VALIDITY. An earlier form of this fix decided
# family membership by grepping for the [distro] section -- i.e. by the very marker
# the validator exists to check. That is an EVASION PATH: a genuine distro subject
# whose [distro] section was deleted or corrupted would be re-classified as "not
# distro" and SKIPPED instead of FAILED, letting a malformed subject remove itself
# from the validation population.
#
# Membership is therefore decided by an authority INDEPENDENT of file contents: the
# distro family is the set of *.conf living in the authoritative distros directory.
# That authority is proven twice over -- packaging stages exactly that directory
# (build_nftban.sh:627, `cp etc/nftban/distros/*.conf %{buildroot}/etc/nftban/distros/`)
# and the runtime loader resolves only within it (nftban_distro_config.sh:20,
# NFTBAN_DISTRO_CONF_DIR, consumed at :85/:93/:100). A file in that directory is a
# distro subject whatever its contents, so corruption yields FAIL, never SKIP.
_is_distro_family() {
    local file="$1"
    local parent
    parent="$(basename "$(dirname "$file")")"
    [[ "$parent" == "distros" ]]
}

# Check if section exists in config
has_section() {
    local file="$1"
    local section="$2"
    grep -q "^\[$section\]" "$file"
}

# Get value from INI file
get_value() {
    local file="$1"
    local section="$2"
    local key="$3"

    awk -F= -v section="$section" -v key="$key" '
        /^\[.*\]/ { in_section=0 }
        $0 == "["section"]" { in_section=1; next }
        in_section {
            k = $1
            gsub(/^[ \t]+|[ \t]+$/, "", k)
            if (k == key) {
                gsub(/^[ \t]+|[ \t]+$/, "", $2)
                print $2
                exit
            }
        }
    ' "$file"
}

# Validate INI syntax
validate_syntax() {
    local file="$1"
    local filename
    filename=$(basename "$file")
    local syntax_errors=0

    # Check for basic INI format issues
    while IFS= read -r line; do
        # Skip empty lines and comments
        [[ -z "$line" || "$line" =~ ^# ]] && continue

        # Check for section headers
        if [[ "$line" =~ ^\[ ]]; then
            if [[ ! "$line" =~ ^\[[a-z_]+\]$ ]]; then
                echo -e "${RED}  ✗ Invalid section header: $line${NC}"
                # v1.19.20 FIX
                ((syntax_errors++)) || true
            fi
            continue
        fi

        # Check for key=value pairs (with optional spaces around =)
        if [[ ! "$line" =~ ^[a-z_]+[[:space:]]*=[[:space:]]*.* ]]; then
            echo -e "${RED}  ✗ Invalid line format: $line${NC}"
            # v1.19.20 FIX
            ((syntax_errors++)) || true
        fi
    done < "$file"

    if [[ $syntax_errors -eq 0 ]]; then
        echo -e "${GREEN}  ✓ Syntax valid${NC}"
        # v1.19.20 FIX
        ((PASSED++)) || true
        return 0
    else
        echo -e "${RED}  ✗ Syntax errors: $syntax_errors${NC}"
        ((ERRORS+=syntax_errors))
        return 1
    fi
}

# Validate required sections
validate_sections() {
    local file="$1"
    local missing=0

    for section in "${REQUIRED_SECTIONS[@]}"; do
        if has_section "$file" "$section"; then
            echo -e "${GREEN}  ✓ Section [$section] present${NC}"
            # v1.19.20 FIX
            ((PASSED++)) || true
        else
            echo -e "${RED}  ✗ Section [$section] missing${NC}"
            # v1.19.20 FIX
            ((ERRORS++)) || true
            # v1.19.20 FIX
            ((missing++)) || true
        fi
    done

    return $missing
}

# Validate required fields in a section
validate_fields() {
    local file="$1"
    local section="$2"
    local required="${REQUIRED_FIELDS[$section]}"
    local missing=0

    for field in $required; do
        local value
        value=$(get_value "$file" "$section" "$field")
        if [[ -n "$value" ]]; then
            echo -e "${GREEN}    ✓ $field = $value${NC}"
            # v1.19.20 FIX
            ((PASSED++)) || true
        else
            echo -e "${RED}    ✗ $field is missing or empty${NC}"
            # v1.19.20 FIX
            ((ERRORS++)) || true
            # v1.19.20 FIX
            ((missing++)) || true
        fi
    done

    return $missing
}

# Validate distro family
validate_family() {
    local file="$1"
    local family
    family=$(get_value "$file" "distro" "family")

    case "$family" in
        rhel|debian|suse)
            echo -e "${GREEN}    ✓ Valid family: $family${NC}"
            # v1.19.20 FIX
            ((PASSED++)) || true
            return 0
            ;;
        *)
            echo -e "${RED}    ✗ Invalid family: $family (expected: rhel, debian or suse)${NC}"
            # v1.19.20 FIX
            ((ERRORS++)) || true
            return 1
            ;;
    esac
}

# Validate package manager type
validate_pkgmgr() {
    local file="$1"
    local type
    type=$(get_value "$file" "package_manager" "type")

    case "$type" in
        dnf|yum|apt-get|zypper)
            echo -e "${GREEN}    ✓ Valid package manager: $type${NC}"
            # v1.19.20 FIX
            ((PASSED++)) || true
            return 0
            ;;
        *)
            echo -e "${YELLOW}    ⚠ Unusual package manager: $type${NC}"
            # v1.19.20 FIX
            ((WARNINGS++)) || true
            return 0
            ;;
    esac
}

# Validate query_cmd matches family
validate_query_cmd() {
    local file="$1"
    local family
    family=$(get_value "$file" "distro" "family")
    local query_cmd
    query_cmd=$(get_value "$file" "package_manager" "query_cmd")

    # query_cmd is optional — skip validation if not present
    [[ -z "$query_cmd" ]] && return 0

    case "$family" in
        rhel)
            if [[ "$query_cmd" == "rpm -qa" ]]; then
                echo -e "${GREEN}    ✓ Correct query_cmd for RHEL family${NC}"
                # v1.19.20 FIX
                ((PASSED++)) || true
            else
                echo -e "${RED}    ✗ Wrong query_cmd for RHEL: $query_cmd (expected: rpm -qa)${NC}"
                # v1.19.20 FIX
                ((ERRORS++)) || true
            fi
            ;;
        debian)
            if [[ "$query_cmd" == "dpkg -l" ]]; then
                echo -e "${GREEN}    ✓ Correct query_cmd for Debian family${NC}"
                # v1.19.20 FIX
                ((PASSED++)) || true
            else
                echo -e "${RED}    ✗ Wrong query_cmd for Debian: $query_cmd (expected: dpkg -l)${NC}"
                # v1.19.20 FIX
                ((ERRORS++)) || true
            fi
            ;;
    esac
}

# Validate a single config file
validate_config() {
    local file="$1"
    local filename
    filename=$(basename "$file")

    echo ""
    echo -e "${BLUE}Validating: $filename${NC}"
    echo "───────────────────────────────────────────────────────────"

    # 1. Syntax validation
    echo "Checking syntax..."
    # v1.230.0 PR-5a-2: these return non-zero on a FAILED SUBJECT. Called bare under
    # `set -Eeuo pipefail` that aborted the whole run on the first malformed subject,
    # so a corrupted distro config killed the validator instead of being REPORTED and
    # the summary/population assertions never ran. Failure counts live in $ERRORS.
    validate_syntax "$file" || true

    # 2. Section validation
    echo ""
    echo "Checking required sections..."
    validate_sections "$file" || true

    # 3. Field validation per section
    for section in "${REQUIRED_SECTIONS[@]}"; do
        if has_section "$file" "$section"; then
            echo ""
            echo "Checking [$section] fields..."
            validate_fields "$file" "$section" || true

            # Special validations
            if [[ "$section" == "distro" ]]; then
                validate_family "$file" || true
            elif [[ "$section" == "package_manager" ]]; then
                validate_pkgmgr "$file"
                validate_query_cmd "$file"
            elif [[ "$section" == "paths" ]]; then
                validate_bug14_paths "$file"
            fi
        fi
    done
}

# BUG-14 + BUG-19: validate that DA path keys are real on EVERY distro family.
# DirectAdmin supports both RHEL and Debian/Ubuntu, so DA keys must always be
# real paths. The 'n/a' literal is no longer accepted for DA keys.
validate_bug14_paths() {
    local file="$1"
    for key in directadmin_login_log directadmin_security_log; do
        local v
        v=$(get_value "$file" "paths" "$key")
        if [[ -z "$v" ]]; then
            echo -e "${RED}    ✗ BUG-19: missing required key: $key${NC}"
            ((ERRORS++)) || true
        elif [[ "$v" == "n/a" ]]; then
            echo -e "${RED}    ✗ BUG-19: $key must be a real path (DA supports all families), got 'n/a'${NC}"
            ((ERRORS++)) || true
        else
            echo -e "${GREEN}    ✓ BUG-19: $key = $v${NC}"
            ((PASSED++)) || true
        fi
    done
}

# =============================================================================
# MAIN
# =============================================================================

print_header

# Find all .conf files
echo "Searching for config files in: $CONFIG_DIR"
echo ""

config_files=()
while IFS= read -r -d '' file; do
    config_files+=("$file")
done < <(find "$CONFIG_DIR" -name "*.conf" -type f -print0 2>/dev/null)

if [[ ${#config_files[@]} -eq 0 ]]; then
    echo -e "${RED}No config files found in $CONFIG_DIR${NC}"
    exit 1
fi

echo "Found ${#config_files[@]} config file(s)"

# Validate each config
for config in "${config_files[@]}"; do
    if _is_distro_family "$config"; then
        DISCOVERED_DISTRO_FAMILY=$((DISCOVERED_DISTRO_FAMILY+1))
        VALIDATED_DISTRO_FAMILY=$((VALIDATED_DISTRO_FAMILY+1))
        validate_config "$config"
    else
        SKIPPED_NOT_DISTRO_FAMILY=$((SKIPPED_NOT_DISTRO_FAMILY+1))
        echo -e "${YELLOW}  ○ SKIPPED (outside the authoritative distros/ family): $(basename "$config")${NC}"
    fi
done

# Print summary
print_summary
