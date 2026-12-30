#!/usr/bin/env bash

# =============================================================================
# NFTBan - Module Report Core Module
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# Purpose: Module inventory scanning and reporting with validation
#
# meta:name="nftban_report_module"
# meta:type="core"
# meta:header="Module Report Core"
# meta:version="1.39.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:homepage="https://nftban.com"
#
# **Description & Purpose**
# meta:description="Scans, inventories, and validates NFTBan modules by meta tags"
# meta:input="Module scan options, output format, validation flags"
# meta:output="Module inventory reports with validation results"
#
# **Inventory & Requirements**
# meta:depends="bash,grep,sed"
#
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
#
# meta:created_date="2025-11-05"
# meta:updated_date="2025-11-24"
# meta:contributors="Claude (Anthropic) - Testing and integration, ChatGPT (OpenAI) - Code review"
# =============================================================================

# Strict mode
set -Eeuo pipefail
IFS=$'\n\t'
umask 027

# =============================================================================
# GLOBALS
# =============================================================================

declare -g -A NFTBAN_MODULE_INVENTORY=()  # key: file_path -> "name|version|type|created|depends|owner|homepage|description"
declare -g NFTBAN_MODULE_TIMESTAMP
NFTBAN_MODULE_TIMESTAMP="$(date --iso-8601=seconds)"
declare -g NFTBAN_MODULE_OUTPUT_FORMAT="${NFTBAN_MODULE_OUTPUT_FORMAT:-table}"

# Color symbols
if type -t nftban_render_banner >/dev/null 2>&1; then
    # shellcheck disable=SC2034  # Symbols for UI rendering
    NFTBAN_MODULE_SYM_OK="✔"
    # shellcheck disable=SC2034  # Symbols for UI rendering
    NFTBAN_MODULE_SYM_KO="✖"
else
    # shellcheck disable=SC2034  # Symbols for UI rendering
    NFTBAN_MODULE_SYM_OK="✔"
    # shellcheck disable=SC2034  # Symbols for UI rendering
    NFTBAN_MODULE_SYM_KO="✖"
    C_RESET="\e[0m"
    C_RED="\e[31m"
    C_GREEN="\e[32m"
    C_YELLOW="\e[33m"
    # shellcheck disable=SC2034  # Reserved for future use
    C_BLUE="\e[34m"
    C_BOLD="\e[1m"
fi

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

nftban_module_trim() {
    local s="${*-}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

nftban_module_extract_meta() {
    # Extract meta tag value from file
    # Args: $1 = file path, $2 = meta tag name
    # Output: meta tag value or empty string

    local file="$1"
    local tag="$2"
    local line value

    # v1.150 (13.6): non-greedy / anchored extraction. The previous greedy
    # `meta:${tag}=(.*)` captured to end-of-line, so on a single-line-meta lib
    # (`# meta:name="foo" meta:type="core"`) the NAME cell swallowed everything
    # past the first closing quote → garbage. Prefer the quoted form
    # `meta:${tag}="([^"]*)"` (stops at the first closing quote); fall back to
    # the unquoted single-token form for bare values.
    line=$(grep -E "^#[[:space:]]*meta:${tag}=" "$file" 2>/dev/null | head -1) || true
    [[ -z "$line" ]] && { echo ""; return 0; }
    if [[ "$line" =~ meta:${tag}=\"([^\"]*)\" ]]; then
        value="${BASH_REMATCH[1]}"
    else
        # Unquoted: take the first whitespace-delimited token after '='.
        value=$(printf '%s\n' "$line" | sed -E "s/^#[[:space:]]*meta:${tag}=//" | awk '{print $1}')
    fi
    printf '%s\n' "$value"
}

nftban_module_extract_license() {
    # Extract SPDX license from file
    # Args: $1 = file path
    # Output: license identifier or empty string

    local file="$1"
# REUSE-IgnoreStart
    grep -E "^#[[:space:]]*SPDX-License-Identifier:" "$file" 2>/dev/null | head -1 | sed -E 's/^#[[:space:]]*SPDX-License-Identifier:[[:space:]]*(.*)/\1/' | xargs || echo ""
# REUSE-IgnoreEnd
}

# =============================================================================
# MODULE SCANNING FUNCTIONS
# =============================================================================

nftban_module_scan() {
    # Scan all shell scripts for meta tags
    # Populates: NFTBAN_MODULE_INVENTORY

    local lib_dir="${NFTBAN_LIB_DIR:-/usr/lib/nftban}"

    # Find all .sh files in lib directory
    while IFS= read -r -d '' file; do
        # Skip if file doesn't exist or isn't readable
        [[ ! -r "$file" ]] && continue

        # Check if file has meta tags
        if ! grep -q "^#[[:space:]]*meta:" "$file" 2>/dev/null; then
            continue
        fi

        # Extract meta tags
        local name version module_type created depends owner homepage description
        name="$(nftban_module_extract_meta "$file" "name")"
        version="$(nftban_module_extract_meta "$file" "version")"
        module_type="$(nftban_module_extract_meta "$file" "type")"
        created="$(nftban_module_extract_meta "$file" "created_date")"
        depends="$(nftban_module_extract_meta "$file" "depends")"
        owner="$(nftban_module_extract_meta "$file" "owner")"
        homepage="$(nftban_module_extract_meta "$file" "homepage")"
        description="$(nftban_module_extract_meta "$file" "description")"

        # Skip if no name (invalid module)
        [[ -z "$name" ]] && continue

        # Store in inventory
        NFTBAN_MODULE_INVENTORY["$file"]="${name}|${version}|${module_type}|${created}|${depends}|${owner}|${homepage}|${description}"

    # v1.237 (BUG-MODULE-STATUS-LISTS-SHIPPED-TESTS-AS-MODULES): the shipped test suite under
    # $lib_dir/tests is not a module. Pruning it removes the test scripts from the inventory
    # (v1.236.2: 472 entries listed as ENABLED modules) and skips reading their meta tags.
    done < <(find "$lib_dir" -path "$lib_dir/tests" -prune -o -type f -name "*.sh" -print0 2>/dev/null || true)
}

nftban_module_check_enabled() {
    # Is this module FILE present in a loaded path?
    # Args: $1 = file path
    # Output: "PRESENT" or "NOT LOADED"
    # v1.241 U16 (UX-STATE-VOCABULARY-NOT-SHARED): this reads the file path and exec bit only.
    # It said ENABLED / DISABLED, which are configuration words: a present file is not an
    # enabled module, and an enabled module is not ACTIVE. Module state: nftban status.

    local file="$1"

    # An executable file is present
    if [[ -x "$file" ]]; then
        echo "PRESENT"
        return 0
    fi

    # Files in the directories NFTBan sources are present in a loaded path
    # - core/     : Core functionality modules
    # - cli/      : Command-line interface handlers
    # - lib/      : Shared libraries
    # - helpers/  : Helper utilities
    # - cron/     : Scheduled task modules
    # - setup/    : Installation and setup scripts
    # - exporters/: Metrics exporters
    if [[ "$file" =~ /core/ ]] || [[ "$file" =~ /cli/ ]] || [[ "$file" =~ /lib/ ]] || \
       [[ "$file" =~ /helpers/ ]] || [[ "$file" =~ /cron/ ]] || [[ "$file" =~ /setup/ ]] || \
       [[ "$file" =~ /exporters/ ]]; then
        echo "PRESENT"
        return 0
    fi

    # nftban_help.sh is also sourced (not executed)
    if [[ "$file" =~ nftban_help\.sh$ ]]; then
        echo "PRESENT"
        return 0
    fi

    # Otherwise: in the inventory but not in a path NFTBan loads
    echo "NOT LOADED"
}

# =============================================================================
# NEW: VALIDATION FUNCTIONS (INFORMATIONAL ONLY)
# =============================================================================

nftban_module_validate_metadata() {
    # Validate module metadata completeness (INFORMATIONAL ONLY)
    # Returns: Report of modules with missing or incomplete metadata
    # Does NOT fix anything - only reports issues

    echo
    echo "════════════════════════════════════════════════════════════════════════════════════"
    printf "%s Metadata Validation Report — %s %s\n" "${C_BOLD:-}" "$NFTBAN_MODULE_TIMESTAMP" "${C_RESET:-}"
    echo "════════════════════════════════════════════════════════════════════════════════════"
    echo

    # Scan modules if not already done
    if [[ ${#NFTBAN_MODULE_INVENTORY[@]} -eq 0 ]]; then
        nftban_module_scan
    fi

    local total=0
    local complete=0
    local incomplete=0

    printf "%-40s %-8s %-8s %-8s %-10s %-10s\n" "MODULE" "NAME" "VERSION" "TYPE" "OWNER" "LICENSE"
    echo "------------------------------------------------------------------------------------"

    for file in "${!NFTBAN_MODULE_INVENTORY[@]}"; do
        total=$((total + 1))
        local data="${NFTBAN_MODULE_INVENTORY[$file]}"
        IFS='|' read -r name version module_type created depends owner homepage description <<< "$data"

        # Extract license
        local license
        license="$(nftban_module_extract_license "$file")"

        # Check completeness
        local missing_fields=()
        [[ -z "$name" ]] && missing_fields+=("name")
        [[ -z "$version" ]] && missing_fields+=("version")
        [[ -z "$module_type" ]] && missing_fields+=("type")
        [[ -z "$owner" ]] && missing_fields+=("owner")
        [[ -z "$license" ]] && missing_fields+=("license")

        # Status symbols
        local name_status="${C_GREEN:-}${NFTBAN_MODULE_SYM_OK}${C_RESET:-}"
        local version_status="${C_GREEN:-}${NFTBAN_MODULE_SYM_OK}${C_RESET:-}"
        local type_status="${C_GREEN:-}${NFTBAN_MODULE_SYM_OK}${C_RESET:-}"
        local owner_status="${C_GREEN:-}${NFTBAN_MODULE_SYM_OK}${C_RESET:-}"
        local license_status="${C_GREEN:-}${NFTBAN_MODULE_SYM_OK}${C_RESET:-}"

        [[ -z "$name" ]] && name_status="${C_RED:-}${NFTBAN_MODULE_SYM_KO}${C_RESET:-}"
        [[ -z "$version" ]] && version_status="${C_RED:-}${NFTBAN_MODULE_SYM_KO}${C_RESET:-}"
        [[ -z "$module_type" ]] && type_status="${C_RED:-}${NFTBAN_MODULE_SYM_KO}${C_RESET:-}"
        [[ -z "$owner" ]] && owner_status="${C_YELLOW:-}${NFTBAN_MODULE_SYM_KO}${C_RESET:-}"
        [[ -z "$license" ]] && license_status="${C_RED:-}${NFTBAN_MODULE_SYM_KO}${C_RESET:-}"

        if [[ ${#missing_fields[@]} -eq 0 ]]; then
            complete=$((complete + 1))
        else
            incomplete=$((incomplete + 1))
            local basename
            basename="$(basename "$file")"
            printf "%-40s %-8s %-8s %-8s %-10s %-10s\n" \
                "${basename:0:39}" "$name_status" "$version_status" "$type_status" "$owner_status" "$license_status"
        fi
    done

    echo
    echo "Summary:"
    echo "  Total Modules:      $total"
    echo "  Complete Metadata:  ${C_GREEN:-}$complete${C_RESET:-}"
    echo "  Incomplete Metadata: ${C_YELLOW:-}$incomplete${C_RESET:-}"
    echo
    echo "Note: This is informational only. No files were modified."
    echo
}

nftban_module_check_duplicates() {
    # Check for duplicate module names and version conflicts (INFORMATIONAL ONLY)
    # Reports: Multiple files with same meta:name, version mismatches
    # Does NOT fix anything

    echo
    echo "════════════════════════════════════════════════════════════════════════════════════"
    printf "%s Duplicate Module & Version Conflict Report — %s %s\n" "${C_BOLD:-}" "$NFTBAN_MODULE_TIMESTAMP" "${C_RESET:-}"
    echo "════════════════════════════════════════════════════════════════════════════════════"
    echo

    # Scan modules if not already done
    if [[ ${#NFTBAN_MODULE_INVENTORY[@]} -eq 0 ]]; then
        nftban_module_scan
    fi

    # Build index: module_name -> array of (file_path|version)
    declare -A name_index

    for file in "${!NFTBAN_MODULE_INVENTORY[@]}"; do
        local data="${NFTBAN_MODULE_INVENTORY[$file]}"
        IFS='|' read -r name version module_type created depends owner homepage description <<< "$data"

        # Skip if no name
        [[ -z "$name" ]] && continue

        # Append to name index
        if [[ -n "${name_index[$name]:-}" ]]; then
            name_index["$name"]+=$'\n'"${file}|${version}"
        else
            name_index["$name"]="${file}|${version}"
        fi
    done

    local total_duplicates=0
    local total_version_conflicts=0

    # Check for duplicates
    for module_name in "${!name_index[@]}"; do
        local entries="${name_index[$module_name]}"
        local entry_count
        entry_count=$(echo "$entries" | wc -l)

        # If more than one file has this module name, it's a duplicate
        if [[ $entry_count -gt 1 ]]; then
            total_duplicates=$((total_duplicates + 1))

            echo "${C_RED:-}⚠ DUPLICATE MODULE NAME: ${module_name}${C_RESET:-}"
            echo "  Found in $entry_count files:"

            # Check for version conflicts
            local versions=()
            while IFS='|' read -r filepath fileversion; do
                versions+=("$fileversion")
                local basename
                basename="$(basename "$filepath")"
                printf "    - %-50s (version: %s)\n" "$basename" "${fileversion:-MISSING}"
            done <<< "$entries"

            # Check if all versions are the same
            local unique_versions
            unique_versions=$(printf '%s\n' "${versions[@]}" | sort -u | wc -l)

            if [[ $unique_versions -gt 1 ]]; then
                total_version_conflicts=$((total_version_conflicts + 1))
                echo "    ${C_YELLOW:-}⚠ VERSION CONFLICT: Multiple versions detected!${C_RESET:-}"
            elif [[ "${versions[0]}" == "" ]]; then
                echo "    ${C_YELLOW:-}⚠ WARNING: Version metadata missing${C_RESET:-}"
            fi
            echo
        fi
    done

    # Summary
    echo "------------------------------------------------------------------------------------"
    echo
    echo "Summary:"
    echo "  Total Unique Module Names:  ${#name_index[@]}"
    echo "  Duplicate Module Names:     ${C_RED:-}${total_duplicates}${C_RESET:-}"
    echo "  Version Conflicts:          ${C_YELLOW:-}${total_version_conflicts}${C_RESET:-}"
    echo

    if [[ $total_duplicates -eq 0 ]]; then
        echo "${C_GREEN:-}✔ No duplicate module names found${C_RESET:-}"
    else
        echo "${C_RED:-}✖ Fix: Remove or rename duplicate module files${C_RESET:-}"
        echo "  Recommendation: Keep only the most recent version of each module"
    fi

    if [[ $total_version_conflicts -gt 0 ]]; then
        echo "${C_YELLOW:-}⚠ Version conflicts detected - update metadata in duplicate files${C_RESET:-}"
    fi

    echo
    echo "Note: This is informational only. No files were modified."
    echo

    # Return non-zero if issues found
    [[ $total_duplicates -gt 0 || $total_version_conflicts -gt 0 ]] && return 1
    return 0
}

nftban_module_check_license() {
    # Check license compliance (INFORMATIONAL ONLY)
    # Reports: MPL-2.0 vs GPL vs missing licenses
    # Does NOT fix anything

    echo
    echo "════════════════════════════════════════════════════════════════════════════════════"
    printf "%s License Compliance Report — %s %s\n" "${C_BOLD:-}" "$NFTBAN_MODULE_TIMESTAMP" "${C_RESET:-}"
    echo "════════════════════════════════════════════════════════════════════════════════════"
    echo

    # Scan modules if not already done
    if [[ ${#NFTBAN_MODULE_INVENTORY[@]} -eq 0 ]]; then
        nftban_module_scan
    fi

    local total=0
    local mpl_count=0
    local gpl_count=0
    local missing_count=0
    local other_count=0

    local -a mpl_files=()
    local -a gpl_files=()
    local -a missing_files=()
    local -a other_files=()

    for file in "${!NFTBAN_MODULE_INVENTORY[@]}"; do
        total=$((total + 1))
        local license
        license="$(nftban_module_extract_license "$file")"

        if [[ "$license" == "MPL-2.0" ]]; then
            mpl_count=$((mpl_count + 1))
            mpl_files+=("$file")
        elif [[ "$license" =~ GPL ]]; then
            gpl_count=$((gpl_count + 1))
            gpl_files+=("$file")
        elif [[ -z "$license" ]]; then
            missing_count=$((missing_count + 1))
            missing_files+=("$file")
        else
            other_count=$((other_count + 1))
            other_files+=("$file")
        fi
    done

    echo "Summary:"
    echo "  Total Modules:      $total"
    echo "  ${C_GREEN:-}✔ MPL-2.0 (correct):${C_RESET:-}   $mpl_count ($(( mpl_count * 100 / total ))%)"
    echo "  ${C_RED:-}✖ GPL (wrong):${C_RESET:-}       $gpl_count"
    echo "  ${C_YELLOW:-}⚠ Missing License:${C_RESET:-}  $missing_count"
    [[ $other_count -gt 0 ]] && echo "  ${C_YELLOW:-}⚠ Other License:${C_RESET:-}    $other_count"
    echo

    if [[ $gpl_count -gt 0 ]]; then
        echo "${C_RED:-}CRITICAL: Scripts with GPL license (should be MPL-2.0):${C_RESET:-}"
        for file in "${gpl_files[@]}"; do
            local license
            license="$(nftban_module_extract_license "$file")"
            printf "  ✖ %-60s License: %s\n" "$(basename "$file")" "$license"
            echo "    Path: $file"
        done
        echo
    fi

    if [[ $missing_count -gt 0 ]]; then
        echo "${C_YELLOW:-}WARNING: Scripts missing SPDX license:${C_RESET:-}"
        for file in "${missing_files[@]}"; do
            printf "  ⚠ %s\n" "$(basename "$file")"
            echo "    Path: $file"
        done
        echo
    fi

    echo "Note: This is informational only. No files were modified."
# REUSE-IgnoreStart
    echo "      Standard: All scripts should have SPDX-License-Identifier: MPL-2.0"
# REUSE-IgnoreEnd
    echo
}

nftban_module_check_author() {
    # Check author attribution (INFORMATIONAL ONLY)
    # Reports: Correct author vs wrong vs missing
    # Does NOT fix anything

    echo
    echo "════════════════════════════════════════════════════════════════════════════════════"
    printf "%s Author Attribution Report — %s %s\n" "${C_BOLD:-}" "$NFTBAN_MODULE_TIMESTAMP" "${C_RESET:-}"
    echo "════════════════════════════════════════════════════════════════════════════════════"
    echo

    # Scan modules if not already done
    if [[ ${#NFTBAN_MODULE_INVENTORY[@]} -eq 0 ]]; then
        nftban_module_scan
    fi

    local total=0
    local correct_count=0
    local wrong_count=0
    local missing_count=0

    local -a correct_files=()
    local -a wrong_files=()
    local -a missing_files=()

    for file in "${!NFTBAN_MODULE_INVENTORY[@]}"; do
        total=$((total + 1))
        local data="${NFTBAN_MODULE_INVENTORY[$file]}"
        IFS='|' read -r name version module_type created depends owner homepage description <<< "$data"

        if [[ "$owner" == *"Antonios Voulvoulis"* ]] || [[ "$owner" == *"Voulvoulis"* ]]; then
            correct_count=$((correct_count + 1))
            correct_files+=("$file")
        elif [[ -n "$owner" ]]; then
            wrong_count=$((wrong_count + 1))
            wrong_files+=("$file|$owner")
        else
            missing_count=$((missing_count + 1))
            missing_files+=("$file")
        fi
    done

    echo "Summary:"
    echo "  Total Modules:        $total"
    echo "  ${C_GREEN:-}✔ Correct Author:${C_RESET:-}      $correct_count ($(( correct_count * 100 / total ))%)"
    echo "  ${C_RED:-}✖ Wrong Author:${C_RESET:-}        $wrong_count"
    echo "  ${C_YELLOW:-}⚠ Missing Author:${C_RESET:-}     $missing_count"
    echo

    if [[ $wrong_count -gt 0 ]]; then
        echo "${C_RED:-}CRITICAL: Scripts with wrong author attribution:${C_RESET:-}"
        for item in "${wrong_files[@]}"; do
            IFS='|' read -r file owner <<< "$item"
            printf "  ✖ %-60s Author: %s\n" "$(basename "$file")" "$owner"
            echo "    Path: $file"
        done
        echo
    fi

    if [[ $missing_count -gt 0 ]]; then
        echo "${C_YELLOW:-}WARNING: Scripts missing author attribution:${C_RESET:-}"
        for file in "${missing_files[@]}"; do
            printf "  ⚠ %s\n" "$(basename "$file")"
            echo "    Path: $file"
        done
        echo
    fi

    echo "Note: This is informational only. No files were modified."
    echo "      Standard: meta:owner=\"Antonios Voulvoulis <contact@nftban.com>\""
    echo
}

nftban_module_analyze_dependencies() {
    # Analyze module dependencies
    # Shows: What each module depends on and reverse dependencies

    echo
    echo "════════════════════════════════════════════════════════════════════════════════════"
    printf "%s Module Dependency Analysis — %s %s\n" "${C_BOLD:-}" "$NFTBAN_MODULE_TIMESTAMP" "${C_RESET:-}"
    echo "════════════════════════════════════════════════════════════════════════════════════"
    echo

    # Scan modules if not already done
    if [[ ${#NFTBAN_MODULE_INVENTORY[@]} -eq 0 ]]; then
        nftban_module_scan
    fi

    local total=0
    local with_deps=0
    local without_deps=0

    # Collect dependency stats
    declare -A dep_count=()
    
    for file in "${!NFTBAN_MODULE_INVENTORY[@]}"; do
        total=$((total + 1))
        local data="${NFTBAN_MODULE_INVENTORY[$file]}"
        IFS='|' read -r name version module_type created depends owner homepage description <<< "$data"

        if [[ -n "$depends" ]]; then
            with_deps=$((with_deps + 1))
            # Count individual dependencies
            IFS=',' read -ra DEPS <<< "$depends"
            for dep in "${DEPS[@]}"; do
                dep=$(echo "$dep" | xargs)  # trim whitespace
                if [[ -n "${dep_count[$dep]:-}" ]]; then
                    dep_count[$dep]=$((dep_count[$dep] + 1))
                else
                    dep_count[$dep]=1
                fi
            done
        else
            without_deps=$((without_deps + 1))
        fi
    done

    echo "Summary:"
    echo "  Total Modules:           $total"
    echo "  Modules with Dependencies: $with_deps"
    echo "  Modules without Dependencies: $without_deps"
    echo

    # Show most common dependencies
    if [[ ${#dep_count[@]} -gt 0 ]]; then
        echo "Most Common Dependencies:"
        # v1.241 (BUG-MODULE-DEPENDS-TOP-LIST-SORT-KEY-WRONG): sort on the count itself
        # (count TAB name, highest first, name as tie-break). `sort -t'(' -k2 -rn` keyed on
        # "used by ...", which is not a number, so the list came out in reverse name order.
        # The top 10 are taken in bash, not with `| head` (no early-closed pipe).
        local -a _top=()
        local _i _n _d
        mapfile -t _top < <(for dep in "${!dep_count[@]}"; do
            printf '%d\t%s\n' "${dep_count[$dep]}" "$dep"
        done | sort -t$'\t' -k1,1nr -k2,2)
        for ((_i = 0; _i < ${#_top[@]} && _i < 10; _i++)); do
            IFS=$'\t' read -r _n _d <<<"${_top[_i]}"
            printf "  %-20s (used by %d modules)\n" "$_d" "$_n"
        done
        echo
    fi

    # Show modules grouped by dependencies
    echo "Modules by Dependencies:"
    echo

    for file in "${!NFTBAN_MODULE_INVENTORY[@]}"; do
        local data="${NFTBAN_MODULE_INVENTORY[$file]}"
        IFS='|' read -r name version module_type created depends owner homepage description <<< "$data"

        if [[ -n "$depends" ]]; then
            printf "  ${C_BOLD:-}%-30s${C_RESET:-} → %s\n" "$name" "$depends"
        fi
    done | sort

    echo
}

# =============================================================================
# REPORT RENDERING FUNCTIONS
# =============================================================================

nftban_module_render_table() {
    # Render module inventory as terminal table
    # Uses: NFTBAN_MODULE_OUTPUT_FORMAT

    if [[ "$NFTBAN_MODULE_OUTPUT_FORMAT" == "table" ]]; then
        local short_ts
        short_ts=$(date +"%Y-%m-%d %H:%M")
        echo ""
        echo "╔════════════════════════════════════════════════════════╗"
        printf "║  NFTBan Modules                 %-12s    ║\n" "$short_ts"
        echo "╚════════════════════════════════════════════════════════╝"
        echo ""
        # v1.150 (MOD-10): column header is "PRESENT", not "STATUS". This column
        # is derived from file path / exec-bit only (every shipped module reads
        # ENABLED) — it reflects whether the module file is present/loaded, NOT
        # feature-health. The "STATUS" header invited that misread.
        printf "%-25s %-10s %-8s %-10s %-40s\n" \
            "NAME" "VERSION" "TYPE" "PRESENT" "PATH"
        echo "────────────────────────────────────────────────────────"
    elif [[ "$NFTBAN_MODULE_OUTPUT_FORMAT" == "md" ]]; then
        echo "| NAME | VERSION | TYPE | PRESENT | PATH | DEPENDS |"
        echo "|:---|:---|:---:|:---:|:---|:---|"
    elif [[ "$NFTBAN_MODULE_OUTPUT_FORMAT" == "csv" ]]; then
        echo "NAME,VERSION,TYPE,PRESENT,PATH,DEPENDS"
    fi

    # Sort by module name
    local -a sorted_paths=()
    local file
    for file in "${!NFTBAN_MODULE_INVENTORY[@]}"; do
        sorted_paths+=("$file")
    done

    # Sort by name (extract from inventory)
    IFS=$'\n' read -r -d '' -a sorted_paths < <(
        for file in "${sorted_paths[@]}"; do
            local data="${NFTBAN_MODULE_INVENTORY[$file]}"
            local name="${data%%|*}"
            echo "$name|$file"
        done | sort | cut -d'|' -f2 && printf '\0'
    ) || true

    local file
    for file in "${sorted_paths[@]}"; do
        local data="${NFTBAN_MODULE_INVENTORY[$file]}"

        # Parse inventory data
        IFS='|' read -r name version module_type created depends owner homepage description <<< "$data"

        # Get enabled status
        local status
        status="$(nftban_module_check_enabled "$file")"

        # Use full path
        local display_path="$file"

        # Render row
        if [[ "$NFTBAN_MODULE_OUTPUT_FORMAT" == "table" ]]; then
            # Status badge
            local status_badge
            if [[ "$status" == "PRESENT" ]]; then
                status_badge="${C_GREEN:-}${NFTBAN_MODULE_SYM_OK}${C_RESET:-} PRESENT"
            else
                status_badge="${C_YELLOW:-}${NFTBAN_MODULE_SYM_KO}${C_RESET:-} NOT LOADED"
            fi

            printf "%-25s %-10s %-8s %-10s %s\n" \
                "${name:0:24}" \
                "${version:0:9}" \
                "${module_type:0:7}" \
                "$status_badge" \
                "$display_path"

        elif [[ "$NFTBAN_MODULE_OUTPUT_FORMAT" == "md" ]]; then
            printf "| %s | %s | %s | %s | %s | %s |\n" \
                "$name" "$version" "$module_type" "$status" "$display_path" "$depends"

        else # csv
            printf "%s,%s,%s,%s,%s,%s\n" \
                "$name" "$version" "$module_type" "$status" "\"$file\"" "\"$depends\""
        fi
    done

    if [[ "$NFTBAN_MODULE_OUTPUT_FORMAT" == "table" ]]; then
        echo
        local total="${#NFTBAN_MODULE_INVENTORY[@]}"
        local enabled=0
        for file in "${!NFTBAN_MODULE_INVENTORY[@]}"; do
            if [[ "$(nftban_module_check_enabled "$file")" == "PRESENT" ]]; then
                # v1.19.20 FIX
                (( enabled++ )) || true
            fi
        done
        echo "Total module files: $total | Present in a loaded path: $enabled | Not loaded: $((total - enabled))"
        echo

        # Module Type Legend
        echo "────────────────────────────────────────────────────────────────────────────────────"
        echo "MODULE TYPES:"
        echo "  cli      - Command-line interface handlers (nftban <command>)"
        echo "  core     - Core functionality modules (loaded by CLI commands)"
        echo "  lib      - Shared libraries (sourced by multiple modules)"
        echo "  helper   - Helper utilities (logging, JSON output, etc.)"
        echo "  setup    - Installation and setup scripts"
        echo "  exporter - Prometheus/metrics exporters"
        echo "  cron     - Scheduled task modules (timers)"
        echo ""
        echo "PRESENT:"
        echo "  ✔ PRESENT    - The module file is installed in a path NFTBan loads"
        echo "  ✖ NOT LOADED - The module file exists but not in a loaded path"
        echo "  (A present file is not an enabled or working module. Module state: nftban status)"
        echo ""
    fi
}

nftban_module_render_detailed() {
    # Render detailed module information

    echo
    echo "════════════════════════════════════════════════════════════════════════════════════"
    printf "%s Module Details — %s %s\n" "${C_BOLD:-}" "$NFTBAN_MODULE_TIMESTAMP" "${C_RESET:-}"
    echo "════════════════════════════════════════════════════════════════════════════════════"
    echo

    # Sort by name
    local -a sorted_paths=()
    for file in "${!NFTBAN_MODULE_INVENTORY[@]}"; do
        sorted_paths+=("$file")
    done

    IFS=$'\n' read -r -d '' -a sorted_paths < <(
        for file in "${sorted_paths[@]}"; do
            local data="${NFTBAN_MODULE_INVENTORY[$file]}"
            local name="${data%%|*}"
            echo "$name|$file"
        done | sort | cut -d'|' -f2 && printf '\0'
    ) || true

    for file in "${sorted_paths[@]}"; do
        local data="${NFTBAN_MODULE_INVENTORY[$file]}"
        IFS='|' read -r name version module_type created depends owner homepage description <<< "$data"

        local status
        status="$(nftban_module_check_enabled "$file")"

        # Extract license
        local license
        license="$(nftban_module_extract_license "$file")"

        echo "Module: ${C_BOLD:-}$name${C_RESET:-}"
        echo "  Version:     $version"
        echo "  Type:        $module_type"
        echo "  File:        $status"
        echo "  Created:     $created"
        [[ -n "$license" ]] && echo "  License:     $license"
        echo "  Path:        $file"
        [[ -n "$depends" ]] && echo "  Depends:     $depends"
        [[ -n "$owner" ]] && echo "  Owner:       $owner"
        [[ -n "$homepage" ]] && echo "  Homepage:    $homepage"
        [[ -n "$description" ]] && echo "  Description: $description"
        echo
    done
}

# =============================================================================
# HTML REPORT GENERATION
# =============================================================================

# -----------------------------------------------------------------------------
# _nftban_module_configured_state <module-name> -> ENABLED | DISABLED | UNKNOWN
#
# Configuration state ONLY. This deliberately does not consult the filesystem,
# process table or systemd: this report's subject is shell source files, and an
# executable bit is not an enablement decision.
#
# nftban_module_effective_enabled is the single authority. It returns 0 enabled,
# 1 disabled, 2 for a module outside its population. Its coverage is partial
# (see P12-A04), so most scanned files legitimately resolve UNKNOWN -- which is
# the honest answer, not a defect of this function.
#
# ⛔ EVERY failure path resolves UNKNOWN. An absent authority, an unreadable
#    config or an unrecognised module must never render as DISABLED: that would
#    present a failed observation as a configuration decision the operator made.
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# _nftban_report_esc <value> -- HTML-escape one interpolated value.
#
# All report HTML is built by shell string substitution, so nothing escapes by
# default and every interpolated field is a potential sink.
#
# ⛔ THIS MUST NOT FAIL OPEN. An earlier form of this helper delegated to
#    nftban_sanitize_html and silently returned the value UNESCAPED when
#    lib/validation.sh could not be sourced -- a missing dependency would have
#    quietly disabled escaping across every report. Escaping is done inline so it
#    cannot degrade, and report_generator_content_truth asserts this produces
#    output IDENTICAL to nftban_sanitize_html, so the two cannot drift apart.
#
# Order matters: & FIRST. Escaping it after the others would re-escape the
# ampersands they introduce and "<" would render as "&amp;lt;".
# -----------------------------------------------------------------------------
_nftban_report_esc() {
    local v="${1-}"
    # ⛔ THE BACKSLASHES ARE LOAD-BEARING. In bash 5.2+ an unescaped & in the
    # replacement of ${var//pat/repl} expands to the MATCHED TEXT, exactly as in
    # sed -- so "${v//</&lt;}" yields "<lt;", silently emitting a raw "<" into the
    # document while looking like it escapes. \& forces a literal ampersand and is
    # correct on older bash too. This is why the sed-based authority was written
    # the way it was; the equivalence assertion in the test binds the two forms.
    v="${v//&/\&amp;}"
    v="${v//</\&lt;}"
    v="${v//>/\&gt;}"
    v="${v//\"/\&quot;}"
    v="${v//\'/\&#39;}"
    printf '%s' "$v"
}

# -----------------------------------------------------------------------------
# _nftban_report_publish <report_file> <html_content> -- validate, then publish.
#
# Mirrors the discipline cmd_report.sh already documents, which was the only
# generator that had it:
#
#   mktemp IN THE DESTINATION DIRECTORY  rename(2) is atomic only within one
#                                        filesystem, and an unpredictable name
#                                        cannot be pre-created as a symlink in a
#                                        directory writable by the nftban user
#   chmod BEFORE publish                 mktemp creates 0600; the previous
#                                        `echo >` form produced 0640 under this
#                                        file's umask 027. Setting the mode
#                                        explicitly keeps publication from
#                                        depending on how the temporary happened
#                                        to be created.
#   VALIDATE BEFORE RENAME               success must mean the document is
#                                        semantically complete, not that a file
#                                        appeared. `[[ -f ]]` is what let three
#                                        generators ship wrong content for
#                                        releases.
#
# On any failure the temporary is removed and the PREVIOUS report is left intact:
# a stale-but-valid report beats a truncated one presented as current.
# -----------------------------------------------------------------------------
_nftban_report_publish() {
    local report_file="$1" content="$2"
    local report_dir; report_dir="$(dirname "$report_file")"
    local tmp
    tmp="$(mktemp "${report_dir}/.nftban-report.XXXXXX" 2>/dev/null)" || {
        echo "ERROR: cannot create a temporary in $report_dir" >&2
        return 1
    }
    chmod 0640 "$tmp" 2>/dev/null || { rm -f "$tmp"; echo "ERROR: cannot set mode on $tmp" >&2; return 1; }
    printf '%s\n' "$content" > "$tmp" || { rm -f "$tmp"; echo "ERROR: write failed: $tmp" >&2; return 1; }

    [[ -s "$tmp" ]] || { rm -f "$tmp"; echo "ERROR: refusing to publish an empty report" >&2; return 1; }
    if grep -qE '\{[A-Z_][A-Z0-9_]*\}' "$tmp"; then
        echo "ERROR: refusing to publish, unresolved placeholder(s): $(grep -oE '\{[A-Z_][A-Z0-9_]*\}' "$tmp" | sort -u | tr '\n' ' ')" >&2
        rm -f "$tmp"; return 1
    fi
    grep -qi '</html>' "$tmp" || { rm -f "$tmp"; echo "ERROR: refusing to publish an unterminated document" >&2; return 1; }

    mv -f "$tmp" "$report_file" || { rm -f "$tmp"; echo "ERROR: publish failed: $report_file" >&2; return 1; }
    return 0
}

_nftban_module_configured_state() {
    local module="${1:-}"
    [[ -n "$module" ]] || { printf 'UNKNOWN\n'; return 0; }

    if ! declare -F nftban_module_effective_enabled >/dev/null 2>&1; then
        local _auth="${NFTBAN_LIB_DIR:-/usr/lib/nftban}/lib/module_authority.sh"
        # shellcheck source=/dev/null
        [[ -r "$_auth" ]] && source "$_auth" >/dev/null 2>&1 || true
    fi
    declare -F nftban_module_effective_enabled >/dev/null 2>&1 || { printf 'UNKNOWN\n'; return 0; }

    local rc=0
    nftban_module_effective_enabled "$module" >/dev/null 2>&1 || rc=$?
    case "$rc" in
        0) printf 'ENABLED\n'  ;;
        1) printf 'DISABLED\n' ;;
        *) printf 'UNKNOWN\n'  ;;
    esac
}

# -----------------------------------------------------------------------------
# _nftban_report_lit <varname>... -- make each named variable safe to use as the
# REPLACEMENT half of ${doc//placeholder/value}.
#
# ⛔ PRE-EXISTING DEFECT, not introduced by escaping. In bash 5.2+ an unescaped &
#    in the replacement expands to the MATCHED TEXT, so a value containing "&"
#    injects the PLACEHOLDER NAME into the operator's data. Measured at v1.229.14:
#    a module declaring depends="curl&jq" rendered as "curl{DEPENDENCY_SECTION}jq".
#    Any report value containing an ampersand has always corrupted the document.
#    HTML-escaping makes every escaped character produce an "&", so the fault goes
#    from occasional to constant -- it must be fixed alongside, not after.
# -----------------------------------------------------------------------------
_nftban_report_lit() {
    # v1.235: only where & IS special. bash < 5.2 has no patsub_replacement: an
    # & in the replacement is already literal there and the added backslash was
    # PRINTED (measured EL9 bash 5.1.8: every escaped value rendered as
    # "\&amp;", "\&lt;" -- the v1.229.15 escaping assertions fail on EL9). The
    # same check covers bash 5.2 with the option switched off.
    shopt -q patsub_replacement 2>/dev/null || return 0
    local _n
    for _n in "$@"; do
        local -n _ref="$_n"
        _ref="${_ref//&/\\&}"
    done
}

nftban_module_generate_html_report() {
    # Generate HTML report from module data
    # Returns: Path to generated HTML file

    local template_path="${NFTBAN_TEMPLATE_DIR:-/usr/share/nftban/templates}/reports/module_report.html"
    local report_dir="${NFTBAN_REPORT_DIR:-/var/log/nftban/reports}"
    local timestamp
    timestamp=$(date +%Y%m%d_%H%M%S)
    local report_file="${report_dir}/module_report_${timestamp}.html"

    # Ensure report directory exists (polkit-aware refusal instead of a raw write leak)
    mkdir -p "$report_dir" 2>/dev/null || true
    if [[ $EUID -ne 0 && ! -w "$report_dir" ]]; then
        echo "ERROR: PolicyKit/polkit authorization failed or insufficient privileges (write module report)" >&2
        return 1
    fi

    # Check if template exists
    if [[ ! -f "$template_path" ]]; then
        echo "ERROR: Template not found: $template_path" >&2
        return 1
    fi

    # Scan modules if not already scanned
    if [[ ${#NFTBAN_MODULE_INVENTORY[@]} -eq 0 ]]; then
        nftban_module_scan
    fi

    # Calculate statistics
    local total_modules=${#NFTBAN_MODULE_INVENTORY[@]}
    local enabled_modules=0
    local disabled_modules=0
    local unknown_modules=0
    local core_modules=0

    # v1.229.15: the inventory tuple written at nftban_module_scan carries EIGHT
    # fields and contains no status field at all:
    #     name|version|module_type|created|depends|owner|homepage|description
    # This loop previously destructured SEVEN names, the fourth of which was
    # called `status`. It therefore received `created` -- a date -- so the test
    # `[[ "$status" == "ENABLED" ]]` was unreachable and every module counted as
    # disabled. The shift also pushed `depends` into `created` and `owner` into
    # `depends` in the rendered table.
    for module_path in "${!NFTBAN_MODULE_INVENTORY[@]}"; do
        local info="${NFTBAN_MODULE_INVENTORY[$module_path]}"
        IFS='|' read -r name version type created depends owner homepage description <<< "$info"

        # Counted from the same three-valued authority the rows render, so the KPI
        # cards and the table can never disagree. UNKNOWN is counted as UNKNOWN --
        # it is not folded into disabled, which would turn an unestablished state
        # into a reported operator decision.
        case "$(_nftban_module_configured_state "$name")" in
            ENABLED)  enabled_modules=$((enabled_modules + 1))  ;;
            DISABLED) disabled_modules=$((disabled_modules + 1)) ;;
            *)        unknown_modules=$((unknown_modules + 1))   ;;
        esac
        [[ "$type" == "core" ]] && core_modules=$((core_modules + 1)) || true
    done

    # Generate HTML table rows
    local table_rows=""
    for module_path in $(printf '%s\n' "${!NFTBAN_MODULE_INVENTORY[@]}" | sort); do
        local info="${NFTBAN_MODULE_INVENTORY[$module_path]}"
        IFS='|' read -r name version type created depends owner homepage description <<< "$info"

        # Type badge
        local type_badge="<span class=\"badge badge-${type}\">${type}</span>"

        # v1.229.15: CONFIGURED state, not runtime health. Contract:
        #   ENABLED   the authoritative module configuration says enabled
        #   DISABLED  the authoritative module configuration says disabled
        #   UNKNOWN   configuration state could not be established
        # ENABLED never means running or healthy, and a collection failure -- an
        # unreadable config, a missing authority, a module outside the authority's
        # population -- resolves to UNKNOWN, never to DISABLED. This column
        # previously rendered DISABLED for every module including healthy core ones,
        # because it tested a variable that held a date.
        local configured_state
        configured_state="$(_nftban_module_configured_state "$name")"
        local status_badge
        case "$configured_state" in
            ENABLED)  status_badge="<span class=\"badge badge-enabled\">ENABLED</span>" ;;
            DISABLED) status_badge="<span class=\"badge badge-disabled\">DISABLED</span>" ;;
            *)        status_badge="<span class=\"badge badge-unknown\">UNKNOWN</span>" ;;
        esac

        # Every one of these is read from a "# meta:" comment in a shipped .sh
        # file, so anyone able to write under NFTBAN_LIB_DIR controls them.
        local e_name e_version e_created e_path e_depends
        e_name="$(_nftban_report_esc "$name")"
        e_version="$(_nftban_report_esc "$version")"
        e_created="$(_nftban_report_esc "$created")"
        e_path="$(_nftban_report_esc "$module_path")"
        e_depends="$(_nftban_report_esc "$depends")"

        table_rows+="                <tr>
                    <td><strong>${e_name}</strong></td>
                    <td>${e_version}</td>
                    <td>${type_badge}</td>
                    <td>${status_badge}</td>
                    <td>${e_created:-N/A}</td>
                    <td class=\"path-text\">${e_path}</td>
                    <td>${e_depends:-none}</td>
                </tr>
"
    done

    # Read template
    local html_content
    html_content=$(cat "$template_path")

    # Get system info
    local hostname
    hostname=$(timeout 2 hostname -f 2>/dev/null || hostname)
    local server_ip
    server_ip=$(hostname -I 2>/dev/null | awk '{print $1}' || echo "N/A")
    local current_date
    current_date=$(date +%Y-%m-%d)
    local current_time
    current_time=$(date +%H:%M:%S)

    # Substitute placeholders
    # v1.235 (residual of BUG-REPORT-AMPERSAND-INJECTS-PLACEHOLDER-NAME /
    # BUG-REPORT-HTML-NO-ESCAPING-SANITIZER-DEFINED-BUT-UNUSED): the operator's
    # company name and the version string were the last values substituted raw,
    # so "Smith & Co" rendered as "Smith {COMPANY_NAME} Co" and markup in it
    # reached the document. Both now go through the same escape + literal path.
    local company_name version_str
    company_name="$(_nftban_report_esc "${NFTBAN_COMPANY_NAME:-}")"
    version_str="$(_nftban_report_esc "${NFTBAN_VERSION:-unknown}")"
    # v1.242: kernel, OS and a run identifier in the report file.
    local run_identity=""
    if declare -F nftban_run_identity >/dev/null 2>&1; then
        run_identity="<p>$(_nftban_report_esc "$(nftban_run_identity)")</p>"
    fi
    _nftban_report_lit table_rows hostname server_ip current_date current_time company_name version_str run_identity
    html_content="${html_content//\{HOSTNAME\}/$hostname}"
    html_content="${html_content//\{SERVER_IP\}/$server_ip}"
    html_content="${html_content//\{DATE\}/$current_date}"
    html_content="${html_content//\{TIME\}/$current_time}"
    html_content="${html_content//\{NFTBAN_VERSION\}/$version_str}"
    html_content="${html_content//\{COMPANY_NAME\}/$company_name}"
    html_content="${html_content//\{LOGO_HTML\}/}"
    html_content="${html_content//\{VERSION_HTML\}/<p>Version: <strong>$version_str</strong></p>$run_identity}"

    # Statistics
    html_content="${html_content//\{TOTAL_MODULES\}/$total_modules}"
    html_content="${html_content//\{ENABLED_MODULES\}/$enabled_modules}"
    html_content="${html_content//\{DISABLED_MODULES\}/$disabled_modules}"
    html_content="${html_content//\{UNKNOWN_MODULES\}/$unknown_modules}"
    html_content="${html_content//\{CORE_MODULES\}/$core_modules}"

    # Table rows
    html_content="${html_content//\{MODULE_TABLE_ROWS\}/$table_rows}"

    # Dependency section (empty for now)
    html_content="${html_content//\{DEPENDENCY_SECTION\}/}"

    # Write HTML file
    _nftban_report_publish "$report_file" "$html_content" || return 1

    # Set permissions
    # mode is set on the temporary before publish by _nftban_report_publish

    echo "$report_file"
}

# =============================================================================
# MAIN REPORT FUNCTIONS
# =============================================================================

nftban_module_report_status() {
    # Main function to generate module inventory report
    # Called by CLI handler

    # Scan modules
    nftban_module_scan

    # Render report
    nftban_module_render_table

    # Explicitly return success
    return 0
}

nftban_module_report_detailed() {
    # Generate detailed module report

    # Scan modules
    nftban_module_scan

    # Render detailed report
    nftban_module_render_detailed

    # Explicitly return success
    return 0
}

nftban_module_report_summary() {
    # Generate one-line summary of modules
    # Output: "Modules: 23 OK, 0 errors"
    # Returns: 0=OK, 1=Warning, 2=Error

    # Scan modules
    nftban_module_scan

    local total="${#NFTBAN_MODULE_INVENTORY[@]}"
    local enabled=0
    local disabled=0
    local errors=0

    for file in "${!NFTBAN_MODULE_INVENTORY[@]}"; do
        if [[ "$(nftban_module_check_enabled "$file")" == "ENABLED" ]]; then
            enabled=$((enabled + 1))
        else
            disabled=$((disabled + 1))
        fi

        # Check for errors (file not readable or doesn't exist)
        if [[ ! -r "$file" ]]; then
            errors=$((errors + 1))
        fi
    done

    # Output summary
    if [[ $errors -eq 0 && $disabled -eq 0 ]]; then
        echo "Modules: $total OK, 0 errors"
        return 0
    elif [[ $errors -eq 0 ]]; then
        echo "Modules: $enabled OK, $disabled disabled"
        return 1  # Warning - some disabled
    else
        echo "Modules: $enabled OK, $errors errors"
        return 2  # Error - unreadable files
    fi
}

nftban_module_report_json() {
    # Generate JSON output of module inventory
    # Output: JSON object with module data

    # Scan modules
    nftban_module_scan

    local total="${#NFTBAN_MODULE_INVENTORY[@]}"
    local enabled=0
    local disabled=0

    for file in "${!NFTBAN_MODULE_INVENTORY[@]}"; do
        if [[ "$(nftban_module_check_enabled "$file")" == "ENABLED" ]]; then
            enabled=$((enabled + 1))
        else
            disabled=$((disabled + 1))
        fi
    done

    echo "{"
    echo "  \"timestamp\": \"$NFTBAN_MODULE_TIMESTAMP\","
    echo "  \"total\": $total,"
    echo "  \"enabled\": $enabled,"
    echo "  \"disabled\": $disabled,"
    echo "  \"modules\": ["

    # Output module array
    local first=true
    for file in "${!NFTBAN_MODULE_INVENTORY[@]}"; do
        local data="${NFTBAN_MODULE_INVENTORY[$file]}"
        IFS='|' read -r name version module_type created depends owner homepage description <<< "$data"
        local status
        status="$(nftban_module_check_enabled "$file")"

        # Extract license
        local license
        license="$(nftban_module_extract_license "$file")"

        # Add comma separator
        if [[ "$first" == "true" ]]; then
            first=false
        else
            echo ","
        fi

        # Output module object
        echo "    {"
        echo "      \"name\": \"$name\","
        echo "      \"version\": \"$version\","
        echo "      \"type\": \"$module_type\","
        echo "      \"status\": \"$status\","
        echo "      \"created\": \"$created\","
        echo "      \"path\": \"$file\","
        echo "      \"depends\": \"$depends\","
        echo "      \"owner\": \"$owner\","
        echo "      \"license\": \"$license\","
        echo "      \"description\": \"$description\""
        echo -n "    }"
    done

    echo ""
    echo "  ]"
    echo "}"

    return 0
}

# =============================================================================
# MODULE FOOTER
# =============================================================================

# Module loaded notification (only in debug mode)
if [[ "${NFTBAN_DEBUG_MODE:-false}" == "true" ]]; then
    if type -t nftban_module_loaded >/dev/null 2>&1; then
        nftban_module_loaded "nftban_report_module" "1.1.0" "Module Report Core" "core" "bash,grep,sed"
    fi
fi
