#!/usr/bin/env bash
# =============================================================================
# NFTBan - Complete Package Builder
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="build_nftban"
# meta:type="installer"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2025-10-26"
# meta:description="Builds RPM and DEB packages for NFTBan core components"
# meta:input="deb, rpm, or both (default)"
# meta:output="RPM and/or DEB packages"
# meta:depends="rpmbuild, dpkg-deb, go"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
# Usage:
#   ./build_nftban.sh [deb|rpm|both]
#
# Packages created:
#   - nftban-core     - Core binaries (nftban-core, nftban CLI)
#   - nftban-libs     - Shell libraries
#   - nftban-all      - Meta-package (depends on all above)
#
# v1.100.1b.A (GOTH PR-D4 stage 1): nftban-ui Web GUI no longer
# packaged. nftban-ui + nftban-ui-auth binaries + service files
# excluded from RPM and DEB outputs. Transitional handling for
# upgrade-from-prior-installs is provided via postinst/post triggers.
# =============================================================================

set -Eeuo pipefail

# Colors
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly NC='\033[0m'

# Package metadata - Read from VERSION file (single source of truth)
PKG_VERSION=$(cat "${BASH_SOURCE[0]%/*}/../VERSION" 2>/dev/null || echo "unknown")
readonly PKG_VERSION
readonly PKG_RELEASE="1"

# Per-release date artifact — shipped alongside VERSION so `nftban version` shows
# a truthful Release Date instead of a frozen constant. FAIL the build rather
# than silently ship an empty/malformed VERSION_DATE (strict ISO YYYY-MM-DD).
PKG_VERSION_DATE=$(cat "${BASH_SOURCE[0]%/*}/../VERSION_DATE" 2>/dev/null | tr -d '[:space:]' || echo "")
if ! [[ "$PKG_VERSION_DATE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    echo "FATAL: VERSION_DATE missing or not strict ISO YYYY-MM-DD: '${PKG_VERSION_DATE}'" >&2
    exit 1
fi
readonly PKG_VERSION_DATE

# Paths
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly PROJECT_ROOT
readonly BUILD_DIR="${PROJECT_ROOT}/build/packages"

# Build-provenance / anti-stale-prebuilt guard (shared with build.sh).
# shellcheck source=packaging/lib/provenance.sh
source "${SCRIPT_DIR}/lib/provenance.sh"

# Build-mode globals (set by parse_build_flags):
#   PROV_MODE=source|prebuilt   PROV_OFFLINE=0|1
#   PROV_PREBUILT_MANIFEST=<path>   PROV_MODULE_CACHE=<path>
PROV_MODE="source"
PROV_OFFLINE=0
PROV_PREBUILT_MANIFEST=""
PROV_MODULE_CACHE=""
BUILT_DAEMON_SHA=""   # captured after build_binaries; asserted through the package chain

PROV_YQ_VERSION="4.44.1"
PROV_YQ_SHA256="6dc2d0cd4e0caca5aeffd0d784a48263591080e4a0895abe69f3a76eb50d1ba3"

# provision_yq <dest> — place a SHA-verified yq_linux_amd64 at <dest>.
# OFFLINE: copy a locally-supplied yq (NFTBAN_OFFLINE_YQ or offline/yq_linux_amd64),
#   verify sha, FAIL-CLOSED if absent — NEVER curl/wget. ONLINE: fetch_verified.
provision_yq() {
    local dest="$1" src
    # CACHE-FIRST (v1.229 UNINSTALL-PR3 CI hardening). A live GitHub-release
    # download sat on the critical path of EVERY package build, so an upstream
    # 503 failed required CI for reasons unrelated to the change under test.
    #   NETWORK_TRANSIENT != RANDOM_REQUIRED_CI_FAILURE
    # Any locally present copy whose sha256 matches the pin is authoritative and
    # is used in ONLINE mode too — CI restores one from cache, so the network is
    # only touched on a cache miss. A candidate that fails the checksum is
    # IGNORED, never used and never "repaired":
    #   DOWNLOAD_RC0 != ARTIFACT_TRUST
    for src in "${NFTBAN_OFFLINE_YQ:-}" "${PROJECT_ROOT}/offline/yq_linux_amd64"; do
        [[ -n "$src" && -f "$src" ]] || continue
        if echo "${PROV_YQ_SHA256}  ${src}" | sha256sum -c - >/dev/null 2>&1; then
            install -m 0755 "$src" "$dest"
            log_success "yq v${PROV_YQ_VERSION}: SHA-pinned local copy used (no network) — ${src}"
            return 0
        fi
        log_warn "yq: local candidate ${src} FAILED the pinned sha256 — ignoring it"
    done
    if [[ "$PROV_OFFLINE" == "1" ]]; then
        src="${NFTBAN_OFFLINE_YQ:-${PROJECT_ROOT}/offline/yq_linux_amd64}"
        if [[ ! -f "$src" ]]; then
            log_error "OFFLINE: yq not provisioned locally (NFTBAN_OFFLINE_YQ / offline/yq_linux_amd64 absent)."
            log_error "Supply a SHA-pinned yq_linux_amd64 for offline packaging. FAIL-CLOSED (no download)."
            return 1
        fi
        echo "${PROV_YQ_SHA256}  ${src}" | sha256sum -c - >/dev/null 2>&1 || {
            log_error "OFFLINE: local yq sha256 mismatch (expected ${PROV_YQ_SHA256})"; return 1; }
        install -m 0755 "$src" "$dest"
        log_success "OFFLINE: bundled local yq (sha verified, no network)"
        return 0
    fi
    # shellcheck source=packaging/lib/fetch_verified.sh
    . "${SCRIPT_DIR}/lib/fetch_verified.sh"
    if ! fetch_verified \
        "https://github.com/mikefarah/yq/releases/download/v${PROV_YQ_VERSION}/yq_linux_amd64" \
        "${PROV_YQ_SHA256}" "$dest"; then
        log_error "yq v${PROV_YQ_VERSION}: no authoritative source succeeded."
        log_error "  local candidates absent or checksum-mismatched, and the pinned"
        log_error "  release download failed after bounded retries. FAIL-CLOSED."
        return 1
    fi
    # Seed the cache location so the next build (and CI cache) needs no network.
    # Best-effort: a read-only or absent tree must not fail a successful build.
    if [[ -n "${PROJECT_ROOT:-}" && -w "${PROJECT_ROOT}" ]]; then
        mkdir -p "${PROJECT_ROOT}/offline" 2>/dev/null &&
            install -m 0755 "$dest" "${PROJECT_ROOT}/offline/yq_linux_amd64" 2>/dev/null &&
            log_info "yq: seeded ${PROJECT_ROOT}/offline/yq_linux_amd64 for reuse" || true
    fi
    return 0
}

# parse_build_flags <build_type> [flags...] — populate the mode globals; fail-closed.
parse_build_flags() {
    shift  # drop build_type
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --offline)          PROV_OFFLINE=1 ;;
            --use-prebuilt)     PROV_MODE="prebuilt" ;;
            --prebuilt-manifest) PROV_PREBUILT_MANIFEST="${2:?--prebuilt-manifest needs a path}"; shift ;;
            --module-cache)     PROV_MODULE_CACHE="${2:?--module-cache needs a path}"; shift ;;
            *) log_error "Unknown flag: $1"; return 1 ;;
        esac
        shift
    done
    # Mode 3 requires BOTH the flag and the manifest; never inferred from Go absence.
    if [[ "$PROV_MODE" == "prebuilt" && -z "$PROV_PREBUILT_MANIFEST" ]]; then
        log_error "--use-prebuilt requires --prebuilt-manifest <path> (no silent prebuilt fallback)"
        return 1
    fi
    if [[ -n "$PROV_PREBUILT_MANIFEST" && "$PROV_MODE" != "prebuilt" ]]; then
        log_error "--prebuilt-manifest requires --use-prebuilt"
        return 1
    fi
    return 0
}

# Functions
log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
log_success() { echo -e "${GREEN}[✓]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }

check_dependencies() {
    local build_type="$1"
    local missing=()
    local fatal=0

    # Go toolchain: REQUIRED to build from source (Mode 1/2). The mere presence of
    # ELF files in bin/ MUST NOT suppress this check — that is the stale-prebuilt
    # footgun (a February binary would be packaged as-is). Only EXPLICIT verified-
    # prebuilt packaging (Mode 3, --use-prebuilt) skips Go, and it needs jq.
    if [[ "$PROV_MODE" == "prebuilt" ]]; then
        log_info "Mode 3 (verified prebuilt): Go not required — provenance manifest will be verified"
        command -v jq >/dev/null 2>&1 || { log_error "jq is required for --use-prebuilt manifest verification"; fatal=1; }
    elif ! command -v go >/dev/null 2>&1; then
        log_error "╔══════════════════════════════════════════════════════════════════╗"
        log_error "║  FATAL: Go is required to build from source and is NOT installed. ║"
        log_error "║  Install Go 1.21+, OR use EXPLICIT verified-prebuilt packaging:   ║"
        log_error "║    build_nftban.sh <deb|rpm> --use-prebuilt \\                     ║"
        log_error "║        --prebuilt-manifest /path/build-manifest.json             ║"
        log_error "║  A stale bin/* is NEVER packaged implicitly.                      ║"
        log_error "╚══════════════════════════════════════════════════════════════════╝"
        fatal=1
    else
        local go_version
        go_version=$(go version | grep -oP 'go\K[0-9]+\.[0-9]+' | head -1)
        log_success "Go ${go_version} found"
    fi

    # Check build tools
    if [[ ! -x "${PROJECT_ROOT}/build.sh" ]]; then
        log_error "build.sh not found or not executable"
        fatal=1
    fi

    # Check for DEB tools
    if [[ "$build_type" =~ (deb|both) ]]; then
        command -v dpkg-deb >/dev/null || missing+=("dpkg-deb")
    fi

    # Check for RPM tools
    if [[ "$build_type" =~ (rpm|both) ]]; then
        command -v rpmbuild >/dev/null || missing+=("rpmbuild")
    fi

    # MANDATORY tools (must match CI requirements)
    # CI: dnf install --allowerasing rpm-build rpmdevtools tar gzip systemd-rpm-macros make curl
    # CI: apt install dpkg-dev build-essential file curl
    # curl is only needed to FETCH yq online; --offline uses a local SHA-pinned yq.
    [[ "$PROV_OFFLINE" == "1" ]] || command -v curl >/dev/null || missing+=("curl")
    command -v tar >/dev/null || missing+=("tar")
    command -v gzip >/dev/null || missing+=("gzip")
    command -v file >/dev/null || missing+=("file")

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing: ${missing[*]}"
        log_info "Install (RPM): sudo dnf install rpm-build rpmdevtools tar gzip make curl file"
        log_info "Install (DEB): sudo apt install dpkg-dev build-essential curl file"
        fatal=1
    fi

    if [[ $fatal -eq 1 ]]; then
        log_error "CANNOT PROCEED - fix prerequisites above first!"
        return 1
    fi

    return 0
}

# Validate binaries are real ELF files
validate_binary() {
    local binary="$1"
    if [[ ! -f "$binary" ]]; then
        log_error "Binary not found: $binary"
        return 1
    fi

    # Check ELF magic bytes (0x7f 'E' 'L' 'F')
    # Use file command if available, otherwise check magic bytes directly
    local is_elf=0
    if command -v file >/dev/null 2>&1; then
        local file_type
        file_type=$(file -b "$binary")
        if [[ "$file_type" == *"ELF"* ]]; then
            is_elf=1
        fi
    else
        # Fallback: Check ELF magic bytes directly (7f 45 4c 46 = \x7fELF)
        local magic
        magic=$(od -A n -t x1 -N 4 "$binary" 2>/dev/null | tr -d ' ')
        if [[ "$magic" == "7f454c46" ]]; then
            is_elf=1
        fi
    fi

    if [[ $is_elf -ne 1 ]]; then
        log_error "Invalid binary (not ELF): $binary"
        return 1
    fi

    local size
    size=$(stat -c%s "$binary")
    if [[ $size -lt 100000 ]]; then
        log_error "Binary suspiciously small: $binary ($size bytes)"
        return 1
    fi

    log_success "Validated: $binary ($size bytes, ELF)"
    return 0
}

build_binaries() {
    local bin_dir="${PROJECT_ROOT}/bin"

    # ---- Mode 3: EXPLICIT verified prebuilt (no rebuild; --use-prebuilt only) ----
    if [[ "$PROV_MODE" == "prebuilt" ]]; then
        log_info "Mode 3: verifying prebuilt bundle against ${PROV_PREBUILT_MANIFEST}"
        if ! prov_verify_prebuilt "$PROJECT_ROOT" "$bin_dir" "$PROV_PREBUILT_MANIFEST"; then
            log_error "Prebuilt provenance verification FAILED — refusing to package"
            return 1
        fi
        BUILT_DAEMON_SHA="$(prov_sha256 "$bin_dir/nftband")"
        log_success "Verified prebuilt bundle: all ${#PROV_BINARIES[@]} binaries (nftband ${BUILT_DAEMON_SHA:0:16}…)"
        return 0
    fi

    # ---- Mode 1/2: SOURCE build. NEVER reuse existing bin/*. ----
    # Clean the allowlisted generated binaries FIRST so a stale artifact (e.g. an
    # old bin/nftband left from a prior build) can never survive into the package.
    log_info "Source build: removing allowlisted generated bin/* before rebuild"
    if ! prov_clean_generated_bins "$PROJECT_ROOT"; then
        log_error "Generated-bin cleanup failed (refusing to risk a stale artifact)"
        return 1
    fi

    local -a goenv=()
    if [[ "$PROV_OFFLINE" == "1" ]]; then
        log_info "Mode 2 (offline): GOPROXY=off, GOTOOLCHAIN=local, no module/tool/toolchain downloads"
        # GOTOOLCHAIN=local forbids any toolchain download (a network access). If the
        # installed Go is older than go.mod requires, the build fails CLOSED with a
        # clear message rather than reaching for the network.
        goenv+=("GOPROXY=off" "GOSUMDB=off" "GOTOOLCHAIN=local" "NFTBAN_SKIP_MOD_TIDY=1")
        if [[ -d "${PROJECT_ROOT}/vendor" ]]; then
            goenv+=("GOFLAGS=-mod=vendor")
            log_info "  dependency source: vendor/ (deterministic)"
        elif [[ -n "$PROV_MODULE_CACHE" ]]; then
            [[ -d "$PROV_MODULE_CACHE" ]] || { log_error "OFFLINE: --module-cache not found: $PROV_MODULE_CACHE"; return 1; }
            goenv+=("GOMODCACHE=${PROV_MODULE_CACHE}")
            log_info "  dependency source: isolated module cache ${PROV_MODULE_CACHE}"
        else
            log_error "OFFLINE build has no local dependency source (no vendor/ and no --module-cache)."
            log_error "Provision dependencies locally, then retry. FAIL-CLOSED (no network fallback)."
            return 1
        fi
    fi

    log_info "Building all ${#PROV_BINARIES[@]} binaries from source..."
    if ! ( cd "${PROJECT_ROOT}" && env "${goenv[@]}" ./build.sh ); then
        log_error "Source build failed"
        return 1
    fi

    # Independently verify all 6 embed the resolved source commit (build.sh also
    # verifies + writes the manifest; this is defense-in-depth at the package layer).
    if ! prov_verify_source_build "$PROJECT_ROOT" "$bin_dir"; then
        log_error "Post-build provenance verification failed"
        return 1
    fi
    BUILT_DAEMON_SHA="$(prov_sha256 "$bin_dir/nftband")"
    log_success "Built + verified all ${#PROV_BINARIES[@]} binaries (nftband ${BUILT_DAEMON_SHA:0:16}…)"
    return 0
}

# assert BUILT == PACKAGE_EXTRACTED daemon sha for a produced package (STAGED is
# copied unchanged between; SOURCE→PACKAGED→INSTALLED is proven in lab validation).
verify_package_sha_chain() {
    local pkg_type="$1" pkg extracted td rc=0 psha
    [[ -n "$BUILT_DAEMON_SHA" ]] || { log_error "no BUILT sha recorded"; return 1; }
    td="$(mktemp -d)"   # explicit cleanup below — no RETURN trap (it would leak globally)
    if [[ "$pkg_type" == "deb" ]]; then
        pkg="$(ls "${BUILD_DIR}"/nftban-core_*.deb 2>/dev/null | head -1)"
        [[ -f "$pkg" ]] && dpkg-deb -x "$pkg" "$td" 2>/dev/null
    else
        pkg="$(ls "${BUILD_DIR}"/RPMS/*/nftban-core-*.rpm 2>/dev/null | head -1)"
        [[ -f "$pkg" ]] && ( cd "$td" && rpm2cpio "$pkg" | cpio -idm 2>/dev/null )
    fi
    extracted="$td/usr/lib/nftban/bin/nftband"
    if [[ ! -f "$extracted" ]]; then
        log_error "SHA-chain($pkg_type): daemon not found in package"
        rm -rf "$td"; return 1
    fi
    psha="$(prov_sha256 "$extracted")"
    if [[ "$psha" == "$BUILT_DAEMON_SHA" ]]; then
        log_success "SHA-chain($pkg_type): BUILT==STAGED==PACKAGE_EXTRACTED (${BUILT_DAEMON_SHA:0:16}…)"
    else
        log_error "SHA-chain($pkg_type): packaged ${psha:0:16} != built ${BUILT_DAEMON_SHA:0:16}"; rc=1
    fi
    rm -rf "$td"
    return $rc
}

# shellcheck disable=SC2120  # $1 in heredoc is RPM scriptlet argument, not bash
create_rpm_spec_nftban_core() {
    # Validate required variables
    if [[ -z "${BUILD_DIR:-}" ]]; then
        log_error "BUILD_DIR is not set"
        return 1
    fi
    if [[ -z "${PKG_VERSION:-}" ]]; then
        log_error "PKG_VERSION is not set"
        return 1
    fi
    if [[ ! -d "${BUILD_DIR}/SPECS" ]]; then
        log_error "SPECS directory does not exist: ${BUILD_DIR}/SPECS"
        return 1
    fi

    log_info "Creating spec file at ${BUILD_DIR}/SPECS/nftban-core.spec"

    # MFST-C3: load generated %preun systemd cleanup snippet for heredoc interpolation.
    local rpm_preun_body
    local rpm_preun_src="${PROJECT_ROOT}/install/packaging/rpm/nftban-preun-systemd-cleanup.inc"
    if [[ ! -f "$rpm_preun_src" ]]; then
        log_error "RPM preun cleanup snippet not found at $rpm_preun_src; run 'bash build/generate-systemd-maintainer-scripts.sh' first"
        return 1
    fi
    rpm_preun_body=$(cat "$rpm_preun_src")

    # v108-item7c: load generated %pre deprecated-unit cleanup snippet (NEW-package-side,
    # runs on install + upgrade, deprecated-only, never touches active units).
    # Closes srv1-class stale nftban-ui.service residue from pre-v1.100.1b.A hosts.
    local rpm_pre_deprecated_body
    local rpm_pre_deprecated_src="${PROJECT_ROOT}/install/packaging/rpm/nftban-pre-deprecated-cleanup.inc"
    if [[ ! -f "$rpm_pre_deprecated_src" ]]; then
        log_error "RPM %pre deprecated-cleanup snippet not found at $rpm_pre_deprecated_src; run 'bash build/generate-systemd-maintainer-scripts.sh' first"
        return 1
    fi
    rpm_pre_deprecated_body=$(cat "$rpm_pre_deprecated_src")

    # v1.234 (PR #1439): proven-ownership immutable-flag library, injected into the
    # pretrans / preun / posttrans scriptlets ('%' escaped for rpm macro expansion).
    local rpm_immut_lib
    local rpm_immut_src="${PROJECT_ROOT}/cli/lib/nftban/lib/nftban_immutable_owned.sh"
    if [[ ! -f "$rpm_immut_src" ]]; then
        log_error "immutable-ownership library not found at $rpm_immut_src"
        return 1
    fi
    # Code body only (no SPDX/copyright/meta header: the spec scriptlets are not
    # legal-identity surfaces) - same extraction as the DEB copies.
    rpm_immut_lib=$(bash "${PROJECT_ROOT}/build/generate-immutable-owned-blocks.sh" --body | sed 's/%/%%/g') || {
        log_error "could not extract the immutable-ownership library body"; return 1; }

    # Use explicit file descriptor to catch cat errors
    if ! cat > "${BUILD_DIR}/SPECS/nftban-core.spec" <<EOF
# Disable debuginfo for Go binary (no debug symbols)
%global debug_package %{nil}
%global _missing_build_ids_terminate_build 0

# CRITICAL: Disable ALL post-build processing that modifies binaries
# Pre-built Go binaries must remain UNCHANGED for hash verification
# Without this, rpmbuild adds .note.gnu.build-id sections (+~300 bytes)
%define _build_id_links none
%define __brp_strip %{nil}
%define __brp_strip_static_archive %{nil}
%define __brp_strip_comment_note %{nil}
%define __os_install_post %{nil}

Name:           nftban-core
Version:        ${PKG_VERSION}
Release:        ${PKG_RELEASE}%{?dist}
Summary:        Open-source Linux IPS and nftables firewall manager

License:        MPL-2.0
URL:            https://nftban.com
Source0:        %{name}-%{version}.tar.gz
Source1:        nftban-files.inc
Source2:        nftban-systemd-install.list

BuildRequires:  systemd-rpm-macros
# v1.147-A: compile the SELinux policy module (.pp) at build via the refpolicy
# devel Makefile. checkmodule alone cannot resolve refpolicy interfaces
# (init_daemon_domain, logging_log_file, ...) used by nftban.te.
BuildRequires:  selinux-policy-devel
BuildRequires:  make

Requires:       nftables >= 0.9.0
# v1.235 I2: uptime/free/ps/pgrep are called by the CLI (~40 sites); minimal images lack them.
# Leap 16.1 qualification: openSUSE ships ps/pgrep/free/uptime as 'procps' and
# groupadd/useradd as 'shadow'; neither 'procps-ng' nor 'shadow-utils' is provided there,
# so zypper refused the package ("nothing provides 'procps-ng'"). EL builds are unchanged.
%if 0%{?suse_version}
Requires:       procps
%else
Requires:       procps-ng
%endif
# v1.242: ip is called by the CLI and the scriptlets; minimal images lack it.
%if 0%{?suse_version}
Requires:       iproute2
%else
Requires:       iproute
%endif
Requires:       systemd
Requires:       bash >= 4.0
Requires:       bash-completion
Requires:       jq
Requires:       curl
Requires:       tar
Requires:       gzip
Requires:       bc
Requires:       gawk
Requires:       socat
# v1.228.5: cmd_firewall.sh _firewall_set_elements() invokes perl to render the
# service-port element lists (tcp_ports_in etc). Proven on a stock Rocky 9.7 host:
# perl is ABSENT, dnf install succeeded anyway, and a firewall rebuild then failed.
# The executable capability form lets the resolver pick perl-interpreter (~120 KB)
# instead of pulling the full perl meta-package.
Requires:       /usr/bin/perl
Requires:       polkit
# v1.137 (log-durability): logrotate is the rotation mechanism for
# /etc/logrotate.d/nftban*. Previously undeclared, so a minimal host without it
# never rotated nftban logs → disk-fill. Make the system rotator a hard dependency.
Requires:       logrotate
# ACL required on EL10/Fedora (not in default minimal install)
%if 0%{?fedora} || 0%{?el10}
Requires:       acl
%else
Recommends:     acl
%endif
Recommends:     bind-utils
Recommends:     mailx
Recommends:     netmask
Recommends:     newt
%if 0%{?suse_version}
Requires(pre):  shadow
# rpm >= 4.19 on openSUSE turns every %%attr owner into a hard user()/group() Requires.
# The accounts are created by this package's own %%pre (groupadd/useradd below), so the
# package provides them; without this zypper refused: "nothing provides 'group(nftban)'".
Provides:       user(nftban)
Provides:       group(nftban)
Provides:       group(nftban-auditor)
%else
Requires(pre):  shadow-utils
%endif
# v1.235 F1 (owner 2026-10-08): the pre-install scriptlet runs the forward preflight, which needs
# nft; an absent nft is UNKNOWN -> STOP, so the package manager must install nftables BEFORE it.
Requires(pre):  nftables >= 0.9.0

%description
NFTBan is an open-source Linux Intrusion Prevention System (IPS) and
nftables firewall manager built for modern server and DevOps environments.

It uses a Go-based netlink daemon for asynchronous enforcement, applying
security rules directly through the Linux kernel for low-latency threat
response.

Key features include:

 * Native nftables integration designed for Linux 5.x+ systems,
   ensuring predictable rule evaluation and efficient kernel execution.

 * Dual-table architecture (ip nftban and ip6 nftban) providing
   clean IPv4 and IPv6 isolation.

 * Automated protection against SSH brute-force attacks,
   login abuse, port scans, and DDoS activity.

 * Support for real-time threat intelligence feeds and
   geographic IP blocking (Geo-IP).

 * Asynchronous rule management to maintain responsiveness
   even under high traffic conditions.

%prep
%autosetup

%build
# Binary is pre-built by CI and included in tarball
echo "Using pre-built nftban-core binary"
ls -la bin/

%install
# MFST-HOTFIX-B1: pre-create all package-owned directories declared in
# install/packaging/rpm/nftban-files.inc (staged as Source1 by build_rpm()).
# Symmetric to DEB build_deb()'s nftban.dirs while-read loop. Idempotent —
# mkdir -p on an already-existing dir is a no-op, so this does not conflict
# with subsequent install/cp -r operations. Without this, dirs declared as
# %dir in nftban-files.inc but having no source content (e.g. /usr/lib/nftban/
# modules, /etc/nftban/connectors, /usr/share/nftban/dashboards) cause
# rpmbuild to fail at "Processing files" with "Directory not found".
while IFS= read -r dir_line; do
    case "\$dir_line" in
        ''|\#*) continue ;;
        '%dir '*)
            dir_path=\$(echo "\$dir_line" | sed -E 's|^%dir[[:space:]]+%attr\([^)]+\)[[:space:]]+||')
            mkdir -p "%{buildroot}\${dir_path}"
            ;;
    esac
done < %{_sourcedir}/nftban-files.inc

# yq is provisioned + SHA256-verified by build_rpm (bash, offline-aware) and staged
# into the source dir as yq_linux_amd64 — the rpmbuild install scriptlet NEVER
# touches the network (so --offline is honoured). Installed from the source dir below.

# Binaries
# v1.241 row 1286: nftban-core and nftband ship 0750 (root:nftban via %attr below).
install -D -m 0750 bin/nftban-core %{buildroot}/usr/lib/nftban/bin/nftban-core
install -D -m 0750 bin/nftband %{buildroot}/usr/lib/nftban/bin/nftband
install -D -m 0755 bin/nftban-botscan-matcher %{buildroot}/usr/lib/nftban/bin/nftban-botscan-matcher
install -D -m 0755 bin/nftban-validate %{buildroot}/usr/lib/nftban/bin/nftban-validate
install -D -m 0755 bin/nftban-detect-ssh-ports %{buildroot}/usr/lib/nftban/bin/nftban-detect-ssh-ports
install -D -m 0755 bin/nftban-installer %{buildroot}/usr/lib/nftban/bin/nftban-installer
install -D -m 0755 %{_sourcedir}/yq_linux_amd64 %{buildroot}/usr/lib/nftban/bin/yq
# NB-5: privileged binaries ship 0750 (root:nftban), not 0755 (root:root).
# Canonical ownership set declaratively via %attr() in the files manifest below.
install -D -m 0750 cli/sbin/nftban %{buildroot}/usr/sbin/nftban
# v1.100.1b.A: nftban-ui + nftban-ui-auth binaries no longer installed.

# Helper scripts (queue processor, rollback, alerts, etc.)
mkdir -p %{buildroot}/usr/lib/nftban/sbin
install -m 0755 cli/sbin/nftban-apply %{buildroot}/usr/lib/nftban/sbin/
install -m 0755 cli/sbin/nftban-confirm %{buildroot}/usr/lib/nftban/sbin/
install -m 0755 cli/sbin/nftban-queue-processor %{buildroot}/usr/lib/nftban/sbin/
install -m 0755 cli/sbin/nftban-rollback %{buildroot}/usr/lib/nftban/sbin/
install -m 0755 cli/sbin/nftban-service-alert %{buildroot}/usr/lib/nftban/sbin/
install -m 0755 cli/sbin/nftban-botscan-processor %{buildroot}/usr/lib/nftban/sbin/
install -m 0755 cli/sbin/nftban-botscan-collector %{buildroot}/usr/lib/nftban/sbin/

# Version file
install -D -m 0644 VERSION %{buildroot}/usr/lib/nftban/VERSION

# Per-release date artifact (authoritative Release Date at runtime)
install -D -m 0644 VERSION_DATE %{buildroot}/usr/lib/nftban/VERSION_DATE

# Build target file (distro detection at install time)
if [ -f /etc/os-release ]; then
    . /etc/os-release
    echo "\${ID:-unknown}:\${VERSION_ID:-0}" > %{buildroot}/usr/lib/nftban/BUILD_TARGET
else
    echo "unknown:0" > %{buildroot}/usr/lib/nftban/BUILD_TARGET
fi

# Main configuration file
install -D -m 0640 install/config/nftban.conf %{buildroot}/etc/nftban/nftban.conf

# Libraries
mkdir -p %{buildroot}/usr/lib/nftban/lib
cp -r cli/lib/nftban/* %{buildroot}/usr/lib/nftban/

# CRITICAL: Set executable permissions on all shell scripts
# (cp -r doesn't preserve permissions from source)
find %{buildroot}/usr/lib/nftban -name "*.sh" -exec chmod 755 {} \;

# Nftables config (pre-rendered with safe defaults, boot-safe)
install -D -m 0644 install/nftables/nftables.conf %{buildroot}/etc/nftban/nftables.conf

# v1.50.0: Template with placeholders (always overwritten on upgrade, not %config)
install -D -m 0644 install/nftables/nftables.conf.tpl %{buildroot}/usr/lib/nftban/templates/nftables.conf.tpl

# Configuration files (conf.d with subdirectories)
# NOTE: Central whitelist moved to whitelist.d/ - per-module whitelist.txt files removed
mkdir -p %{buildroot}/etc/nftban/conf.d
cp -r etc/nftban/conf.d/* %{buildroot}/etc/nftban/conf.d/
# Remove any stale whitelist.txt files (consolidated to whitelist.d/)
find %{buildroot}/etc/nftban/conf.d -name 'whitelist.txt' -delete 2>/dev/null || true
# v1.148: never ship .conf.local (operator override surface) — parity with the
# Go installer's recursive walker, which skips them. Honors the negative rule.
find %{buildroot}/etc/nftban/conf.d -name '*.conf.local' -delete 2>/dev/null || true
install -D -m 0640 install/config/feeds.conf %{buildroot}/etc/nftban/conf.d/feeds.conf
# v1.148 (5-A): watchdog/metrics/persistent.conf moved into canonical
# etc/nftban/conf.d/ and are now staged by the cp -r above; explicit lines removed.

# BotScan patterns (v1.234.0). The SHIPPED rules are package payload under
# /usr/lib/nftban/data/botscan_*.patterns (staged by the cp -r of cli/lib/nftban above;
# listed by /usr/lib/nftban/data/*), replaced on every upgrade and never config files.
# /etc/nftban/patterns.d/botscan is the OPERATOR surface only (override.local, the
# operator's own *.patterns): the package owns the directory and no file in it.
# Measured on v1.233.1: as config-noreplace a locally edited rule file kept the old
# (defective) rules active after every upgrade (.rpmnew), while DEB overwrote edits.
# custom.patterns is operator data: shipped as a TEMPLATE and seeded by the post
# scriptlet when absent (the D3 pattern); that scriptlet also migrates pre-v1.234
# edited files once.
mkdir -p %{buildroot}/etc/nftban/patterns.d/botscan
mkdir -p %{buildroot}/usr/share/nftban/templates/patterns.d/botscan
install -m 0644 etc/nftban/patterns.d/botscan/custom.patterns %{buildroot}/usr/share/nftban/templates/patterns.d/botscan/custom.patterns

# Logrotate configuration. Z2/Z3: the ACTIVE /etc/logrotate.d/nftban is DERIVED
# STATE, not a packaged file — it is generated by the post-install scriptlet from the shipped template
# (or copied verbatim from the template as a fail-safe). It is therefore NOT
# installed into the payload here and is declared %ghost in the file manifest, so neither
# 'rpm -V' nor AIDE/etckeeper ever report it "modified". The template is the
# durable, verifiable baseline.
install -D -m 0644 install/config/nftban.logrotate %{buildroot}/etc/nftban/templates/nftban.logrotate
install -D -m 0644 install/config/nftban-suricata.logrotate %{buildroot}/etc/nftban/templates/nftban-suricata.logrotate

# Suricata profile templates and config directories
mkdir -p %{buildroot}/etc/nftban/suricata/profiles
mkdir -p %{buildroot}/etc/nftban/suricata/config
mkdir -p %{buildroot}/etc/nftban/suricata/rules
mkdir -p %{buildroot}/etc/nftban/suricata/cache
install -D -m 0644 etc/nftban/suricata/profiles/minimal.yaml %{buildroot}/etc/nftban/suricata/profiles/minimal.yaml
install -D -m 0644 etc/nftban/suricata/profiles/standard.yaml %{buildroot}/etc/nftban/suricata/profiles/standard.yaml
install -D -m 0644 etc/nftban/suricata/profiles/maximum.yaml %{buildroot}/etc/nftban/suricata/profiles/maximum.yaml
install -D -m 0664 etc/nftban/suricata/config/profile.conf %{buildroot}/etc/nftban/suricata/config/profile.conf

# BotGuard v2 profiles (v1.79.0 - disabled by default)
install -D -m 0644 etc/nftban/conf.d/botguard/profiles/generic.yaml %{buildroot}/etc/nftban/conf.d/botguard/profiles/generic.yaml
install -D -m 0644 etc/nftban/conf.d/botguard/profiles/wordpress.yaml %{buildroot}/etc/nftban/conf.d/botguard/profiles/wordpress.yaml

# Distro configuration files (CRITICAL for distro-aware paths)
mkdir -p %{buildroot}/etc/nftban/distros
cp etc/nftban/distros/*.conf %{buildroot}/etc/nftban/distros/

# D3 (UNINSTALL-PR2): 99-manual.conf is OPERATOR STATE, not package-owned config.
#
# These two files were shipped as %config(noreplace). That made rpm the owner,
# so on erase a modified file was renamed to 99-manual.conf.rpmsave. Every
# loader globs whitelist.d/*.conf and .rpmsave cannot match it, so the
# operator's durable bans/allows became silently unenforced while the file was
# still visibly on disk. (Before D1 that was masked: the postun scriptlet
# tree, so the .rpmsave never survived to be found.)
#
# Root fix: the package no longer owns them. The payload carries TEMPLATES under
# /usr/share/nftban/templates/; the post scriptlet seeds the real paths when absent.
# rpm therefore never renames, never replaces, and never removes operator state.
mkdir -p %{buildroot}/etc/nftban/whitelist.d
mkdir -p %{buildroot}/etc/nftban/blacklist.d
mkdir -p %{buildroot}/usr/share/nftban/templates/whitelist.d
mkdir -p %{buildroot}/usr/share/nftban/templates/blacklist.d
install -m 0644 etc/nftban/whitelist.d/99-manual.conf %{buildroot}/usr/share/nftban/templates/whitelist.d/99-manual.conf
install -m 0644 etc/nftban/blacklist.d/99-manual.conf %{buildroot}/usr/share/nftban/templates/blacklist.d/99-manual.conf

# MFST-C1: systemd units come from generator (install/systemd glob -> nftban-systemd-install.list).
# Closes D1 install-list drift. File presence does NOT auto-enable units; the Go installer
# (/usr/lib/nftban/bin/nftban-installer) owns enablement per PR-22B safety contract.
while IFS= read -r unit; do
    [ -z "\$unit" ] && continue
    case "\$unit" in '#'*) continue ;; esac
    install -D -m 0644 "install/systemd/\$unit" "%{buildroot}/usr/lib/systemd/system/\$unit"
done < %{_sourcedir}/nftban-systemd-install.list
# v1.243: SUSE's nftables.service has Conflicts=firewalld.service. With this Wants= every start of
# nftband would start it and so stop a running firewalld. nftables.service is enabled by itself.
%if 0%{?suse_version}
sed -i '/^Wants=nftables\.service$/d' %{buildroot}/usr/lib/systemd/system/nftband.service
%endif

# v1.107.1: ship boot-delay helper referenced by nftban-firewall-init.service ExecStart=
# (matches source-install staging at internal/installer/payload/payload.go install/helpers entry)
install -D -m 0755 install/helpers/firewall-init-with-delay.sh %{buildroot}/usr/lib/nftban/helpers/firewall-init-with-delay.sh
# v1.235 row 486: early-boot guard (emergency bypass + disabled-at-boot), referenced by nftban-boot-*.service
install -D -m 0755 install/helpers/nftban-boot-early.sh %{buildroot}/usr/lib/nftban/helpers/nftban-boot-early.sh

# Sysctl tuning profile (v1.38.0)
install -D -m 0644 install/sysctl/90-nftban.conf %{buildroot}/etc/sysctl.d/90-nftban.conf

# v1.240 PKG-NEEDRESTART-RESTARTS-TIMER-ONESHOTS-BLOCKS-DNF: needrestart must not restart the
# oneshot/timer units during a package transaction (Perl snippet, read only when needrestart is installed)
install -D -m 0644 install/needrestart/nftban.conf %{buildroot}/etc/needrestart/conf.d/nftban.conf

# v1.47.0 DEPLOY-006: tmpfiles.d for /run/nftban ownership (prevents root revert on restart)
install -D -m 0644 install/systemd/tmpfiles.d/nftban.conf %{buildroot}/usr/lib/tmpfiles.d/nftban.conf

# PolicyKit rules (v1.0.19: Consolidated 6 files → 3 files)
# Removed: com.nftban.suricata.policy (unused custom actions)
# Removed: 50-nftban-auth.rules (auth-helper never existed)
# Removed: 50-nftban-v030.rules (auditor placeholder)
# Removed: 60-nftban-services.rules (unsafe wildcard pattern)
# Consolidated: 10-nftban-core + 20-nftban-suricata → 10-nftban-systemd
# Added: 20-nftban-auditor.rules (auditor group)
install -D -m 0644 packaging/polkit-1/rules.d/10-nftban-systemd.rules %{buildroot}/etc/polkit-1/rules.d/10-nftban-systemd.rules
install -D -m 0644 packaging/polkit-1/rules.d/20-nftban-auditor.rules %{buildroot}/etc/polkit-1/rules.d/20-nftban-auditor.rules

# SELinux policy files (R39 v1.19.12) - RPM only, DEB uses AppArmor
mkdir -p %{buildroot}/usr/share/nftban/selinux
install -D -m 0644 install/selinux/nftban.te %{buildroot}/usr/share/nftban/selinux/nftban.te
install -D -m 0644 install/selinux/nftban.fc %{buildroot}/usr/share/nftban/selinux/nftban.fc
install -D -m 0644 install/selinux/nftban.if %{buildroot}/usr/share/nftban/selinux/nftban.if
install -D -m 0644 install/selinux/Makefile %{buildroot}/usr/share/nftban/selinux/Makefile
# v1.147-A: compile the policy module (.pp) at build so the post scriptlet can semodule -i it
# without requiring selinux-policy-devel on the target. MUST use the refpolicy
# devel Makefile — checkmodule alone errors on policy_module()/init_daemon_domain
# (refpolicy m4 interfaces). Guarded: if the devel Makefile is absent the .pp is
# simply not shipped and the post scriptlet falls back to compile-on-target (or no-ops).
# v1.228.5: BUILD-FATAL. Previously a compile failure was swallowed with an echo and
# the package shipped WITHOUT nftban.pp, relying on a post-install compile-on-target
# that needs selinux-policy-devel — absent on stock EL9 (verified). The result was a
# successful RPM containing no policy, failing silently on the hosts that needed it.
# gen_require of the distro iptables_t domain only fails LOUDLY if this is fatal.
if [ ! -f /usr/share/selinux/devel/Makefile ]; then
    echo "[NFTBan build] FATAL: selinux-policy-devel is required to compile nftban.pp" >&2
    exit 1
fi
# v1.240 (SEL-EL10-1-POLICY-PP-VERSION-24-NOT-LOADABLE): checkmodule writes the NEWEST
# module format its libsepol knows. The el10 build image (libsepol 3.11) wrote version 24,
# which Rocky 10.1 (libsepol 3.9, range 4-23) refuses: the module never loaded, nftband ran
# as init_t and could not exec nft. Pin the module format to 20 (MOD_POLICYDB_VERSION_GLBLUB,
# libsepol >= 3.0): accepted by every EL9 (9.0 libsepol 3.3) and EL10 release; the module
# uses nothing newer. The devel Makefile's own CHECKMODULE (with its -M for MLS/MCS) is
# kept and only -c is added. The result is checked below; a different version is FATAL.
NFTBAN_SELINUX_MODULE_VERSION=20
_nftban_cm=\$(cd install/selinux && make -s -f /usr/share/selinux/devel/Makefile -pn nftban.pp 2>/dev/null | sed -n 's/^CHECKMODULE := //p' | sed -n '1p')
if [ -z "\$_nftban_cm" ]; then
    echo "[NFTBan build] FATAL: could not read CHECKMODULE from the selinux devel Makefile" >&2
    exit 1
fi
( cd install/selinux && make -f /usr/share/selinux/devel/Makefile CHECKMODULE="\$_nftban_cm -c \$NFTBAN_SELINUX_MODULE_VERSION" nftban.pp ) || {
    echo "[NFTBan build] FATAL: SELinux policy nftban.pp failed to compile" >&2
    exit 1
}
_nftban_modtmp=\$(mktemp -d)
semodule_unpackage install/selinux/nftban.pp "\$_nftban_modtmp/nftban.mod" "\$_nftban_modtmp/nftban.fc" || {
    echo "[NFTBan build] FATAL: semodule_unpackage could not read nftban.pp" >&2
    exit 1
}
# .mod layout: u32 magic, u32 len (15), "SE Linux Module", u32 policy type (2 = module), u32 module format version (offset 27)
_nftban_modver=\$(od -An -tu4 -j 27 -N 4 "\$_nftban_modtmp/nftban.mod" | tr -d ' ')
rm -rf "\$_nftban_modtmp"
if [ "\$_nftban_modver" != "\$NFTBAN_SELINUX_MODULE_VERSION" ]; then
    echo "[NFTBan build] FATAL: nftban.pp module format version is '\$_nftban_modver', expected \$NFTBAN_SELINUX_MODULE_VERSION" >&2
    exit 1
fi
echo "[NFTBan build] nftban.pp module format version \$_nftban_modver (pinned for EL9.0+ and EL10.0+ libsepol)"
install -D -m 0644 install/selinux/nftban.pp %{buildroot}/usr/share/nftban/selinux/nftban.pp || {
    echo "[NFTBan build] FATAL: compiled nftban.pp could not be staged into the package" >&2
    exit 1
}

# Validator spec file
install -D -m 0644 install/share/nftban/specs/structure_default.json %{buildroot}/usr/share/nftban/specs/structure_default.json

# Templates (mail, reports, email, partials)
find install/share/nftban/templates -type f -name "*.html" | while read -r tmpl; do
    rel_path="\${tmpl#install/share/nftban/templates/}"
    install -D -m 0644 "\$tmpl" "%{buildroot}/usr/share/nftban/templates/\$rel_path"
done

# v1.166 PR-C: the template subdirs are listed as <dir>/* in the manifest, and
# the rpm /<dir>/* glob does NOT match dotfiles. Strip dotfiles from the staged
# templates tree so no hidden file is left unpackaged on the strict EL9/EL10
# build. No real shipped template is a dotfile.
find %{buildroot}/usr/share/nftban/templates -name '.*' -type f -delete

# Man page deliberately not shipped (registry-canonical since v1.95.0).
# PR #646 deleted the source files; V123 B-1 residual-refs PR completed
# the surrounding cleanup across DEB+RPM symmetrically — see build_deb()
# comment for the long-form rationale. CLI docs: commands.registry.yml +
# nftban help.

# Bash completion
install -D -m 0644 install/bash-completion/nftban %{buildroot}/usr/share/bash-completion/completions/nftban

# Commands Registry (v1.0.16 - single source of truth)
install -D -m 0644 commands.registry.yml %{buildroot}/etc/nftban/commands.registry.yml

# Documentation generators (v1.0.16)
mkdir -p %{buildroot}/usr/lib/nftban/scripts
install -m 0755 scripts/generate-help.sh %{buildroot}/usr/lib/nftban/scripts/generate-help.sh
install -m 0755 scripts/generate-wiki-operator.sh %{buildroot}/usr/lib/nftban/scripts/generate-wiki-operator.sh
install -m 0755 scripts/generate-wiki-auditor.sh %{buildroot}/usr/lib/nftban/scripts/generate-wiki-auditor.sh
# v1.98.1: Soak validation script (invoked by nftban-soak.service)
install -m 0755 scripts/nftban-soak-check.sh %{buildroot}/usr/lib/nftban/scripts/nftban-soak-check.sh

# Documentation moved to wiki (v1.0.20+)
# See: https://github.com/itcmsgr/nftban/wiki

# Test scripts
mkdir -p %{buildroot}/usr/lib/nftban/tests
find cli/lib/nftban/tests -type f -name "*.sh" -exec install -m 0755 {} %{buildroot}/usr/lib/nftban/tests/ \;

# v1.165 PR-B: the lib payload dirs are listed as <dir>/* in the manifest below,
# but the rpm /<dir>/* glob does NOT match dotfiles, so any staged dotfile (e.g.
# tests/.gitkeep brought in by the recursive cp above) would be left unpackaged
# and fail the strict EL9/EL10 build. Strip dotfiles from the buildroot lib tree
# so every /usr/lib/nftban/<dir>/* line is complete. No real shipped file under
# /usr/lib/nftban is a dotfile.
find %{buildroot}/usr/lib/nftban -name '.*' -type f -delete

# Config directories (must match the files manifest)
mkdir -p %{buildroot}/etc/nftban/{conf.d,distros,whitelist.d,blacklist.d,ports.d,rules.d,access.d}
mkdir -p %{buildroot}/etc/nftban/conf.d/botguard
mkdir -p %{buildroot}/etc/nftban/conf.d/botguard/profiles
mkdir -p %{buildroot}/var/lib/nftban/{feeds,geoip,staging,reports,botguard,community}
# v1.148 (5-A): community_stats.conf.default moved into canonical etc/nftban/conf.d/
# (staged by the cp -r above); explicit line removed.
mkdir -p %{buildroot}/var/log/nftban/botguard
mkdir -p %{buildroot}/var/cache/nftban
mkdir -p %{buildroot}/run/nftban

# SEC-INFRA Gate A (staging): scan the CONCRETE staged RPM payload (the build
# root) for unapproved private identifiers before packaging. BLOCKING — a nonzero
# exit aborts the install stage and fails the build. Binaries are skipped
# (NUL-byte detection); synthetic/test/approved-infra findings stay advisory.
# Degrades safely if the scanner or python3 is unavailable in the build env.
if command -v python3 >/dev/null 2>&1 && [ -f scripts/ci/privacy-scan.py ]; then
    echo "[NFTBan build] SEC-INFRA: scanning staged RPM payload for private-identifier disclosure..."
    python3 scripts/ci/privacy-scan.py --scope staging --root %{buildroot} --strict
fi

%pretrans -p <lua>
-- v1.234 (PR #1439): filesystem-restriction preflight + proven-ownership unlock.
-- One implementation (cli/lib/nftban/lib/nftban_immutable_owned.sh, injected at
-- build time) shared with the DEB scripts and the CLI. It runs here, before this
-- package unpacks anything: every destination that cannot be modified is named with
-- its cause (IMMUTABLE / APPEND-ONLY / READ-ONLY / WRITE-DENIED) and the scriptlet
-- fails, which makes RPM skip THIS package. (A failed pretrans does not necessarily
-- stop other packages or dependency changes in the same transaction.) Only flags
-- whose ownership NFTBan can PROVE are removed; the pre-v1.234 recursive unlock of
-- /usr/lib/nftban (which removed administrator flags) is gone.
local nftban_lib = [==[
${rpm_immut_lib}
]==]
local nftban_main = [==[
if ! nftban_immut_pkg_preflight rpm; then exit 1; fi
date -u +%%s > /run/nftban-rpm-txn-start 2>/dev/null || true
nftban_immut_unlock_owned | sed 's/^/nftban: immutable flag /' >&2
exit 0
]==]
local nftban_sh = nil
for _, c in ipairs({"/bin/sh", "/usr/bin/sh"}) do
    if posix.access(c, "x") then nftban_sh = c; break end
end
if not nftban_sh then
    io.stderr:write("nftban: WARN no /bin/sh during pretrans - filesystem restriction preflight UNMEASURED\n")
else
    local tmp = os.tmpname()
    local fh = io.open(tmp, "w")
    if not fh then
        io.stderr:write("nftban: WARN cannot write " .. tmp .. " - filesystem restriction preflight UNMEASURED\n")
    else
        fh:write(nftban_lib, "\n", nftban_main)
        fh:close()
        local ok, how, code = os.execute(nftban_sh .. " " .. tmp)
        os.remove(tmp)
        if ok ~= true and ok ~= 0 then
            error("nftban: filesystem restriction preflight refused this package (exit " .. tostring(code) .. ")", 0)
        end
    end
end

%pre
# v1.234 (PR #1439): this package's pretrans unlocked NFTBan's own PROVEN
# immutable flags; any failing exit of this scriptlet re-applies exactly those
# (record-proven) and reports a re-lock that fails.
${rpm_immut_lib}
trap '_nftban_rc=\$?; if [ "\$_nftban_rc" -ne 0 ]; then nftban_immut_relock_owned | sed "s/^/[NFTBan] immutable flag /" >&2; fi' EXIT
# v1.239 (owner 2026-11-30): the root locks live only in /run/nftban-writers; on upgrade (\$1 >= 2)
# a version older than 1.238, or one that cannot be read from the old package's VERSION file,
# stops here, first, before any other check (the trap above relocks).
if [ "\$1" -ge 2 ] 2>/dev/null; then
    nftban_lock_bridge_preflight upgrade "\$(head -n 1 /usr/lib/nftban/VERSION 2>/dev/null)" || exit 1
fi
# v1.235 C20 (owner D5): stop before the rebuild would erase forward rules NFTBan did
# not create (srv1-class Docker hosts). Nothing has changed yet; the trap above relocks.
# Every install and upgrade (owner 2026-10-08): confirmed absence proceeds; unmanaged
# forward rules STOP; an unreadable kernel (EPERM included) is UNKNOWN and STOPS.
# v1.235 K2/K2-c (owner 2026-10-08): an INVALID or unreadable master switch stops here, before
# any change (absent = the agreed default). Same reader as every other.
nftban_master_switch_preflight || exit 1
nftban_forward_unmanaged_preflight || exit 1
# v1.238 D1/D2 (owner 2026-11-23): on upgrade (\$1 = 2), stop before the unified module-switch rule
# would change what this host enforces. The installed version is read from the old package's own
# VERSION file (still on disk before the new files land; no nested rpm database query).
if [ "\$1" -ge 2 ] 2>/dev/null; then
    nftban_module_switch_preflight "\$(head -n 1 /usr/lib/nftban/VERSION 2>/dev/null)" || exit 1
fi
# =============================================================================
# v108-item7c: Deprecated nftban-ui / GOTH GUI unit cleanup (NEW-package-side)
# =============================================================================
# Runs on install + upgrade. Touches ONLY deprecated units (build/deprecated-units.yaml).
# Idempotent. Silent on absence. Closes srv1-class stale residue from hosts upgrading
# from packages that pre-date v1.100.1b.A (GOTH PR-D4 stage 1).
# Generated content (DO NOT EDIT here — edit build/generate-systemd-maintainer-scripts.sh):
${rpm_pre_deprecated_body}
# =============================================================================
# NFTBan - PREREQUISITE CHECKS
# =============================================================================
# v1.39.0: If this fails with dependency errors, use dnf/yum instead:
#   dnf install ./nftban-core-*.rpm    (auto-resolves dependencies)
echo ""
echo "════════════════════════════════════════════════════════════════════════════════"
echo "  NFTBan v%{version} - Installation Prerequisite Checks"
echo "════════════════════════════════════════════════════════════════════════════════"
%if 0%{?suse_version}
echo "  TIP: Use 'zypper install --allow-unsigned-rpm ./nftban-suse16-x86_64.rpm' for automatic dependency resolution"
%else
echo "  TIP: Use 'dnf install ./nftban-core-*.rpm' for automatic dependency resolution"
%endif
echo "════════════════════════════════════════════════════════════════════════════════"
echo ""

PREREQ_FAILED=0
PREREQ_ERRORS=""

# -----------------------------------------------------------------------------
# CHECK 1: Operating System Version
# -----------------------------------------------------------------------------
if [ -f /etc/os-release ]; then
    . /etc/os-release
    echo "[✓] Operating System: \$PRETTY_NAME"

    # Check for supported OS
    case "\$ID" in
        rhel|rocky|almalinux|centos|fedora)
            echo "[✓] Supported OS family: RHEL/Rocky/AlmaLinux/CentOS/Fedora"
            ;;
        opensuse-leap|sles)
            echo "[✓] Supported OS family: openSUSE Leap/SUSE Linux Enterprise Server"
            ;;
        *)
            echo "[!] Warning: Untested OS: \$ID (may work, but not officially supported)"
            ;;
    esac

    # Check EL version matches package (prevent wrong RPM install)
    # %{release} expands at RPM build time to e.g. "1.el9" or "1.el10"
    PKG_RELEASE_TAG="%{release}"
    SYS_EL_VER="\${VERSION_ID%%%%.*}"
    case "\$ID" in
        rhel|rocky|almalinux|centos|ol)
            PKG_EL_VER=\$(echo "\$PKG_RELEASE_TAG" | sed -n 's/.*el\([0-9]*\).*/\1/p')
            if [ -n "\$PKG_EL_VER" ] && [ -n "\$SYS_EL_VER" ]; then
                if [ "\$PKG_EL_VER" != "\$SYS_EL_VER" ]; then
                    echo "[✗] ERROR: Wrong package for this system!"
                    echo "    Package built for: EL\${PKG_EL_VER}"
                    echo "    System version:    EL\${SYS_EL_VER}"
                    echo "    Use the correct package: nftban-el\${SYS_EL_VER}-x86_64.rpm"
                    PREREQ_FAILED=1
                    PREREQ_ERRORS="WRONG PACKAGE: This is an EL\${PKG_EL_VER} package but you are running EL\${SYS_EL_VER}. Download: nftban-el\${SYS_EL_VER}-x86_64.rpm"
                fi
            fi
            ;;
    esac
else
    echo "[✗] ERROR: Cannot detect OS version (/etc/os-release missing)"
    PREREQ_FAILED=1
    PREREQ_ERRORS="Cannot detect OS version (/etc/os-release missing)"
fi

# -----------------------------------------------------------------------------
# CHECK 2: Required Commands
# -----------------------------------------------------------------------------
echo ""
echo "Checking required commands..."

# Critical commands (must be present)
for cmd in nft systemctl curl jq tar; do
    if command -v \$cmd >/dev/null 2>&1; then
        echo "[✓] Found: \$cmd"
    else
        echo "[✗] MISSING: \$cmd (CRITICAL)"
        PREREQ_FAILED=1
    fi
done

# Optional commands (nice to have, but not critical)
if command -v ip >/dev/null 2>&1; then
    echo "[✓] Found: ip (iproute2)"
else
    echo "[i] Info: ip command not found (optional, will use fallback methods)"
fi

# Check for other firewall tools
echo ""
echo "Checking for other firewall tools..."
LEGACY_FOUND=0

if command -v iptables >/dev/null 2>&1 || command -v ip6tables >/dev/null 2>&1; then
    # Differentiate iptables-nft (conflicts) vs iptables-legacy (co-exists)
    IPT_VERSION=\$(iptables --version 2>/dev/null || echo "")
    if echo "\$IPT_VERSION" | grep >/dev/null "nf_tables"; then
        # v1.160: soften to advisory wording (CHECK 4 remains the authoritative
        # active-conflict gate). Detection unchanged: iptables --version | grep nf_tables.
        echo "[i] INFO: iptables-nft detected (advisory)"
        echo "    iptables-nft translates iptables rules into nftables and may"
        echo "    create conflicting tables (e.g. 'ip filter')."
    else
        echo "[i] INFO: iptables detected (co-exists with nftables)"
        echo "    iptables-legacy uses a separate kernel API from nftables."
        echo "    Both can run simultaneously. NFTBan uses its own 'nftban' table."
        echo "    cPanel/WHM and other hosting panels may require iptables."
    fi
fi

# v1.160: state-aware firewall package wording.
# CHECK 2 reports package PRESENCE + STATE as an advisory; CHECK 4 below remains
# the authoritative ACTIVE-conflict gate. Previously CHECK 2 warned purely on
# package presence, contradicting CHECK 4's service-state result ("No conflicting
# firewall services detected"). Now both stages agree: present-but-inactive is an
# advisory here, not a conflict. State helpers are guarded with command -v systemctl
# so a host without systemd degrades to a plain "installed" advisory.

# nftban_fw_pkg_wording: classify an installed firewall package by service state
# and print state-aware wording. Mirrored verbatim in the DEB preinst and unit-
# tested via cli/lib/nftban/tests/firewall_pkg_wording_v160.sh.
#   \$1 = display name (e.g. "firewalld" / "ufw")
#   \$2 = systemd unit name (e.g. "firewalld" / "ufw")
#   \$3 = remove-hint command (e.g. "dnf remove firewalld")
#   \$4 = active-override: "active"/"inactive"/"" — when non-empty, used instead of
#         systemctl is-active (lets ufw pass its 'ufw status' result).
# Sets LEGACY_FOUND=1 only for the active case (true conflict now).
nftban_fw_pkg_wording() {
    fw_name="\$1"; fw_unit="\$2"; fw_remove="\$3"; fw_active_override="\$4"
    fw_active=0; fw_enabled=0; fw_masked=0

    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-masked "\$fw_unit" >/dev/null 2>&1; then
            fw_masked=1
        fi
        if [ "\$(systemctl is-enabled "\$fw_unit" 2>/dev/null)" = "masked" ]; then
            fw_masked=1
        fi
        if systemctl is-enabled "\$fw_unit" >/dev/null 2>&1; then
            fw_enabled=1
        fi
        if [ -z "\$fw_active_override" ] && systemctl is-active "\$fw_unit" >/dev/null 2>&1; then
            fw_active=1
        fi
    fi
    if [ "\$fw_active_override" = "active" ]; then
        fw_active=1
    fi

    if [ "\$fw_active" -eq 1 ]; then
        echo "[!] WARNING: \$fw_name is installed and ACTIVE (conflicts with nftables)"
        echo "    NFTBan manages nftables directly. An active \$fw_name will conflict."
        echo "    NFTBan does not change \$fw_name. Please resolve the conflict manually."
        LEGACY_FOUND=1
    elif [ "\$fw_masked" -eq 1 ]; then
        echo "[i] INFO: \$fw_name is installed but masked — will not start; acceptable"
    elif [ "\$fw_enabled" -eq 1 ]; then
        echo "[!] WARNING: \$fw_name is installed and enabled but inactive"
        echo "    It will start on boot and may then conflict with NFTBan."
        echo "    NFTBan does not change \$fw_name. Please resolve the conflict manually."
    else
        echo "[i] INFO: \$fw_name is installed but inactive — no conflict now"
        echo "    Remove (\$fw_remove) or keep it disabled."
    fi
}

if command -v ufw >/dev/null 2>&1; then
    # ufw: prefer its own status for the active determination.
    if LANGUAGE="" LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        nftban_fw_pkg_wording "ufw" "ufw" "dnf remove ufw" "active"
    else
        nftban_fw_pkg_wording "ufw" "ufw" "dnf remove ufw" "inactive"
    fi
fi

if command -v firewall-cmd >/dev/null 2>&1; then
    nftban_fw_pkg_wording "firewalld" "firewalld" "dnf remove firewalld" ""
fi

if [ \$LEGACY_FOUND -eq 0 ]; then
    echo "[✓] No conflicting firewall tools detected"
fi

# -----------------------------------------------------------------------------
# CHECK 3: Kernel nftables Support
# -----------------------------------------------------------------------------
echo ""
echo "Checking kernel nftables support..."

if [ -d /proc/sys/net/netfilter ]; then
    echo "[✓] Netfilter subsystem available"
else
    echo "[✗] ERROR: Netfilter not available in kernel"
    PREREQ_FAILED=1
fi

# Check if nft can list rulesets (indicates kernel support)
if nft list ruleset >/dev/null 2>&1; then
    echo "[✓] nftables kernel modules loaded"
else
    echo "[!] Warning: nftables modules not loaded (will auto-load on first use)"
fi

# -----------------------------------------------------------------------------
# CHECK 4: Conflicting Firewall Services
# -----------------------------------------------------------------------------
echo ""
echo "Checking for conflicting firewall services..."

# v1.242 (owner 2026-12-29): another firewall or Fail2ban never stops the package and is never changed.
# The answer first: in a pipe its exit code is lost (1 = not checked, which is not "no conflict").
if _nxf_found=\$(nftban_exclusive_firewall_conflicts); then _nxf_checked=1; else _nxf_checked=0; fi
CONFLICTS=\$(printf '%s\n' "\$_nxf_found" | cut -d'|' -f1 | paste -sd ' ' -)
if [ "\$_nxf_checked" -eq 0 ] || [ -n "\$CONFLICTS" ]; then
    [ -z "\$CONFLICTS" ] || echo "[!] Also on this server: \$CONFLICTS"
    [ "\$_nxf_checked" -eq 1 ] || echo "[!] WARNING: NOT CHECKED whether another firewall or Fail2ban runs: systemctl gives no answer (for example in a chroot)."
    if [ "\$1" -eq 1 ] 2>/dev/null && [ ! -e /usr/lib/nftban/VERSION ]; then
        echo "    NFTBan will be installed, but NOT ACTIVE. The steps follow at the end."
    else
        echo "    The update goes on and does not change this. Details: nftban health conflicts"
    fi
else
    echo "[✓] No conflicting firewall services detected"
fi

# -----------------------------------------------------------------------------
# CHECK 5: Required Repositories (Information Only)
# -----------------------------------------------------------------------------
%if ! 0%{?suse_version}
echo ""
echo "Checking available repositories..."

# Check for EPEL (informational - not critical)
if dnf repolist enabled 2>/dev/null | grep -q epel; then
    echo "[✓] EPEL repository: enabled"
else
    echo "[i] Info: EPEL repository not enabled"
    echo "    Some optional packages may require EPEL."
    echo "    To enable: dnf install -y epel-release"
    echo ""
fi
%endif

# NOTE: CRB/PowerTools NOT required - all NFTBan deps are in base/AppStream repos

# -----------------------------------------------------------------------------
# CHECK 6: Network Connectivity (for GeoIP download)
# -----------------------------------------------------------------------------
echo ""
echo "Checking network connectivity..."

if curl -sI --connect-timeout 5 https://github.com >/dev/null 2>&1; then
    echo "[✓] Internet connectivity: OK (github.com reachable)"
else
    echo "[!] Warning: Cannot reach github.com"
    echo "    GeoIP database download may fail."
    echo "    You can manually download later: nftban-core geoip update"
    echo ""
fi

# -----------------------------------------------------------------------------
# FINAL RESULT
# -----------------------------------------------------------------------------
echo ""
echo "════════════════════════════════════════════════════════════════════════════════"

if [ \$PREREQ_FAILED -eq 1 ]; then
    echo "[✗] PREREQUISITE CHECK FAILED"
    echo ""
    if [ -n "\$PREREQ_ERRORS" ]; then
        echo "ROOT CAUSE: \$PREREQ_ERRORS"
        echo ""
    fi
    echo "Please fix the errors above and try again."
    echo "════════════════════════════════════════════════════════════════════════════════"
    echo ""
    # Print root cause to stderr as well (survives RPM/DNF noise)
    [ -n "\$PREREQ_ERRORS" ] && echo "NFTBan: \$PREREQ_ERRORS" >&2
    exit 1
fi

echo "[✓] All critical prerequisites satisfied"
echo "════════════════════════════════════════════════════════════════════════════════"
echo ""

# =============================================================================
# STEP 1: Create system groups
# =============================================================================
# NFTBan v1.0.19 uses 2-group model (nftban-panel group retired v1.137):
#   nftban: All operators (CLI + full service management)
#   nftban-auditor: Read-only audit access (systemd status queries)
getent group nftban >/dev/null || groupadd -r nftban
getent group nftban-auditor >/dev/null || groupadd -r nftban-auditor
getent group suricata >/dev/null || groupadd -r suricata

# Backward compatibility: nftban-auditor → nftban-auditor (renamed in v1.0.19)
if getent group nftban-auditor >/dev/null 2>&1; then
    echo "[NFTBan] Migrating nftban-auditor → nftban-auditor group..."
    # Copy members from old group to new group
    for member in \$(getent group nftban-auditor | cut -d: -f4 | tr ',' ' '); do
        usermod -a -G nftban-auditor "\$member" 2>/dev/null || true
    done
fi

# Create system user
getent passwd nftban >/dev/null || useradd -r -g nftban -d /var/lib/nftban -s /usr/sbin/nologin -c "NFTBan system user" nftban

# Add root to nftban group for CLI access
usermod -a -G nftban root 2>/dev/null || true

%post
# =============================================================================
# NFTBan v1.73.0 - Go-based installer (replaces the shell post scriptlet)
# =============================================================================
# The Go binary handles: detection, rendering, switchop, services, validation.
# This thin wrapper just determines install mode and calls the binary.

NFTBAN_INSTALLER="/usr/lib/nftban/bin/nftban-installer"
NFTBAN_VERSION="${PKG_VERSION}"

# Determine install mode from RPM scriptlet argument
# \$1 == 1: fresh install, \$1 >= 2: upgrade
if [ "\$1" -ge 2 ] 2>/dev/null; then
    INSTALL_MODE="upgrade"
else
    INSTALL_MODE="install"
fi

# =============================================================================
# v1.147-A: load the nftban SELinux policy module (D-NFTBAN-EL-SELINUX-DAEMON-NETLINK)
# =============================================================================
# The .te/.fc shipped since v1.19.12 but were never compiled or loaded, so on
# SELinux Enforcing the daemon ran unlabeled (init_t) and its netlink socket was
# denied ("failed to list tables: socket: permission denied"). Load the module
# (enforcing nftband_t domain; NOT permissive) and relabel BEFORE the Go
# installer starts the daemon, so nftband transitions to nftband_t on first
# start. Prefer the build-shipped nftban.pp; fall back to compile-on-target.
# Guarded + idempotent + strict no-op on SELinux Disabled/absent.
if command -v semodule >/dev/null 2>&1 && selinuxenabled 2>/dev/null; then
    _nftban_sel=/usr/share/nftban/selinux
    _nftban_sel_ok=no
    # v1.238.3: the shipped module first; if it does not load (built against a different policy
    # version), compile on this host when selinux-policy-devel is present (in a temp dir, never in
    # the package directory); if it still is not loaded, SAY SO. A silent failure here left nftband
    # without its domain and BotGuard unapplied on EL10 (FAILED_REBUILD), with nothing on screen.
    _nftban_sel_err=""
    if [ -f "\$_nftban_sel/nftban.pp" ] && _nftban_sel_err=\$(semodule -i "\$_nftban_sel/nftban.pp" 2>&1); then
        _nftban_sel_ok=yes
    elif [ -f /usr/share/selinux/devel/Makefile ]; then
        _nftban_selw=\$(mktemp -d /var/tmp/nftban-selinux.XXXXXX 2>/dev/null) || _nftban_selw=""
        if [ -n "\$_nftban_selw" ] \
           && cp "\$_nftban_sel/nftban.te" "\$_nftban_sel/nftban.fc" "\$_nftban_sel/nftban.if" "\$_nftban_selw/" 2>/dev/null \
           && ( cd "\$_nftban_selw" && make -f /usr/share/selinux/devel/Makefile nftban.pp >/dev/null 2>&1 \
                && semodule -i nftban.pp 2>/dev/null ); then
            _nftban_sel_ok=yes
        fi
        case "\$_nftban_selw" in /var/tmp/nftban-selinux.*) rm -rf -- "\$_nftban_selw" ;; esac
        unset _nftban_selw
    fi
    if [ "\$_nftban_sel_ok" != yes ]; then
        # v1.240: name the cause (e.g. "policydb module version 24 does not match my version range 4-23").
        _nftban_sel_why=\$(echo "\$_nftban_sel_err" | sed -n '/does not match\|Failed to resolve\|rror/p' | sed -n '1p')
        echo "[NFTBan WARNING] The NFTBan SELinux policy module was NOT loaded (semodule -i failed\${_nftban_sel_why:+: \$_nftban_sel_why})." >&2
        echo "[NFTBan WARNING] nftband then runs without its SELinux domain and firewall rebuilds may fail." >&2
        echo "[NFTBan WARNING] Fix: install selinux-policy-devel, then reinstall nftban-core (it compiles the module for this host)." >&2
    fi
    restorecon -R /usr/sbin/nftban /usr/lib/nftban/bin /etc/nftban /var/lib/nftban /var/log/nftban /run/nftban /run/nftban-writers /var/cache/nftban 2>/dev/null || true
    # v1.240 (OBS-GEOIP-DOWNLOAD-CONNECT-PERMISSION-DENIED-IN-UPGRADE-WINDOW): while the module
    # was NOT loaded (e.g. v1.239.3 on Rocky 10.1) nftban-core-geoip.service ran as init_t,
    # which may not name_connect to http_port_t (dontaudit: no AVC) - "connect: permission
    # denied", a failed unit that the installer below then counted (upgrade DEGRADED).
    # Measured: every run before this scriptlet loaded the module failed, every run after it
    # (nftband_exec_t, module loaded) succeeded. Now that the module and labels are in
    # place, clear that failure and run the refresh once more (no-block: it downloads).
    if [ "\$_nftban_sel_ok" = yes ] && systemctl is-failed --quiet nftban-core-geoip.service 2>/dev/null; then
        systemctl reset-failed nftban-core-geoip.service 2>/dev/null || true
        systemctl start --no-block nftban-core-geoip.service 2>/dev/null || true
        echo "[NFTBan] SELinux module loaded: re-running the GeoIP refresh that failed without it." >&2
    fi
    unset _nftban_sel_ok _nftban_sel_err _nftban_sel_why
    unset _nftban_sel
fi

# =============================================================================
# v1.146 Phase-D: CVE-2025-NFTBAN-001 inet-filter classify-then-act
# =============================================================================
# Drift-checked twin of packaging/deb/postinst:_nftban_classify_inet_filter
# v1.242 (owner 2026-12-29): it deletes nothing; the installer decides about the table after its
# check for other firewalls. Populated, operator-owned table: fresh install prints the
# runbook, skips activation and fails this scriptlet, as the DEB postinst does (v1.242,
# owner 2026-12-24); upgrade warns and continues; beside another firewall or Fail2ban a
# fresh install goes on too, because NFTBan then stays inactive.
_nftban_classify_inet_filter() {
    command -v nft >/dev/null 2>&1 || { echo NONE; return 0; }
    nft list table inet filter >/dev/null 2>&1 || { echo NONE; return 0; }
    _rules=\$(nft list table inet filter 2>/dev/null \
        | grep -vE '^[[:space:]]*(table|chain|type |policy|[}]|#)' \
        | grep -cE '[^[:space:]]' || true)
    if [ "\${_rules:-0}" -eq 0 ]; then echo EMPTY; return 0; fi
    # Explicit opt-in for a host that is KNOWN to carry a stale populated table. No
    # interactive prompt: installs run non-interactively (apt/dnf -y, cloud-init, panels).
    if [ "\${NFTBAN_ALLOW_REMOVE_INET_FILTER:-0}" = "1" ]; then echo OVERRIDE; return 0; fi
    echo POPULATED; return 0
}
_ifverdict=\$(_nftban_classify_inet_filter)
case "\$_ifverdict" in
    OVERRIDE)
        echo "[NFTBan WARN] HIGH-RISK: NFTBAN_ALLOW_REMOVE_INET_FILTER=1 is set: the installer removes the POPULATED 'inet filter' table with its rules, unless another firewall is found." >&2 ;;
    POPULATED)
        if [ "\$1" -ge 2 ] 2>/dev/null; then
            echo "[NFTBan WARN] Populated 'inet filter' table present - NOT removed (operator-owned)." >&2
            echo "[NFTBan WARN] It may shadow nftban blocking (CVE-2025-NFTBAN-001)." >&2
        elif ! _ifothers=\$(. /usr/lib/nftban/lib/nftban_immutable_owned.sh && nftban_exclusive_firewall_conflicts); then
            echo "[NFTBan WARN] Populated 'inet filter' table present - NOT changed. The check for other firewalls could not run. NFTBan stays inactive." >&2
        elif [ -n "\$_ifothers" ]; then
            echo "[NFTBan WARN] Populated 'inet filter' table present - NOT changed. NFTBan stays inactive." >&2
        else
            echo "[NFTBan ERROR] nftban installed but firewall activation was skipped because an operator-owned inet filter table exists. Remove or migrate the conflicting table, then run: nftban-installer --repair" >&2
            exit 1
        fi ;;
esac

# =============================================================================
# STEP 0: optional /usr/bin/yq convenience link (internal callers use the bundled binary)
# =============================================================================
# v1.234 (PR #1439, RPM twin of the DEB postinst _nftban_link_yq): optional
# operator convenience link. NFTBan's own yq consumers call the bundled
# /usr/lib/nftban/bin/yq directly. Created only when no yq is on PATH and
# /usr/bin/yq does not exist; an existing system yq is never replaced; a
# restricted /usr/bin is reported, never fatal, and never modified.
_nftban_link_yq() {
    [ -x /usr/lib/nftban/bin/yq ] || return 0
    if [ -e /usr/bin/yq ] || [ -L /usr/bin/yq ]; then
        return 0
    fi
    if command -v yq >/dev/null 2>&1; then
        echo "[NFTBan]   yq found at \$(command -v yq); /usr/bin/yq link not created (bundled yq is used internally)"
        return 0
    fi
    if _yq_err=\$(ln -s /usr/lib/nftban/bin/yq /usr/bin/yq 2>&1); then
        echo "[NFTBan]   yq v4 linked from bundled binary"
    else
        echo "[NFTBan WARN] Could not create /usr/bin/yq -> /usr/lib/nftban/bin/yq: \${_yq_err}" >&2
        echo "[NFTBan WARN]   /usr/bin refused the link (check: lsattr -d /usr/bin; findmnt -T /usr/bin)." >&2
        echo "[NFTBan WARN]   Continuing: the link is optional; NFTBan does not change /usr/bin attributes." >&2
    fi
    return 0
}
_nftban_link_yq

# =============================================================================
# STEP 0.5: Defensive systemd-tmpfiles --create (v1.114 mirror of v1.112.2 DEB)
# =============================================================================
# RPM already ships /var/cache/nftban as a package-owned directory via the
# generated spec's install-time directory creation and packaged files list, so
# the V112.2 status=226/NAMESPACE failure (Failed to set up mount namespacing)
# was reproduced 0/5 on RPM during V112.2 validation. This call is
# defense-in-depth — protects against any future regression where the package
# payload's mkdir entry is removed, and provides symmetric behavior with the
# v1.112.2 DEB-postinst fix at packaging/deb/postinst:196-203.
# systemd-tmpfiles --create is idempotent (only creates missing entries) and
# silenced with 2>/dev/null || true to never fail the scriptlet.
if [ -f /usr/lib/tmpfiles.d/nftban.conf ]; then
    systemd-tmpfiles --create /usr/lib/tmpfiles.d/nftban.conf 2>/dev/null || true
fi

# v1.239.1 B2: remove a VERIFIED obsolete /etc/tmpfiles.d/nftban.conf here, as root and outside
# any service sandbox, before the next boot applies it instead of the packaged rules (v1.239.0
# RC R1: /run/nftban-writers missing after reboot, nftband did not start). Same shared check as
# health/auto-heal: only a copy whose sha256 an NFTBan release shipped is removed, after a
# backup; any other override is kept and reported. Never fails the scriptlet; a failed removal
# is printed as a WARNING. (Twin of the DEB postinst block.)
if [ -r /usr/lib/nftban/lib/tmpfiles_override.sh ]; then
    _nftban_tmpf_rc=0
    _nftban_tmpf_out=\$(bash -c '. /usr/lib/nftban/lib/tmpfiles_override.sh && nftban_tmpfiles_override_check heal' 2>&1) || _nftban_tmpf_rc=\$?
    if [ -n "\$_nftban_tmpf_out" ]; then
        while IFS= read -r _nftban_tmpf_line; do
            if [ "\$_nftban_tmpf_rc" -eq 0 ]; then echo "[NFTBan] \$_nftban_tmpf_line"; else echo "[NFTBan WARN] \$_nftban_tmpf_line"; fi
        done <<< "\$_nftban_tmpf_out"
    fi
    unset _nftban_tmpf_rc _nftban_tmpf_out _nftban_tmpf_line
fi

# =============================================================================
# STEP 0b (v1.222.0 DELTA-L1): generate the effective log-retention policy (or the
# bounded template fallback) BEFORE the installer's validate phase, so its
# logretention_policy_ready assertion gates the COMMITTED/DEGRADED verdict on a
# genuinely-present, valid, active policy. NON-FATAL to rpm — a failure here
# surfaces as DEGRADED via that assertion, never a hard scriptlet error.
# =============================================================================
_nftban_generate_logretention() {
    _lr_core=/usr/lib/nftban/bin/nftban-core
    _lr_tmpl=/etc/nftban/templates/nftban.logrotate
    _lr_active=/etc/logrotate.d/nftban
    _lr_state=/var/lib/nftban/generated/logrotate/nftban-effective.state.json
    [ -x "\$_lr_core" ] || { echo "[NFTBan] WARN: nftban-core absent; log-retention policy not generated."; return 0; }
    if "\$_lr_core" logretention generate install >/dev/null 2>&1; then
        echo "[NFTBan] v1.222.0: effective log-retention policy generated (nftban logs retention status)."
        return 0
    fi
    # Generation failed -> install the shipped template verbatim as the bounded
    # fallback, and CLEAR stale generated-state so readiness reports FALLBACK
    # (valid, self-heal pending), not a hash-drift failure.
    rm -f "\$_lr_state" 2>/dev/null || true
    if [ -f "\$_lr_tmpl" ] && cp -f "\$_lr_tmpl" "\$_lr_active" 2>/dev/null && chmod 0644 "\$_lr_active" 2>/dev/null; then
        echo "[NFTBan] WARN: log-retention generation failed; bounded template fallback active (self-heal pending)."
        return 0
    fi
    # Generation AND fallback both failed -> structured durable error; the
    # readiness assertion will drive the install verdict to DEGRADED.
    _lr_msg=\$(
        echo "[NFTBan][ERROR] LOG_RETENTION_POLICY_UNAVAILABLE (generation AND fallback failed)"
        echo "  generation_result = FAILED"
        echo "  fallback_result   = FAILED"
        echo "  policy_path        = \$_lr_active"
        echo "  template_source    = \$_lr_tmpl"
        echo "  validator          = logrotate -d \$_lr_active"
        echo "  maintenance_timer  = \$(systemctl is-active nftban-maintenance.timer 2>/dev/null || echo unknown)"
        echo "  remediation        = nftban logs retention status; \$_lr_core logretention generate install; logrotate -d \$_lr_active; nftban validate"
    )
    printf '%%s\\n' "\$_lr_msg" >&2 || true
    # v1.241 FS-NOFOLLOW-001 (D13/D14): the log directory belongs to the service account; a link or FIFO is refused
    printf '%%s\\n' "\$_lr_msg" | dd of=/var/log/nftban/installer.log oflag=append,nofollow,nonblock conv=notrunc 2>/dev/null || true
    return 0
}
_nftban_migrate_reports_to_log() {
    # v1.228.5 FHS: operational reports moved /var/lib/nftban/reports -> /var/log/nftban/reports.
    # Under /var/lib they carried SELinux nftban_var_lib_t, which logrotate_t cannot access, so
    # the package-generated stanza failed the WHOLE system-wide logrotate.service daily (MEASURED
    # on AlmaLinux 9.7 Enforcing). Runs BEFORE the generator so the new stanza rotates files
    # already at the new path. ONLY the declared report patterns move: auditors/ (the 0770
    # root:nftban-auditor capability boundary) and baseline/ are directories and never match.
    _old=/var/lib/nftban/reports
    _new=/var/log/nftban/reports
    # v1.228.5: the audit log is migrated BEFORE the reports guard below.
    # MEASURED defect: it was placed after \`[ -d \$_old ] || return 0\`, so on any
    # host without /var/lib/nftban/reports the audit-log migration was skipped
    # entirely — gated on an unrelated directory.
    # v1.228.5: the audit log moves with the same contract. MEASURED failure without
    # this block: the writer and the logrotate stanza both repointed to /var/log while
    # 732 lines of history stayed at /var/lib — SPLIT history, and the orphan is targeted
    # by ZERO stanzas so it grows unbounded with no rotation authority.
    _oa=/var/lib/nftban/permissions_audit.log
    _na=/var/log/nftban/permissions_audit.log
    if [ -f "\$_oa" ] && [ ! -L "\$_oa" ]; then
        # Owner and mode are set at the source: /var/lib/nftban is root's, and a rename keeps
        # both. mv -T replaces the destination name itself and never enters a directory there.
        chown -h nftban:nftban "\$_oa" 2>/dev/null || true
        chmod 0640 "\$_oa" 2>/dev/null || true
        mkdir -p /var/log/nftban 2>/dev/null || true
        if [ -f "\$_na" ]; then
            # BOTH exist: never overwrite, and never concatenate — the old entries PREDATE
            # the new ones, so appending would corrupt chronological order in an audit
            # trail. Preserve the predecessor beside it under a discoverable name.
            mv -fT "\$_oa" "\$_na.pre-v1.228.5" 2>/dev/null || true
        else
            mv -fT "\$_oa" "\$_na" 2>/dev/null || true
        fi
        # Relabel the audit log HERE, not at the end of the function. MEASURED defect:
        # the end-of-function restorecon sits AFTER \`[ -d \$_old ] || return 0\`, so on a
        # host with an audit log but NO /var/lib/nftban/reports the file was moved and
        # never relabelled — keeping nftban_var_lib_t at its new /var/log path, which is
        # exactly the label logrotate_t cannot read. Each move relabels what it moved.
        if command -v restorecon >/dev/null 2>&1; then
            restorecon -F "\$_na" >/dev/null 2>&1 || true
            [ -f "\$_na.pre-v1.228.5" ] && restorecon -F "\$_na.pre-v1.228.5" >/dev/null 2>&1 || true
        fi
    fi

    # ── v1.229.3 P1-4 · ROTATED SIBLINGS ────────────────────────────────────────
    # The block above is gated on the EXACT head filename, so rotated siblings
    # written while the old /var/lib stanza was live (v1.150 -> v1.228.5) were never
    # moved, never rotated and never deleted. Measured: 9 files / ~8.9 MB on monitor.
    #
    # ⛔ Deliberately OUTSIDE the head-file guard: once the head file has been
    # migrated, that guard is false, yet the siblings can still be present. Nesting
    # this inside it would make the migration succeed once and then silently skip the
    # remainder forever.
    #
    # ⛔ EXACT PATTERNS ONLY — never a glob sweep of /var/lib. Each pattern is the
    # audit basename plus a logrotate suffix grammar (numbered or dateext, optionally
    # compressed). An unmatched glob stays literal and is skipped by the -f test.
    for _sib in \
        /var/lib/nftban/permissions_audit.log.[0-9] \
        /var/lib/nftban/permissions_audit.log.[0-9][0-9] \
        /var/lib/nftban/permissions_audit.log.[0-9].gz \
        /var/lib/nftban/permissions_audit.log.[0-9][0-9].gz \
        /var/lib/nftban/permissions_audit.log-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9] \
        /var/lib/nftban/permissions_audit.log-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9].gz
    do
        [ -f "\$_sib" ] || continue
        # a symlink is not ours to relocate: move the link and the target is orphaned,
        # follow it and we write outside the audited namespace.
        [ -L "\$_sib" ] && continue
        # ⛔ NO COMMAND SUBSTITUTION HERE. A backtick or \$( ) in this heredoc runs at
        # SPEC GENERATION time, not at install time — caught by
        # operator_config_not_package_owned_v1229_test. POSIX parameter expansion has
        # no such hazard.
        _sdst=/var/log/nftban/\${_sib##*/}
        # never overwrite and never concatenate — same rule as the head file.
        if [ -e "\$_sdst" ]; then _sdst="\$_sdst.pre-v1.228.5"; fi
        [ -e "\$_sdst" ] && continue
        # owner and mode at the source, as for the head file
        chown -h nftban:nftban "\$_sib" 2>/dev/null || true
        chmod 0640 "\$_sib" 2>/dev/null || true
        mv -fT "\$_sib" "\$_sdst" 2>/dev/null || continue
        # relabel what was moved, at the move site — same MEASURED lesson as above.
        if command -v restorecon >/dev/null 2>&1; then
            restorecon -F "\$_sdst" >/dev/null 2>&1 || true
        fi
    done

    [ -d "\$_old" ] || return 0
    # v1.228.10 INV-PKG-OWN-01/02: only the exact report files this migration moves are claimed,
    # never the destination tree. DRIFT-CHECKED TWIN (packaging/deb/postinst and
    # packaging/build_nftban.sh): keep both families identical.
    # v1.241: both report directories belong to nftban. Root sets the owner of the report files
    # from inside their directory (-execdir, chown -h); the nftban account then creates the
    # directories, moves the files and sets their mode. There is no fallback to root.
    PATH=/usr/sbin:/usr/bin:/sbin:/bin find "\$_old" -mindepth 1 -maxdepth 2 \\( -path "\$_old/daily/*" -o ! -path "\$_old/*/*" \\) \\
        -type f -links 1 \\( -name '*.html' -o -name '*.txt' -o -name '*.json' \\) \\
        -execdir chown -h nftban:nftban -- {} + 2>/dev/null || true
    runuser -u nftban -- sh -c '
        umask 027; _rc=0
        for _sub in "" /daily; do
            _o="\$1\$_sub"; _n="\$2\$_sub"
            [ -d "\$_o" ] || continue
            for _f in "\$_o"/*.html "\$_o"/*.txt "\$_o"/*.json; do
                if [ ! -f "\$_f" ] || [ -L "\$_f" ]; then continue; fi
                _b="\${_f##*/}"; _d="\$_n"
                # BOTH exist: never overwrite. Archive the old copy deterministically.
                if [ -e "\$_n/\$_b" ]; then _d="\$2/archive/pre-v1.228.5"; fi
                if mkdir -p "\$_d" && mv -fT "\$_f" "\$_d/\$_b"; then chmod 0640 "\$_d/\$_b" || _rc=1; else _rc=1; fi
            done
        done
        exit "\$_rc"' sh "\$_old" "\$_new" 2>/dev/null \\
        || echo "[NFTBan] WARNING: not all reports were moved from \$_old to \$_new; the rest stay in \$_old."
    # v1.228.5 CRITICAL: \`mv\` PRESERVES the SELinux context. A file moved from /var/lib
    # arrives at /var/log still labelled nftban_var_lib_t — precisely the label logrotate_t
    # cannot read, so the migration would RELOCATE the defect instead of fixing it.
    # MEASURED on the legacy fixture: after migrating, logrotate.service still failed with
    #   avc: denied { getattr } path="/var/log/nftban/reports/*.html"
    #        tcontext=...:nftban_var_lib_t:s0 permissive=0
    # The scriptlet-level restorecon runs BEFORE this function, so it cannot relabel what
    # we move after it. Relabel here, inside the migration authority itself.
    # (Deliberately avoids naming the RPM section macro: a section token in a spec COMMENT
    #  is still parsed by rpm and can prematurely open a section — see the v1.165 guard.)
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -R /var/log/nftban >/dev/null 2>&1 || true
    fi
}

_nftban_migrate_reports_dir_conf() {
    # v1.228.5: /etc/nftban/conf.d/*.conf is %config(noreplace), so an UPGRADE keeps the
    # operator's existing file and drops the corrected default as .rpmnew. Changing the
    # shipped default therefore fixes fresh installs ONLY — an upgraded host would keep
    # pointing reports at /var/lib, where zero stanzas rotate them.
    # MEASURED: nftban-report-daily.service wrote /var/lib/nftban/reports/daily/*.html on
    # a candidate that had already migrated, because stats.conf still carried the old value.
    #
    # Rewrite ONLY when the live value is byte-identical to the OLD SHIPPED DEFAULT, i.e.
    # the operator never customised it. A customised value is left alone and reported —
    # silently rewriting operator configuration would be worse than the defect.
    for _cf in /etc/nftban/conf.d/stats.conf:STATS_REPORTS_DIR \
               /etc/nftban/conf.d/metrics.conf:NFTBAN_REPORTS_DIR; do
        _f="\${_cf%%:*}"; _k="\${_cf##*:}"
        [ -f "\$_f" ] || continue
        if grep -q "^\${_k}=\"/var/lib/nftban/reports\"" "\$_f" 2>/dev/null; then
            sed -i "s|^\${_k}=\"/var/lib/nftban/reports\".*|\${_k}=\"/var/log/nftban/reports\"   # v1.228.5: migrated from /var/lib|" "\$_f" 2>/dev/null || true
            echo "[NFTBan] \${_k} in \${_f}: migrated /var/lib -> /var/log (was the old shipped default)"
        elif grep -qE "^\${_k}=.*\/var\/lib\/nftban\/reports" "\$_f" 2>/dev/null; then
            echo "[NFTBan] WARNING: \${_k} in \${_f} points under /var/lib but was CUSTOMISED — left unchanged."
            echo "[NFTBan]          Reports written there are NOT rotated. Set it to /var/log/nftban/reports."
        fi
    done
}

_nftban_migrate_reports_dir_conf || true
_nftban_migrate_reports_to_log || true
_nftban_generate_logretention || true

# =============================================================================
# STEP 1: Run Go-based installer
# =============================================================================
if [ -x "\$NFTBAN_INSTALLER" ]; then
    echo "[NFTBan] Running nftban-installer (mode=\$INSTALL_MODE)..."

    # Run the Go installer — it handles everything:
    #   - SSH port detection (4 sources)
    #   - Panel detection (8 panels)
    #   - Conflict detection
    #   - Authority classification
    #   - FHS directory creation + permissions
    #   - nftables.conf rendering + validation
    #   - Ghost table cleanup
    #   - nftables enable + rebuild (FATAL on failure)
    #   - Daemon start (nftband socket+service)
    #   - Timer reconciliation (8 core + optional)
    #   - Stale file cleanup
    #   - Whitelist sync
    #   - Panel + login enable
    #   - Post-install assertions (8 checks)
    #   - Authority + history file writes
    #   - Full installer log at /var/log/nftban/installer.log
    # --- v1.228.0 Item 2: post-install outcome truth -----------------------------
    # The package manager reports success when the payload unpacks, NOT when the
    # installer succeeds. On stock enforcing EL9 the installer aborts
    # FAILED_NO_FIREWALL, the firewall never loads, and the transaction still
    # reports Complete!.
    #
    # Capture the transaction start IMMEDIATELY before the mutating invocation —
    # not at scriptlet start. Anything earlier widens the window in which a previous
    # transaction's state would look fresh.
    # Every %% is DOUBLED because this text is written into an RPM spec, where
    # rpmbuild expands macros before the shell ever sees the line -- INCLUDING
    # inside comments, which is why this comment doubles them too. A %%S followed
    # by a non-alphanumeric character (here the '.' before %%N) terminates the
    # macro name, so rpm resolves %%S as a parametric macro and the whole build
    # dies with "%%S: argument expected" -- no package at all, not a bad package.
    # The pre-existing +%%Y%%m%%dT%%H%%M%%SZ elsewhere in this file survives only
    # by accident: %%SZ reads as one undefined macro name and is left alone.
    # Do not rely on that.
    PACKAGE_SCRIPT_START_UTC="\$(date -u +'%%Y-%%m-%%dT%%H:%%M:%%S.%%NZ')"

    # Capture the exit code in a condition context, exactly as the DEB postinst
    # does. RPM supplies the scriptlet interpreter's flags, not this file — under
    # an errexit interpreter the bare-call-then-\$? form would abort the scriptlet
    # here and the verifier below would never run, which is precisely the failure
    # this gate exists to expose.
    INSTALLER_EXIT=0
    "\$NFTBAN_INSTALLER" --rpm --mode="\$INSTALL_MODE" || INSTALLER_EXIT=\$?

    # Run the read-only verifier UNCONDITIONALLY, after EVERY installer outcome.
    #
    # Running it only on failure would miss a stale COMMITTED after a lock-contention
    # exit 75; running it only on success would miss the case the gate exists for.
    # The verifier takes no lock and writes nothing, so it works even when the
    # mutating installer never started.
    #
    # Bash supplies execution context only (expected version, transaction start,
    # state dir). The installer remains the sole authority on state interpretation —
    # the eight canonical state/verdict tokens are emitted by it, never duplicated
    # here.
    NFTBAN_PKG_VERSION="\$(cat /usr/lib/nftban/VERSION 2>/dev/null || echo unknown)"
    VERIFY_EXIT=0
    "\$NFTBAN_INSTALLER" \
        --verify-install-state \
        --expected-version "\$NFTBAN_PKG_VERSION" \
        --not-before "\$PACKAGE_SCRIPT_START_UTC" \
        --state-dir "/var/lib/nftban/state" || VERIFY_EXIT=\$?

    # Execution context summary. VERIFIED is derived ONLY from the verifier: a
    # successful package transaction is not evidence of a verified installation.
    echo "NFTBAN_PACKAGE_INSTALLER_EXIT=\${INSTALLER_EXIT}"
    echo "NFTBAN_PACKAGE_VERIFY_EXIT=\${VERIFY_EXIT}"
    if [ "\${VERIFY_EXIT}" -eq 0 ]; then
        echo "NFTBAN_PACKAGE_POSTINSTALL_VERIFIED=YES"
    else
        echo "NFTBAN_PACKAGE_POSTINSTALL_VERIFIED=NO"
    fi
    # --- end Item 2 --------------------------------------------------------------

    if [ \$INSTALLER_EXIT -eq 0 ] && ! grep -qx 'AUTHORITY=ABORT' /var/lib/nftban/state/install_state 2>/dev/null; then
        echo "[NFTBan] ========================================"
        echo "[NFTBan]  NFTBan v\${NFTBAN_VERSION} — COMMITTED"
        echo "[NFTBan] ========================================"
    elif [ \$INSTALLER_EXIT -eq 0 ]; then
        # v1.242 (owner 2026-12-29): beside another firewall or Fail2ban.
        echo "[NFTBan] ========================================"
        echo "[NFTBan]  NFTBan v\${NFTBAN_VERSION} — INSTALLED, NOT ACTIVE"
        echo "[NFTBan] ========================================"
    elif [ \$INSTALLER_EXIT -eq 1 ]; then
        echo "[NFTBan] ========================================"
        echo "[NFTBan]  NFTBan v\${NFTBAN_VERSION} — DEGRADED"
        echo "[NFTBan] ========================================"
        echo "[NFTBan] Some post-install checks failed."
        echo ""
        echo "[NFTBan] Run:"
        echo "[NFTBan]   nftban support"
        echo "[NFTBan] to generate a diagnostic bundle for review."
        echo ""
        echo "[NFTBan] To fix: /usr/lib/nftban/bin/nftban-installer --repair"
    elif [ \$INSTALLER_EXIT -eq 14 ]; then
        # v1.232.2 ExitAppliedUnverified — see the matching DEB postinst arm.
        # ⛔ NOT "COMMITTED" AND NOT "FAILED". The mutation landed; convergence was
        # never evaluated. Naming it as either of the two existing outcomes would
        # recreate, in shell, exactly the collapse this release removed from Go.
        echo "[NFTBan] ========================================"
        echo "[NFTBan]  NFTBan v\${NFTBAN_VERSION} — APPLIED (convergence not certified)"
        echo "[NFTBan] ========================================"
        echo "[NFTBan] Files installed and validated; this run did not verify that the"
        echo "[NFTBan] running firewall matches them."
        echo "[NFTBan] Recovery: follow the RECOVERY_CLASS line printed above by the installer."
    elif [ \$INSTALLER_EXIT -eq 3 ]; then
        # FAILED_AUTHORITY_ABORT: the installer has printed the message; it is not repeated
        # here. v1.242 (owner 2026-12-29): another firewall alone does not end here any more
        # (exit 0, inactive), only when that could not be recorded.
        :
    else
        echo "[NFTBan] ========================================"
        echo "[NFTBan]  NFTBan v\${NFTBAN_VERSION} — FAILED"
        echo "[NFTBan] ========================================"
        echo "[NFTBan] See log: /var/log/nftban/installer.log"
        # ⛔ v1.230.0 Gate 6R F2: THE RECOVERY INSTRUCTION IS NOT DUPLICATED HERE.
        # This branch sees only an EXIT CODE, and REBUILD_REFUSED_BUSY exits 2 exactly
        # like FAILED_REBUILD — so a hardcoded "--repair" here is printed blind. Measured
        # on lab3: --repair from REBUILD_REFUSED_BUSY resumes at SWITCH, skips the
        # boot-projection render, and ends DEGRADED instead of COMMITTED.
        # The Go installer already printed a state-accurate block declaring its
        # RECOVERY_CLASS; it is the single source of truth, the same rule this file
        # already applies to the FAILED_AUTHORITY_ABORT block above.
        #     AN INSTRUCTION CHOSEN WITHOUT THE STATE CANNOT BE STATE-CORRECT.
        echo "[NFTBan] Recovery: follow the RECOVERY_CLASS line, if the installer printed one above."
    fi

    # v1.235 (owner 2026-10-10): when the installer did not activate the firewall, say so in
    # words that cannot be read as success of the whole install. v1.242 (owner 2026-12-24): this
    # scriptlet then also fails, at its end.
    case "\$INSTALLER_EXIT" in
        0|1|14) ;;
        *)
            _nb_st=\$(sed -n 's/^INSTALL_STATE=//p' /var/lib/nftban/state/install_state 2>/dev/null | head -1)
            if [ "\$_nb_st" = "COMMITTED" ]; then
                # v1.241: the record of an earlier install (see packaging/deb/postinst).
                echo "[NFTBan] PACKAGE STEP FAILED — THIS INSTALL STEP DID NOT FINISH (installer exit \${INSTALLER_EXIT})."
                echo "[NFTBan] INSTALL_STATE=COMMITTED is the record of an earlier install, not of this one. The firewall"
                echo "[NFTBan] loaded before is not removed by this; check it: nftban status."
            else
                echo "[NFTBan] PACKAGE STEP FAILED — FIREWALL NOT ACTIVATED (INSTALL_STATE=\${_nb_st:-unknown}, installer exit \${INSTALLER_EXIT})."
                echo "[NFTBan] The files are installed, but NFTBan has no firewall authority on this host:"
                echo "[NFTBan] its daemon, timers and repairs change nothing until the recovery is run."
            fi
            ;;
    esac

    # v1.235 K2/K2-c (owner 2026-10-08): the installer refused because the master switch became
    # INVALID or unreadable after the pre-install check. The banner and the state file do not replace the exit
    # status: THIS scriptlet fails, here and not at its end: the later steps must not touch this host. rpm keeps the package installed and
    # reports the scriptlet failure; nothing is rolled back, nothing switch-dependent changed.
    if [ "\$INSTALLER_EXIT" -eq 2 ] && grep -qx 'INSTALL_STATE=FAILED_CONFIG_INVALID' /var/lib/nftban/state/install_state 2>/dev/null; then
        echo "[NFTBan] ERROR: NFTBan master switch NFTBAN_ENABLED is not usable (see the Reason above): this %%post FAILS." >&2
        echo "[NFTBan] Fix the setting, then run: /usr/lib/nftban/bin/nftban-installer --repair" >&2
        exit 1
    fi

    # --- v1.145 PR-A.1: upgrade-path SSH rate-limit migration ---
    # On upgrade the installer's rebuild path (switchop.Rebuild ->
    # \`nftban firewall rebuild\`) rebuilds from the v1.145 template
    # (/usr/lib/nftban/templates/nftables.conf.tpl) and atomically applies the
    # set-driven SSH brute-force rule (tcp dport @ssh_ports ct count) via
    # nft -f. This explicit reload is a defense-in-depth guarantee that an
    # existing v1.142-1.144 install — whose LIVE kernel still carries the OLD
    # literal \`tcp dport <port> ct count\` rule — is migrated to the set-driven
    # form with NO operator action required.
    #
    # Gated: runs ONLY on upgrade (\$1 -ge 2 above sets INSTALL_MODE=upgrade),
    # and ONLY when the installer COMMITTED (0) or DEGRADED (1). Skipped on
    # authority-abort (3) and hard-fail so it never overrides a deliberate
    # safe/handoff state. \`nftban firewall reload\` is atomic (nft -f — the
    # kernel never sees an empty/partial ruleset) and this call is NON-FATAL:
    # a reload failure is warned and the package upgrade continues.
    # v1.235 audit H3 (owner U1): a DISABLED host loads no NFTBan rules on upgrade. The shared
    # reader (service_control.sh nftban_is_enabled) answers on/off; anything else = the switch
    # could NOT be read: reload skipped and said so, never reported as "disabled".
    _nftban_switch=\$(bash -c '. /usr/lib/nftban/lib/service_control.sh >/dev/null 2>&1 || exit 0; _r=0; nftban_is_enabled || _r=\$?; case \$_r in 0) echo on ;; 2) case \$(nftban_master_switch_state) in unknown*) echo unknown ;; *) echo invalid ;; esac ;; *) echo off ;; esac' 2>/dev/null) || _nftban_switch=""
    if [ "\$INSTALL_MODE" = "upgrade" ] && [ -x /usr/sbin/nftban ] && [ "\$_nftban_switch" = "off" ]; then
        echo "[NFTBan] v1.235: NFTBan is disabled (stored choice or nftban=disabled): no firewall reload on upgrade."
    elif [ "\$INSTALL_MODE" = "upgrade" ] && [ -x /usr/sbin/nftban ] && [ "\$_nftban_switch" = "invalid" ]; then
        echo "[NFTBan] WARN: v1.235: NFTBAN_ENABLED is INVALID (set it to true or false): no firewall reload on upgrade; nothing switch-dependent was changed."
    elif [ "\$INSTALL_MODE" = "upgrade" ] && [ -x /usr/sbin/nftban ] && [ "\$_nftban_switch" = "unknown" ]; then
        echo "[NFTBan] WARN: v1.235: NFTBAN_ENABLED is UNKNOWN (services.conf present but unreadable; make it readable): no firewall reload on upgrade; nothing switch-dependent was changed."
    elif [ "\$INSTALL_MODE" = "upgrade" ] && [ -x /usr/sbin/nftban ] && [ "\$_nftban_switch" != "on" ]; then
        echo "[NFTBan] WARN: v1.235: the NFTBan master switch could not be read: no firewall reload on upgrade (check it, then run: nftban firewall reload)."
    elif [ "\$INSTALL_MODE" = "upgrade" ] && { [ "\${INSTALLER_EXIT:-0}" -le 1 ] || [ "\${INSTALLER_EXIT:-0}" -eq 14 ]; } && [ -x /usr/sbin/nftban ]; then
        # v1.237 (UX-UPDATE-OUTPUT-SHOWS-LEGACY-V1145-MIGRATION-LINES): the reload itself is unchanged.
        # The v1.145 progress/success lines printed on every upgrade are dropped; a failure still warns.
        # v1.241 BUG-UPGRADE-POST-RELOAD-FAILS-SILENTLY-OUTPUT-DISCARDED (diagnosability only):
        # same call, same outcome; stdout still discarded, stderr + rc go to the installer log.
        _nftban_rl_rc=0
        _nftban_rl_err=\$(/usr/sbin/nftban firewall reload --quiet 2>&1 >/dev/null) || _nftban_rl_rc=\$?
        {
            echo "[\$(date -u -Iseconds 2>/dev/null)] post-upgrade: nftban firewall reload --quiet rc=\${_nftban_rl_rc}"
            [ -n "\$_nftban_rl_err" ] && printf '%%s\\n' "\$_nftban_rl_err"
        } 2>/dev/null | dd of=/var/log/nftban/installer.log oflag=append,nofollow,nonblock conv=notrunc 2>/dev/null || true
        if [ "\$_nftban_rl_rc" -ne 0 ]; then
            echo "[NFTBan] WARN: firewall reload after upgrade did not complete (rc=\${_nftban_rl_rc}); previous ruleset retained — upgrade continues. Details: /var/log/nftban/installer.log"
            echo "[NFTBan] WARN: to apply it manually, run: nftban firewall reload"
        fi
    fi

    # --- v1.168 CLI-BUG-2: activate timeout-capable whitelist sets ---
    # v1.168 adds \`flags interval, timeout\` to whitelist_ipv4/ipv6 so
    # \`whitelist add --ttl\` can expire in-kernel. The installer's switchop.Rebuild
    # (-> \`nftban firewall rebuild\`) above re-renders the v1.168 template and
    # normally recreates the sets with the new flag on upgrade. This is a
    # conditional BACKSTOP: a pre-v1.168 live set is created with bare
    # \`flags interval\`, and GetOrCreateIntervalSet REUSES an existing set without
    # upgrading its flags — so if the installer rebuild was skipped/DEGRADED and
    # the live whitelist_ipv4 set still shows \`flags interval\`, recreate it with
    # an explicit, SSH-guarded full rebuild. Idempotent: a no-op once the flag is
    # present. NON-FATAL: a failed rebuild is warned and the upgrade continues.
    if [ "\$INSTALL_MODE" = "upgrade" ] && { [ "\${INSTALLER_EXIT:-0}" -le 1 ] || [ "\${INSTALLER_EXIT:-0}" -eq 14 ]; } && [ -x /usr/sbin/nftban ] && command -v nft >/dev/null 2>&1; then
        if nft list set ip nftban whitelist_ipv4 2>/dev/null | grep -qE 'flags[[:space:]]+interval[[:space:]]*\$'; then
            echo "[NFTBan] v1.168: whitelist sets lack the timeout flag; rebuilding to enable --ttl expiry..."
            # v1.228.5: rebuild now returns non-zero with the CAUSE on stderr (e.g.
            # the durable whitelist.d layer could not be projected). The previous
            # form discarded it, so this WARN told the operator nothing actionable.
            # Capture it and print a BOUNDED excerpt. Still NON-FATAL: the upgrade
            # continues regardless of the rebuild outcome.
            NFTBAN_V168_RC=0
            NFTBAN_V168_OUT=\$(/usr/sbin/nftban firewall rebuild 2>&1) || NFTBAN_V168_RC=\$?
            if [ "\$NFTBAN_V168_RC" -eq 0 ]; then
                echo "[NFTBan] v1.168: whitelist sets are now timeout-capable (flags interval, timeout)."
            else
                echo "[NFTBan] WARN: v1.168 rebuild did not complete (exit \$NFTBAN_V168_RC); run 'nftban firewall rebuild' to enable whitelist TTLs."
                if [ -n "\$NFTBAN_V168_OUT" ]; then
                    echo "\$NFTBAN_V168_OUT" | tail -n 5 | sed 's/^/[NFTBan] WARN:   rebuild: /' || :
                fi
            fi
        fi
    fi
else
    echo "[NFTBan ERROR] Installer binary not found: \$NFTBAN_INSTALLER"
    echo "[NFTBan ERROR] Package may be corrupt. Try reinstalling."
    echo "[NFTBan] Files have been installed but firewall is NOT active."
    INSTALLER_EXIT=127
    # --- v1.228.0 Item 2: no-installer path --------------------------------------
    # The boundary must answer on EVERY path. Left silent, a missing or
    # non-executable installer produces a transaction dnf reports as Complete!
    # carrying NO machine-readable result at all — indistinguishable from a
    # pre-Item-2 package. Absence is not a verdict, and this branch is precisely
    # the "files unpacked, firewall never came up" case the gate exists for.
    #
    # 127 is the shell's command-not-found convention. The installer never ran, so
    # there is no persisted state to interpret and no canonical state token to emit
    # here — only execution context, exactly as on the normal path.
    echo "NFTBAN_PACKAGE_INSTALLER_EXIT=127"
    echo "NFTBAN_PACKAGE_VERIFY_EXIT=127"
    echo "NFTBAN_PACKAGE_POSTINSTALL_VERIFIED=NO"
    # --- end Item 2 no-installer -------------------------------------------------
fi

# Final cache ownership fix (must be after installer runs)
PATH=/usr/sbin:/usr/bin:/sbin:/bin find /var/cache/nftban -type f -links 1 -execdir chown -h nftban:nftban -- {} + 2>/dev/null || true
PATH=/usr/sbin:/usr/bin:/sbin:/bin find /var/cache/nftban -type d -execdir chown -h nftban:nftban -- {} + 2>/dev/null || true

# v1.122 B-10a: quarantine RPM-generated config sidecars.
# RPM writes /etc/nftban/<path>.rpmnew when an operator-edited file marked
# %config(noreplace) is shipped with a newer default in a package upgrade.
# Active operator config is never touched. This sweep moves each *.rpmnew
# under /etc/nftban/ into /var/lib/nftban/state/rpmnew-archive/<UTC-ts>/
# preserving the relative path so operators can diff at leisure. Idempotent
# (no-op when nothing matches); non-fatal (never breaks install/upgrade).
_nftban_rpmnew_quarantine() (
    ts=\$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null || echo unknown)
    arch="/var/lib/nftban/state/rpmnew-archive/\${ts}"
    count=0
    # shellcheck disable=SC2044
    for sidecar in \$(find /etc/nftban -type f -name '*.rpmnew' 2>/dev/null); do
        if [ ! -f "\$sidecar" ]; then continue; fi
        rel="\${sidecar#/etc/nftban/}"
        reldir=\$(dirname -- "\$rel")
        dst="\${arch}/\${reldir}"
        if ! mkdir -p "\$dst" 2>/dev/null; then
            echo "[NFTBan] WARN: rpmnew-quarantine cannot create \$dst -- skipping \$sidecar"
            continue
        fi
        if mv -- "\$sidecar" "\${dst}/" 2>/dev/null; then
            echo "[NFTBan] Quarantined RPM config sidecar: \$sidecar -> \${dst}/"
            count=\$((count + 1))
        else
            echo "[NFTBan] WARN: rpmnew-quarantine cannot move \$sidecar"
        fi
    done
    if [ "\$count" -gt 0 ]; then
        echo "[NFTBan] B-10a: \$count RPM config sidecar(s) quarantined under \${arch}/"
        echo "[NFTBan] B-10a: review with: diff -u /etc/nftban/<path> \${arch}/<path>"
    fi
)
_nftban_rpmnew_quarantine || true

# (v1.222.0 DELTA-L1) Log-retention policy generation moved to STEP 0b — it now
# runs BEFORE the installer's validate phase so logretention_policy_ready gates
# the COMMITTED/DEGRADED verdict. See _nftban_generate_logretention above.

# D3 (UNINSTALL-PR2): seed operator state ONLY when absent.
# Runs on install AND upgrade; the -f guard makes upgrade a no-op, so an
# existing operator file is never overwritten and never renamed. Mirrors
# packaging/deb/postinst:_nftban_seed_operator_manual and the CLI's own
# _nftban_whitelist_manual_ensure_header (cmd_whitelist.sh) — all three are
# create-if-absent; drift between them is guarded by
# operator_config_not_package_owned_v1229_test.sh.
for _seed_pair in \\
    "whitelist.d/99-manual.conf" \\
    "blacklist.d/99-manual.conf" ; do
    _seed_dst="/etc/nftban/\${_seed_pair}"
    _seed_src="/usr/share/nftban/templates/\${_seed_pair}"
    if [ ! -e "\$_seed_dst" ] && [ -f "\$_seed_src" ]; then
        mkdir -p "\$(dirname "\$_seed_dst")" 2>/dev/null || true
        cp -p "\$_seed_src" "\$_seed_dst" 2>/dev/null || true
        chmod 0640 "\$_seed_dst" 2>/dev/null || true
        chown root:nftban "\$_seed_dst" 2>/dev/null || true
    fi
done

# v1.238 BUG-CONNECTOR-CONFIG-UNREADABLE-BY-EXPORTER: same repair as the DEB postinst - connector
# files left root:root by pre-v1.238 nftban connector add become root:nftban 0640 (readable by the
# exporter, User=nftban). Regular non-symlink root:root files only; never fails this scriptlet.
for _cf in /etc/nftban/connectors/*.conf; do
    [ -f "\$_cf" ] && [ ! -L "\$_cf" ] || continue
    [ "\$(stat -c '%%U:%%G' "\$_cf" 2>/dev/null)" = "root:root" ] || continue
    chgrp nftban "\$_cf" 2>/dev/null && chmod 0640 "\$_cf" 2>/dev/null || true
done
unset _cf

# v1.234.0 BotScan patterns: restore/seed custom.patterns and migrate pre-v1.234 edited
# rule files ONCE (rpm renamed a locally edited former config-noreplace file to *.rpmsave
# when this package stopped owning it). Twin of packaging/deb/postinst. Never fails.
# On an upgrade this pass can run before rpm erases the old files; the posttrans
# scriptlet below repeats it after the erase.
if [ -f /usr/lib/nftban/core/nftban_botscan.sh ]; then
    NFTBAN_LIB_DIR=/usr/lib/nftban bash -c 'source /usr/lib/nftban/core/nftban_botscan.sh >/dev/null 2>&1 && nftban_botscan_migrate_legacy_patterns' 2>/dev/null || true
fi

# v1.241 D23 (owner decision B): a vmagent sending to PRO without a recorded consent is paused
# (config moved aside, then stopped + disabled); any other vmagent is left alone. Resume:
# nftban metrics enable --pro. Twin of the DEB postinst block. Idempotent. Never fails.
if [ -r /usr/lib/nftban/lib/nftban_pro.sh ]; then
    _nftban_vmp_out=\$(NFTBAN_LIB_DIR=/usr/lib/nftban bash -c '. /usr/lib/nftban/lib/nftban_pro.sh >/dev/null 2>&1 && nftban_pro_upgrade_pause_vmagent' 2>&1) || true
    [ -n "\$_nftban_vmp_out" ] && echo "[NFTBan WARN] \$_nftban_vmp_out"
    unset _nftban_vmp_out
fi

# v1.240 (P12-E01, owner 2026-12-06): displaced package-manager config (twin of the DEB
# postinst block). Blacklist entries missing from the active blacklist are re-banned through
# \`nftban ban\` (refusals logged, never forced); other copies are archived to
# /var/lib/nftban/backups/displaced; displaced whitelist entries are reported for review only.
# The posttrans scriptlet repeats it after rpm erases the old package
# (an .rpmsave written by that erase appears only then). Idempotent. Never fails the scriptlet.
if [ -r /usr/lib/nftban/lib/displaced_config.sh ]; then
    _nftban_dsp_out=\$(NFTBAN_LIB_DIR=/usr/lib/nftban bash -c '. /usr/lib/nftban/lib/displaced_config.sh && nftban_displaced_config_check heal' 2>&1) || true
    # POSIX (no here-string): RPM scriptlets run under /bin/sh.
    if [ -n "\$_nftban_dsp_out" ]; then
        printf '%s\n' "\$_nftban_dsp_out" | while IFS= read -r _nftban_dsp_line; do
            case "\$_nftban_dsp_line" in
                WARNING:*|REFUSED*|FAILED*|KEPT*|*"needs review"*) echo "[NFTBan WARN] \$_nftban_dsp_line" ;;
                *) echo "[NFTBan] \$_nftban_dsp_line" ;;
            esac
        done
    fi
    unset _nftban_dsp_out _nftban_dsp_line
fi

# v1.242 (PACKAGE_TRANSACTION_SUCCEEDS_WHILE_INSTALLER_TERMINAL_FAILURE, owner 2026-12-24): the
# package reports the failure of its installer (twin of packaging/deb/postinst). 0 COMMITTED,
# 1 DEGRADED and 14 APPLIED_UNVERIFIED are results of a finished installer run; every other
# result (127 = no installer binary) ends this scriptlet with 1, after all steps above ran as
# before. rpm then reports the scriptlet failure and keeps the package installed; rpm and dnf can
# still return 0 themselves, so the printed text and the NFTBAN_PACKAGE_* lines carry the result.
case "\$INSTALLER_EXIT" in
    0|1|14)
        # v1.242 (owner 2026-12-29): the last word of an installation beside another firewall.
        if grep -qx 'AUTHORITY=ABORT' /var/lib/nftban/state/install_state 2>/dev/null; then
            echo "[NFTBan WARN] NFTBan is installed, but NOT ACTIVE. What to do: nftban health conflicts"
        fi
        exit 0 ;;
esac
_pr_class=\$(sed -n 's/^RECOVERY_CLASS=//p' /var/lib/nftban/state/install_state 2>/dev/null | head -1)
echo "[NFTBan ERROR] PACKAGE STEP FAILED: the NFTBan installer ended with exit \$INSTALLER_EXIT."
if [ "\$INSTALLER_EXIT" -eq 127 ]; then
%if 0%{?suse_version}
    echo "[NFTBan ERROR] To recover, install the package again: zypper install --allow-unsigned-rpm --force <the nftban .rpm file>"
%else
    echo "[NFTBan ERROR] To recover, install the package again: dnf reinstall <the nftban .rpm file>"
%endif
elif [ "\$INSTALLER_EXIT" -eq 75 ]; then
    echo "[NFTBan ERROR] To recover, wait until no other NFTBan installer is running, then:"
    echo "[NFTBan ERROR]   /usr/lib/nftban/bin/nftban-installer --repair"
elif [ "\$_pr_class" = "REPAIR" ]; then
    echo "[NFTBan ERROR] To recover, remove the cause named above, then:"
    echo "[NFTBan ERROR]   /usr/lib/nftban/bin/nftban-installer --repair"
else
    echo "[NFTBan ERROR] To recover, remove the cause named above, then install the package again:"
%if 0%{?suse_version}
    echo "[NFTBan ERROR]   zypper install --allow-unsigned-rpm --force <the nftban .rpm file>"
%else
    echo "[NFTBan ERROR]   dnf reinstall <the nftban .rpm file>"
%endif
fi
exit 1

%preun
# Remove NFTBan-owned immutable flags before a COMPLETE uninstall only.
# v1.234 (BUG-RPM-UPGRADE-OLD-PREUN-STRIPS-OWNED-FLAGS): on upgrade/reinstall
# RPM runs the OLD package's preun scriptlet AFTER the NEW package's post scriptlet, so an
# unconditional strip here undid the +i that the new installer had just set
# (measured on el9-clean: installer.log "set immutable", lsattr shows none).
# PR #1439: and only flags whose ownership is PROVEN (inlined library); an
# administrator flag is left in place.
if [ "\$1" -eq 0 ]; then
${rpm_immut_lib}
    nftban_immut_unlock_owned | sed 's/^/[NFTBan] immutable flag /'
fi
# MFST-C3: systemd stop/disable/mask cleanup is generated from
#   install/packaging/systemd/nftban-systemd-install.list (active units)
#   build/deprecated-units.yaml                            (deprecated units)
# via build/generate-systemd-maintainer-scripts.sh. The mask_if_exists()
# helper inside the snippet only modifies /etc/systemd/system/\$unit when its
# existing symlink targets /dev/null (operator-created custom aliases preserved).
# Cleanup runs only on complete uninstall (\$1 -eq 0), not on upgrade.
if [ \$1 -eq 0 ]; then
${rpm_preun_body}
fi


%posttrans
# v1.234 (PR #1439): post-transaction restore of PROVEN NFTBan-owned +i.
# On an upgrade FROM v1.233.x or earlier the OLD package's preun strips +i on
# nftban.conf / nft_schema.sh after this package's installer set it. Restore only
# when the record shows NFTBan set the flag in THIS transaction (written after this
# package's pretrans marker) on the same inode. Then re-lock flags this package's
# scriptlets removed if nothing changed the file since.
${rpm_immut_lib}
_nftban_txn_m=\$(cat /run/nftban-rpm-txn-start 2>/dev/null || true)
if [ -n "\$_nftban_txn_m" ]; then
    nftban_immut_txn_restore "\$_nftban_txn_m" | sed 's/^/[NFTBan] immutable flag /'
fi
nftban_immut_relock_owned | sed 's/^/[NFTBan] immutable flag /'
rm -f /run/nftban-rpm-txn-start 2>/dev/null || true

# v1.234.0 BotScan patterns, second pass. On an rpm UPGRADE the new package's post
# scriptlet runs BEFORE the old package's files are erased: an operator-edited
# custom.patterns still exists then (restore skipped), and only afterwards does rpm
# rename it to custom.patterns.rpmsave, after which nothing ran. Measured on lab4,
# 1.233.1 -> 1.233.91 el9: custom.patterns lost (left as .rpmsave, MY_LOCAL not loaded).
# This runs after the erase and repeats the same idempotent migration (restore when
# absent, never overwrite override.local, each legacy file renamed once). Never fails.
if [ -f /usr/lib/nftban/core/nftban_botscan.sh ]; then
    NFTBAN_LIB_DIR=/usr/lib/nftban bash -c 'source /usr/lib/nftban/core/nftban_botscan.sh >/dev/null 2>&1 && nftban_botscan_migrate_legacy_patterns' 2>/dev/null || true
fi

# v1.240 (P12-E01, owner 2026-12-06): displaced package-manager config (twin of the DEB
# postinst block). Blacklist entries missing from the active blacklist are re-banned through
# \`nftban ban\` (refusals logged, never forced); other copies are archived to
# /var/lib/nftban/backups/displaced; displaced whitelist entries are reported for review only.
# Second pass, after rpm erased the old package (its .rpmsave files exist now). Idempotent. Never fails the scriptlet.
if [ -r /usr/lib/nftban/lib/displaced_config.sh ]; then
    _nftban_dsp_out=\$(NFTBAN_LIB_DIR=/usr/lib/nftban bash -c '. /usr/lib/nftban/lib/displaced_config.sh && nftban_displaced_config_check heal' 2>&1) || true
    # POSIX (no here-string): RPM scriptlets run under /bin/sh.
    if [ -n "\$_nftban_dsp_out" ]; then
        printf '%s\n' "\$_nftban_dsp_out" | while IFS= read -r _nftban_dsp_line; do
            case "\$_nftban_dsp_line" in
                WARNING:*|REFUSED*|FAILED*|KEPT*|*"needs review"*) echo "[NFTBan WARN] \$_nftban_dsp_line" ;;
                *) echo "[NFTBan] \$_nftban_dsp_line" ;;
            esac
        done
    fi
    unset _nftban_dsp_out _nftban_dsp_line
fi
exit 0

%postun
# >>> NFTBAN_RELEASE_TABLES_BEGIN >>>
# v1.238 (owner 2026-11-24, audit KERNEL_WRITER_AUDIT_d016f838 V2): flush and delete the
# nftban ip/ip6 tables under the CANONICAL write boundary /run/nftban-writers/nft_writers.lock
# (root only; fhs-spec, tmpfiles). The pre-v1.238 lines locked /run/nftban/nft_writers.lock,
# a file no other writer uses (the boundary moved in v1.236), and RPM postun had already
# removed /run/nftban. Same protocol as nft_writers.sh nftban_writers_acquire: publish the
# intent, wait at most 60 s for LOCK_EX. nft_writers.lock is not under the one-release
# legacy-path rule (that covers nft_operations / session_whitelist / maintenance locks).
# BUSY = NOT REMOVED (owner 2026-11-24): no table is touched without the lock, the existing
# nftban rules stay active, and the WARN gives a retry that holds the same lock for the whole
# intervention. REPORT, DO NOT ABORT, as in _nftban_uninstall_synproxy_raw: the package
# removal itself does not fail on it.
# INTENT: removed only on success and only while it still holds exactly what this scriptlet
# wrote; never on the busy path (it may belong to another writer by then).
# Byte-identical copies: packaging/deb/postrm, packaging/build_nftban.sh (RPM postun) -
# drift-checked by cli/lib/nftban/tests/uninstall_release_tables_lock_v1238_test.sh.
_nftban_release_tables() {
    command -v nft >/dev/null 2>&1 || return 0
    _nrt_dir=/run/nftban-writers
    # nftban:held - operator text, runs every nft step under the same flock
    _nrt_retry="flock -w 60 \$_nrt_dir/nft_writers.lock sh -c 'nft delete table ip nftban; nft delete table ip6 nftban'"
    [ -d "\$_nrt_dir" ] || mkdir -m 0700 "\$_nrt_dir" 2>/dev/null || true
    if ! command -v flock >/dev/null 2>&1 || ! { exec 9>>"\$_nrt_dir/nft_writers.lock"; } 2>/dev/null; then
        echo "nftban: WARN: cannot use \$_nrt_dir/nft_writers.lock - nftban tables NOT removed; the existing nftban rules stay active." >&2
        return 0
    fi
    _nrt_intent="pid=\$\$ boot=\$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
    echo "\$_nrt_intent" > "\$_nrt_dir/nft_writers.intent" 2>/dev/null || true
    if ! flock -w 60 9; then
        exec 9>&-
        echo "nftban: WARN: the nft write boundary (\$_nrt_dir/nft_writers.lock) stayed busy for 60s - nftban tables NOT removed; the existing nftban rules stay active. To remove them later, as root, holding the same lock for the whole step: \$_nrt_retry" >&2
        return 0
    fi
    # Literal per family (not a loop variable) so scripts/ci/check-uninstall-firewall-safety.sh
    # sees every flush paired with its delete.
    nft flush table ip nftban 2>/dev/null || true  # nftban:held
    nft delete table ip nftban 2>/dev/null || true  # nftban:held
    nft flush table ip6 nftban 2>/dev/null || true  # nftban:held
    nft delete table ip6 nftban 2>/dev/null || true  # nftban:held
    if [ "\$(cat "\$_nrt_dir/nft_writers.intent" 2>/dev/null)" = "\$_nrt_intent" ]; then
        rm -f "\$_nrt_dir/nft_writers.intent" 2>/dev/null || true
    fi
    exec 9>&-
    return 0
}
# <<< NFTBAN_RELEASE_TABLES_END <<<

# >>> NFTBAN_SYNPROXY_RAW_CLEANUP_BEGIN >>>
# v1.233.1 BUG-UNINSTALL-DOES-NOT-REMOVE-SYNPROXY-RAW-NOTRACK-RULES.
# NFTBan's SYNPROXY notrack rules live in the FOREIGN tables ip/ip6 raw, chain
# prerouting, outside the nftban tables that uninstall deletes. Until v1.233.0
# they disappeared at uninstall only as a side effect of the daemon Stop()
# re-running the DDoS reconcile; Stop() no longer does that (Stop != Disable).
# SCOPE: delete ONLY rules in <family> raw prerouting whose comment carries the
# NFTBan marker "SYNPROXY: - the comment scope of _nft_cleanup_synproxy_raw
# (cli/lib/nftban/lib/nft_fragment.sh) - by handle, after a successful listing.
# The raw tables, their chains and every other rule are never touched.
# SELF-CONTAINED: DEB postrm and RPM postun run after the payload is gone, so nothing
# here may source a product library. Needs only nft and awk.
# REPORT, DO NOT ABORT: when the kernel cannot be observed (nft missing, listing
# refused) or a delete fails, a WARN naming the residue goes to stderr and the
# function still returns 0 - the package removal itself must not fail on it.
# Byte-identical copies: packaging/deb/postrm, packaging/build_nftban.sh
# (RPM postun), uninstall.sh - drift-checked by
# cli/lib/nftban/tests/uninstall_synproxy_raw_cleanup_v1233_1_test.sh.
_nftban_uninstall_synproxy_raw() {
    _nsr_handles_prog='
        \$1 == "chain" && \$2 == "prerouting" { inchain = 1; next }
        inchain && \$1 == "}" { inchain = 0; next }
        inchain && tolower(\$0) ~ /comment.*"synproxy:/ && NF >= 3 && \$(NF-2) == "#" && \$(NF-1) == "handle" && \$NF ~ /^[0-9]+\$/ { print \$NF }'
    if ! command -v nft >/dev/null 2>&1; then
        echo "nftban: WARN: SYNPROXY raw notrack cleanup NOT_OBSERVED: nft not found - check with: nft -a list chain ip raw prerouting; nft -a list chain ip6 raw prerouting" >&2
        return 0
    fi
    if ! _nsr_tables=\$(nft list tables 2>&1); then
        echo "nftban: WARN: SYNPROXY raw notrack cleanup NOT_OBSERVED: nft list tables failed: \$_nsr_tables" >&2
        return 0
    fi
    for _nsr_fam in ip ip6; do
        _nsr_present=\$(awk -v want="table \$_nsr_fam raw" '\$0 == want { found = 1 } END { print found + 0 }' <<_NFTBAN_NSR_
\$_nsr_tables
_NFTBAN_NSR_
)
        [ "\$_nsr_present" = 1 ] || continue
        if ! _nsr_list=\$(nft -a list table "\$_nsr_fam" raw 2>&1); then
            echo "nftban: WARN: SYNPROXY raw notrack cleanup NOT_OBSERVED (\$_nsr_fam raw): \$_nsr_list" >&2
            continue
        fi
        _nsr_handles=\$(awk "\$_nsr_handles_prog" <<_NFTBAN_NSR_
\$_nsr_list
_NFTBAN_NSR_
)
        [ -n "\$_nsr_handles" ] || continue
        _nsr_removed=0
        _nsr_failed=0
        for _nsr_h in \$_nsr_handles; do
            # nftban:outside-boundary — the foreign ip/ip6 raw table is never part of a replacement.
            if _nsr_err=\$(nft delete rule "\$_nsr_fam" raw prerouting handle "\$_nsr_h" 2>&1); then
                _nsr_removed=\$((_nsr_removed + 1))
            else
                _nsr_failed=\$((_nsr_failed + 1))
                echo "nftban: WARN: could not delete NFTBan SYNPROXY rule (\$_nsr_fam raw prerouting handle \$_nsr_h): \$_nsr_err" >&2
            fi
        done
        if ! _nsr_list=\$(nft -a list table "\$_nsr_fam" raw 2>&1); then
            echo "nftban: WARN: SYNPROXY raw notrack cleanup (\$_nsr_fam): removed=\$_nsr_removed failed=\$_nsr_failed remaining=NOT_OBSERVED: \$_nsr_list" >&2
            continue
        fi
        _nsr_rest=\$(awk "\$_nsr_handles_prog" <<_NFTBAN_NSR_
\$_nsr_list
_NFTBAN_NSR_
)
        _nsr_left=0
        for _nsr_h in \$_nsr_rest; do
            _nsr_left=\$((_nsr_left + 1))
        done
        if [ "\$_nsr_left" -eq 0 ] && [ "\$_nsr_failed" -eq 0 ]; then
            echo "nftban: removed \$_nsr_removed NFTBan SYNPROXY notrack rule(s) from \$_nsr_fam raw prerouting; other raw rules left untouched."
        else
            echo "nftban: WARN: SYNPROXY raw notrack cleanup (\$_nsr_fam): removed=\$_nsr_removed failed=\$_nsr_failed remaining=\$_nsr_left - remove manually: nft -a list chain \$_nsr_fam raw prerouting" >&2
        fi
    done
    return 0
}
# <<< NFTBAN_SYNPROXY_RAW_CLEANUP_END <<<

# >>> NFTBAN_INSTALL_STATE_RETIRE_BEGIN >>>
# v1.235 BUG-INSTALL-STATE-SAYS-COMMITTED-AFTER-PACKAGE-REMOVE (K1).
# Package removal used to leave /var/lib/nftban/state/install_state untouched, so a
# removed host still claimed INSTALL_STATE=COMMITTED (or whatever the last install
# wrote) with no package behind it. On a COMPLETE removal only (DEB postrm remove,
# RPM postun \$1 -eq 0) the file is moved aside, not deleted: the forensic record of
# the last install survives as install_state.removed-<UTC>, and nothing claims a
# current install any more. A later install starts from no state, exactly like a
# fresh host. Purge (DEB) removes /var/lib/nftban as before.
# SELF-CONTAINED: runs after the payload is gone, sources nothing. REPORT, DO NOT
# ABORT: a failed move is reported on stderr and the removal still succeeds.
# Byte-identical copies: packaging/deb/postrm, RPM postun scriptlet of the generated spec
# (rendered from packaging/build_nftban.sh) - drift-checked by
# cli/lib/nftban/tests/remove_retires_install_state_v1235_test.sh.
_nftban_retire_install_state() {
    _nis_dir="\${NFTBAN_INSTALL_STATE_DIR:-/var/lib/nftban/state}"
    _nis_f="\$_nis_dir/install_state"
    [ -f "\$_nis_f" ] || return 0
    _nis_ts=\$(date -u -Iseconds 2>/dev/null) || _nis_ts=unknown
    _nis_to="\$_nis_dir/install_state.removed-\$_nis_ts"
    if mv -f "\$_nis_f" "\$_nis_to" 2>/dev/null; then
        echo "nftban: install state retired (package removed): \$_nis_to"
    else
        echo "nftban: WARN: could not retire \$_nis_f - it still records the last install state" >&2
    fi
    return 0
}
# <<< NFTBAN_INSTALL_STATE_RETIRE_END <<<

# NOTE: %%systemd_postun_with_restart macros removed due to el10 compatibility issues
# Using explicit systemctl commands instead (same functionality)
if [ \$1 -ge 1 ]; then
    # Upgrade: restart services that were running
    systemctl try-restart nftband.service 2>/dev/null || true
fi

# =============================================================================
# Complete removal (\$1 -eq 0) — FULL CLEANUP
# Must match DEB postrm purge section
# v1.38.0: Added config backup, proper nft cleanup sequence, sysctl removal
# =============================================================================
if [ \$1 -eq 0 ]; then
    echo "[NFTBan] Complete removal — cleaning up all artifacts..."

    # v1.147-A: remove the nftban SELinux policy module on final erase
    # (guarded, idempotent, no-op on SELinux Disabled/absent).
    if command -v semodule >/dev/null 2>&1 && selinuxenabled 2>/dev/null; then
        semodule -r nftban 2>/dev/null || true
    fi

    # STEP 1: D1 (UNINSTALL-PR2) — configuration is PRESERVED IN PLACE, not copied.
    #
    # This step used to copy -a /etc/nftban into /var/tmp/nftban-config-backup-*
    # because STEP 6 was about to delete it. STEP 6 no longer does, so the copy
    # is redundant — and it was actively harmful: mkdir -p applied no mode, so
    # the directory landed world-readable under the default umask while
    # /etc/nftban/conf.d carries mail credentials and every whitelisted and
    # banned address. Removing the destruction removes the reason for the copy.

    # STEP 2: Remove runtime directories
    rm -rf /run/nftban /run/nftban-ui 2>/dev/null || true

    # STEP 2b: v1.222.1 HEALTH-OOM Lane 2 — BACKSTOP cleanup of the NFTBan-generated
    # health-resource systemd drop-in. Generated state (NOT payload); primary owner
    # is the Go installer (runUninstallApply). This backstop covers full-erase cases
    # where that path did not run. Path-only — NO RAM/tier/policy calculation here.
    # Cleans ONLY the NFTBan-owned file; administrator sibling drop-ins are preserved.
    _nftban_hr_dropin=/etc/systemd/system/nftban-health.service.d/20-nftban-resource-profile.conf
    if [ -f "\$_nftban_hr_dropin" ]; then
        rm -f "\$_nftban_hr_dropin" 2>/dev/null || true
        rmdir /etc/systemd/system/nftban-health.service.d 2>/dev/null || true
        systemctl daemon-reload 2>/dev/null || true
    fi

    # STEP 3: Remove NFTBan include from nftables.conf BEFORE table deletion
    # v1.146 Phase-D fenced remover — drift-checked twin of
    # packaging/deb/postrm:_nftban_strip_conf_include and Go
    # render.stripNftbanInclude. The marker strings below MUST match
    # render.IncludeBeginMarker/IncludeEndMarker byte-for-byte (enforced by
    # cli_nftables_include_idempotency_v146_test.sh). Replaces the pre-v1.146
    # loose, case-sensitive \`sed -i '/nftban/d'\` that orphaned the capitalised
    # legacy comment.
    _nftban_strip_conf_include() {
        _f="\$1"
        [ -f "\$_f" ] || return 0
        _tmp="\${_f}.nftban-strip.\$\$"
        awk '
            \$0 == "# >>> nftban firewall include (managed; do not edit between markers) >>>" { infence=1; next }
            \$0 == "# <<< nftban firewall include (managed) <<<" { infence=0; next }
            infence { next }
            \$0 == "# NFTBan firewall configuration" { next }
            index(\$0, "\"/etc/nftban/nftables.conf\"") > 0 { next }
            { print }
        ' "\$_f" > "\$_tmp" 2>/dev/null || { rm -f "\$_tmp" 2>/dev/null || true; return 0; }
        if [ -s "\$_tmp" ] || [ ! -s "\$_f" ]; then
            cat "\$_tmp" > "\$_f" 2>/dev/null || true
        elif [ "\$_f" = /etc/nftables/rules/main.nft ]; then
            # openSUSE: the installer CREATED this file holding only the fenced include
            # (the distro ships none). Nothing else is left in it, so remove it; keeping
            # the include made nftables.service fail ("File not found") after removal.
            rm -f "\$_f" 2>/dev/null || true
        fi
        rm -f "\$_tmp" 2>/dev/null || true
    }
    for nft_conf in /etc/sysconfig/nftables.conf /etc/nftables.conf /etc/nftables/rules/main.nft; do
        _nftban_strip_conf_include "\$nft_conf"
    done

    # STEP 4: Flush and delete nftables tables (CRITICAL — rules persist otherwise)
    if command -v nft >/dev/null 2>&1; then
        # v1.238: the canonical write boundary (see _nftban_release_tables).
        _nftban_release_tables
    fi

    # STEP 4b: v1.233.1 NFTBan SYNPROXY notrack rules in the FOREIGN ip/ip6
    # raw tables (comment-scoped; tables/chains/operator rules untouched).
    # Defined at the top of this scriptlet; reports NOT_OBSERVED instead of
    # failing the erase. Not gated on nft (it may be gone by now).
    _nftban_uninstall_synproxy_raw

    # STEP 5: Remove auxiliary config files
    rm -f /etc/tmpfiles.d/nftban.conf 2>/dev/null || true
    rm -f /usr/lib/tmpfiles.d/nftban.conf 2>/dev/null || true
    rm -f /etc/sysctl.d/90-nftban.conf 2>/dev/null || true
    sysctl --system >/dev/null 2>&1 || true
    rm -f /etc/logrotate.d/nftban 2>/dev/null || true
    rm -f /etc/logrotate.d/nftban-suricata 2>/dev/null || true

    # Remove polkit rules and actions
    rm -f /etc/polkit-1/rules.d/*nftban*.rules 2>/dev/null || true
    rm -f /usr/share/polkit-1/rules.d/*nftban*.rules 2>/dev/null || true
    rm -f /usr/share/polkit-1/actions/com.nftban.* 2>/dev/null || true

    # Remove yq symlink (only if it points to our bundled binary)
    if [ -L /usr/bin/yq ] && readlink /usr/bin/yq | grep -q nftban; then
        rm -f /usr/bin/yq 2>/dev/null || true
    fi

    # STEP 6: D1 (UNINSTALL-PR2) — PRESERVE operator state on standard remove.
    #
    # RPM has no purge verb: dnf remove and rpm -e BOTH land here with
    # \$1 -eq 0, so this block was the standard-remove path and it destroyed
    # /etc/nftban, /var/lib/nftban and /var/log/nftban unconditionally. DEB has
    # always confined that destruction to the postrm purge branch, while the
    # remove branch preserved. RPM was the outlier; it now matches DEB.
    #
    #   RPM STANDARD REMOVE != PURGE
    #
    # PRESERVED (operator state / forensic record):
    #   /etc/nftban        config, whitelist.d, blacklist.d
    #   /var/lib/nftban    ban state, feeds
    #   /var/log/nftban    audit history — evidence outlives the package
    #
    # STILL REMOVED (neither operator state nor evidence):
    #   /var/cache/nftban  regenerable cache
    #   /usr/share/nftban  package payload + the D3 templates; rpm removes its
    #                      own files here, this only sweeps generated leftovers
    rm -rf /var/cache/nftban 2>/dev/null || true
    rm -rf /usr/share/nftban 2>/dev/null || true

    # STEP 6b: v1.235 K1 - /var/lib/nftban is preserved above, so its
    # install_state would keep claiming the last install (COMMITTED) with no
    # package behind it. Moved aside, not deleted; see the function at the top.
    _nftban_retire_install_state

    # D5 (UNINSTALL-PR2): state only what was observed.
    #
    # The removed line asserted other firewall rules "were NOT modified and may
    # still be active". Nothing here observes that. On EL9 the package manager's
    # own dependency cleanup removed the nftables tooling during this same
    # transaction, so the claim was not merely unverified — it was false, and it
    # read as reassurance at the exact moment the host lost enforcement.
    echo "[NFTBan] Removal finished."
    echo "[NFTBan] NFTBan-owned nftables tables and enforcement rules were deleted — NFTBan no longer protects this host."
    echo "[NFTBan] Review the resulting firewall state before exposing services:  sudo nft list ruleset"
    echo "[NFTBan] nftables tooling may have been removed by package-manager dependency cleanup."
    echo "[NFTBan] Configuration, state and logs were PRESERVED: /etc/nftban /var/lib/nftban /var/log/nftban"
    echo "[NFTBan] To restore NFTBan protection, reinstall/start NFTBan and validate the rebuilt firewall policy."
    echo "[NFTBan] User accounts/groups preserved (manual: userdel nftban; groupdel nftban)."
fi

%files
# MFST-C0a: directory ownership comes from generator (build/fhs-spec.yaml -> nftban-files.inc).
# Tmpfiles-managed runtime dirs (/var/lib, /var/log, /var/cache, /run) are created by
# /usr/lib/tmpfiles.d/nftban.conf at boot and intentionally NOT listed here (Option 4a).
%include %{_sourcedir}/nftban-files.inc
# Binary entry point (explicit attr; NOT a directory)
%attr(0750,root,nftban) /usr/sbin/nftban
# v1.165 PR-B: payload dir CONTENTS only (<dir>/*); the dir nodes themselves are
# %dir-owned by the generator manifest (%include nftban-files.inc) so listing the
# bare dir here too made strict rpm 4.16 (EL9/EL10) warn "File listed twice".
# Dotfiles under these dirs are stripped earlier in the build so /* is complete.
# v1.241 row 1286: bin/ is listed per file (no glob) so the two privileged binaries carry
# their fhs-spec owner/mode here too (a glob plus explicit lines would list them twice).
# %caps: rpm sets the capability itself, so rpm -V no longer reports P on nftban-core.
%attr(0750,root,nftban) %caps(cap_net_admin=ep) /usr/lib/nftban/bin/nftban-core
%attr(0750,root,nftban) /usr/lib/nftban/bin/nftband
/usr/lib/nftban/bin/nftban-botscan-matcher
/usr/lib/nftban/bin/nftban-validate
/usr/lib/nftban/bin/nftban-detect-ssh-ports
/usr/lib/nftban/bin/nftban-installer
/usr/lib/nftban/bin/yq
/usr/lib/nftban/sbin/*
/usr/lib/nftban/VERSION
/usr/lib/nftban/VERSION_DATE
/usr/lib/nftban/BUILD_TARGET
/usr/lib/nftban/cli/*
/usr/lib/nftban/core/*
/usr/lib/nftban/lib/*
/usr/lib/nftban/cron/*
/usr/lib/nftban/helpers/*
/usr/lib/nftban/setup/*
/usr/lib/nftban/exporters/*
/usr/lib/nftban/tests/*
/usr/lib/nftban/data/*
/usr/lib/nftban/health/*
/usr/lib/nftban/*.sh
%doc /usr/lib/nftban/README.md
# MPL-2.0 license text -> /usr/share/licenses/%{name}-%{version}/LICENSE (from unpacked source root)
%license LICENSE
# v1.50.0: template with placeholders (always replaced on upgrade, NOT %config)
/usr/lib/nftban/templates/nftables.conf.tpl
# Main config files
%attr(640,root,nftban) %config(noreplace) /etc/nftban/nftban.conf
# GENERATED runtime artifact, not operator-owned config — see the DEB
# conffiles block for the measured rationale. %config(noreplace) made RPM
# promise a preservation the runtime does not honour.
%attr(640,root,nftban) /etc/nftban/nftables.conf
# /etc/logrotate.d/nftban is GENERATED DERIVED STATE (v1.222.0 Z2/Z3), NOT a
# packaged file and NOT operator config. It is declared %ghost: RPM owns the path
# (so uninstall removes it) but ships no content and records no digest, so
# \`rpm -V\` NEVER reports it — no verification noise. It is created post-install by
# \`logretention generate\` (or, on generation failure, copied verbatim from the
# shipped template as a fail-safe). Operators override retention via
# conf.d/logs.conf; edits to this file are lost on the next regeneration.
%ghost %attr(0644,root,root) /etc/logrotate.d/nftban
%config(noreplace) /etc/sysctl.d/90-nftban.conf
%config(noreplace) /etc/needrestart/conf.d/nftban.conf
/usr/lib/tmpfiles.d/nftban.conf
# Systemd unit globs (Layer 1 — MFST-C1 will replace these with nftban-systemd-install.inc)
/usr/lib/systemd/system/*.service
/usr/lib/systemd/system/*.socket
/usr/lib/systemd/system/*.timer
# v1.241: nftban-rebuild-recovery.path (the marker-triggered recovery)
/usr/lib/systemd/system/*.path
# Polkit rules
/etc/polkit-1/rules.d/10-nftban-systemd.rules
/etc/polkit-1/rules.d/20-nftban-auditor.rules
# Shared data
/usr/share/nftban/specs/structure_default.json
# v1.166 PR-C: template subdir CONTENTS only (<dir>/*); the dir nodes are
# %dir-owned by the generator manifest (%include nftban-files.inc). Listing the
# bare /usr/share/nftban/templates dir here too made strict rpm 4.16 (EL9/EL10)
# warn "File listed twice". email/ + partials/ now have generator %dir too (so
# their staged .html are no longer orphaned). zabbix/ stays an empty generator-
# owned %dir (no source content -> no /* line). Dotfiles are stripped in the
# install section above so /* is complete.
/usr/share/nftban/templates/mail/*
/usr/share/nftban/templates/reports/*
/usr/share/nftban/templates/email/*
/usr/share/nftban/templates/partials/*
/usr/share/nftban/selinux
/usr/share/bash-completion/completions/nftban
%attr(644,root,nftban) %config(noreplace) /etc/nftban/commands.registry.yml
/usr/lib/nftban/scripts/generate-help.sh
/usr/lib/nftban/scripts/generate-wiki-operator.sh
/usr/lib/nftban/scripts/generate-wiki-auditor.sh
/usr/lib/nftban/scripts/nftban-soak-check.sh
# Config file payloads (%config(noreplace) for operator-edited; dirs come from %include)
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/*.conf
%attr(640,root,nftban) /etc/nftban/conf.d/*.conf.default
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/ddos/*.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/login/*.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/portscan/*.conf
# trusted-flows.conf.example is a documentation template (not operator config):
# ship it plain so upgrades refresh it. The live trusted-flows.conf is opt-in and
# is NOT shipped (operator copies + edits the example to activate).
%attr(640,root,nftban) /etc/nftban/conf.d/portscan/*.conf.example
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/suricata/interfaces.conf
# P12-E06 (v1.240): *.conf like every sibling line, never a bare /* glob. A bare glob
# would package-own conf.d/rbl/main.conf.local (operator override) the moment the
# install-section purge of *.conf.local stopped running first. Same shipped set:
# custom, main, rbls, registry, watchlist.
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/rbl/*.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/tunnel/main.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/panels/directadmin/*.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/panels/cpanel/*.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/panels/cwp/*.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/panels/cyberpanel/*.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/panels/interworx/*.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/panels/vesta/*.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/panels/generic/*.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/panels/plesk/*.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/botscan/*.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/botguard/main.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/botguard/allowed_crawlers.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/botguard/denied_crawlers.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/botguard/profiles/*.yaml
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/geoban/main.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/conf.d/geoip/main.conf
# v1.234.0: no file under /etc/nftban/patterns.d/botscan is package-owned (operator
# surface); the shipped rules are /usr/lib/nftban/data/botscan_*.patterns (data/*).
/usr/share/nftban/templates/patterns.d/botscan/custom.patterns
# v1.235 audit K19: operator-editable like every other /etc/nftban *.conf (DEB: conffile); an RPM
# upgrade must not overwrite edits.
%attr(644,root,nftban) %config(noreplace) /etc/nftban/distros/*.conf
%attr(640,root,nftban) %config(noreplace) /etc/nftban/suricata/profiles/*.yaml
%config(noreplace) %attr(664,root,nftban) /etc/nftban/suricata/config/profile.conf
# D3 (UNINSTALL-PR2): NOT %config — the package must not own operator state.
# Shipped as templates; the post scriptlet seeds /etc/nftban/*list.d/99-manual.conf
# only when absent. No %ghost either: rpm removes %ghost paths on erase.
/usr/share/nftban/templates/whitelist.d/99-manual.conf
/usr/share/nftban/templates/blacklist.d/99-manual.conf
/etc/nftban/templates/nftban.logrotate
/etc/nftban/templates/nftban-suricata.logrotate

%changelog
* Tue Mar 24 2026 NFTBan Team <noreply@nftban.com> - 1.39.0-1
- v1.39.0 Bug Fixes + UX Hardening + Security Quick Wins
- CIDR ban/unban routing fix, emulate blacklist_manual coverage
- Install auto-takeover on panel servers
- health --strict, --no-banner, deprecated subcommand removal
- Security: GeoIP temp dir, Grafana password, panel cleanup trap

* Mon Dec 09 2024 NFTBan Team <noreply@nftban.com> - 1.0.0-1
- NFTBan v1.0.0 release
- SAFE INSTALL FLOW: Auto-whitelist before enabling firewall
- FHS compliant directory structure
- 2-group security model (nftban, nftban-auditor)
- Polkit policies for service management
- Built-in login monitor (no fail2ban dependency)

* Thu Nov 28 2024 NFTBan Team <noreply@nftban.com> - 0.7.3-1
- NFT Schema v0.7.3 dual-table architecture
- Fixed rule order (blacklist before established)
- Added helper chains (ddos_protection, portscan_detection)
- Removed hardcoded table names
EOF
    then
        log_error "Failed to write spec file"
        return 1
    fi
    log_success "Spec file created"
    return 0
}

build_rpm() {
    log_info "Building RPM packages..."

    # Check if rpmbuild is available
    if ! command -v rpmbuild &>/dev/null; then
        log_warn "rpmbuild not found, skipping RPM build"
        return 0
    fi

    mkdir -p "${BUILD_DIR}"/{BUILD,RPMS,SOURCES,SPECS,SRPMS}

    # Debug: Show key variables
    log_info "BUILD_DIR=${BUILD_DIR}"
    log_info "PKG_VERSION=${PKG_VERSION}"
    log_info "PKG_RELEASE=${PKG_RELEASE}"
    log_info "PROJECT_ROOT=${PROJECT_ROOT}"

    # Create spec file
    create_rpm_spec_nftban_core || {
        log_error "create_rpm_spec_nftban_core failed"
        return 1
    }

    # Validate spec file was created correctly
    local spec_file="${BUILD_DIR}/SPECS/nftban-core.spec"
    if [[ ! -f "$spec_file" ]]; then
        log_error "Spec file not created: $spec_file"
        return 1
    fi
    local spec_size
    spec_size=$(stat -c%s "$spec_file" 2>/dev/null || echo "0")
    if [[ $spec_size -lt 1000 ]]; then
        log_error "Spec file too small ($spec_size bytes), likely empty or corrupted"
        log_error "Content:"
        head -20 "$spec_file" || true
        return 1
    fi
    log_success "Spec file created: $spec_file ($spec_size bytes)"
    # Show first line to verify it's valid
    log_info "Spec first line: $(head -1 "$spec_file")"

    # Create source tarball
    local tarball="nftban-core-${PKG_VERSION}.tar.gz"

    # Verify all required directories exist before creating tarball
    log_info "Verifying source directories for tarball..."
    local missing_dirs=()
    for dir in bin cli cmd pkg install etc internal packaging scripts docs; do
        if [[ ! -d "${PROJECT_ROOT}/${dir}" ]]; then
            missing_dirs+=("${dir}")
        fi
    done

    if [[ ${#missing_dirs[@]} -gt 0 ]]; then
        log_error "Missing required directories: ${missing_dirs[*]}"
        log_error "PROJECT_ROOT=${PROJECT_ROOT}"
        ls -la "${PROJECT_ROOT}/" || true
        return 1
    fi

    # Create tarball with error checking
    log_info "Creating source tarball: ${tarball}"
    if ! tar czf "${BUILD_DIR}/SOURCES/${tarball}" \
        --transform "s,^,nftban-core-${PKG_VERSION}/," \
        -C "${PROJECT_ROOT}" \
        bin/ cli/ cmd/ pkg/ install/ etc/ internal/ packaging/ scripts/ docs/ \
        VERSION VERSION_DATE go.mod go.sum LICENSE README.md commands.registry.yml; then
        log_error "Failed to create source tarball"
        log_error "tar command failed with exit code $?"
        return 1
    fi

    # Verify tarball was created
    if [[ ! -f "${BUILD_DIR}/SOURCES/${tarball}" ]]; then
        log_error "Tarball not found after creation: ${BUILD_DIR}/SOURCES/${tarball}"
        log_error "Contents of ${BUILD_DIR}/SOURCES/:"
        ls -la "${BUILD_DIR}/SOURCES/" || true
        return 1
    fi

    log_success "Tarball created: ${tarball} ($(stat -c%s "${BUILD_DIR}/SOURCES/${tarball}" 2>/dev/null || echo 'unknown') bytes)"

    # MFST-C0a: stage Layer-0 generated %dir manifest into SOURCES/ for spec %include.
    local files_inc_src="${PROJECT_ROOT}/install/packaging/rpm/nftban-files.inc"
    if [[ ! -f "$files_inc_src" ]]; then
        log_error "nftban-files.inc not found at $files_inc_src; run 'bash build/generate-fhs-outputs.sh' first"
        return 1
    fi
    cp "$files_inc_src" "${BUILD_DIR}/SOURCES/nftban-files.inc"
    log_success "Staged nftban-files.inc ($(wc -l < "${BUILD_DIR}/SOURCES/nftban-files.inc") lines)"

    # MFST-C1: stage Layer-1 generated systemd install list into SOURCES/ for spec %install loop.
    local systemd_list_src="${PROJECT_ROOT}/install/packaging/systemd/nftban-systemd-install.list"
    if [[ ! -f "$systemd_list_src" ]]; then
        log_error "nftban-systemd-install.list not found at $systemd_list_src; run 'bash build/generate-systemd-install-list.sh' first"
        return 1
    fi
    cp "$systemd_list_src" "${BUILD_DIR}/SOURCES/nftban-systemd-install.list"
    log_success "Staged nftban-systemd-install.list ($(grep -cvE '^#|^$' "${BUILD_DIR}/SOURCES/nftban-systemd-install.list") units)"

    # Provision yq into SOURCES/ (offline-aware, SHA-verified) so the rpmbuild
    # install scriptlet installs it from the source dir and never touches the network.
    provision_yq "${BUILD_DIR}/SOURCES/yq_linux_amd64" || {
        log_error "yq provisioning failed (offline: supply NFTBAN_OFFLINE_YQ / offline/yq_linux_amd64)"
        return 1
    }
    log_success "Staged yq_linux_amd64 into SOURCES/"

    # Build RPM (version from VERSION file)
    if rpmbuild --define "_topdir ${BUILD_DIR}" \
        --define "pkg_version ${PKG_VERSION}" \
        -bb "${BUILD_DIR}/SPECS/nftban-core.spec" 2>&1; then
        log_success "RPM built: ${BUILD_DIR}/RPMS/x86_64/nftban-core-${PKG_VERSION}-${PKG_RELEASE}.*.rpm"
        ls -la "${BUILD_DIR}/RPMS/" 2>/dev/null || true
    else
        log_error "RPM build failed"
        return 1
    fi
}

create_deb_control() {
    mkdir -p "${BUILD_DIR}/deb/DEBIAN"

    cat > "${BUILD_DIR}/deb/DEBIAN/control" <<EOF
Package: nftban-core
Version: ${PKG_VERSION}
Section: net
Priority: optional
Architecture: amd64
Pre-Depends: nftables (>= 0.9.0)
Depends: nftables (>= 0.9.0), systemd, bash (>= 4.0), bash-completion, jq, curl, tar, gzip, bc, gawk, socat, acl, logrotate, procps, iproute2, polkitd | policykit-1
Recommends: dnsutils, mailutils, netmask, whiptail, conntrack
Maintainer: NFTBan Team <noreply@nftban.com>
Description: Open-source Linux IPS and nftables firewall manager
 NFTBan is an open-source Linux Intrusion Prevention System (IPS) and
 nftables firewall manager built for modern server and DevOps environments.
 .
 It uses a Go-based netlink daemon for asynchronous enforcement, applying
 security rules directly through the Linux kernel for low-latency threat
 response.
 .
 Key features include:
  * Native nftables integration designed for Linux 5.x+ systems,
    ensuring predictable rule evaluation and efficient kernel execution.
  * Dual-table architecture (ip nftban and ip6 nftban) providing
    clean IPv4 and IPv6 isolation.
  * Automated protection against SSH brute-force attacks,
    login abuse, port scans, and DDoS activity.
  * Support for real-time threat intelligence feeds and
    geographic IP blocking (Geo-IP).
  * Asynchronous rule management to maintain responsiveness
    even under high traffic conditions.
 .
 This package includes:
  - nftban-core binary (Go daemon)
  - nftban CLI (Bash)
  - Shell libraries (/usr/lib/nftban)
  - NFT Schema v1.0 configuration
  - Systemd units and timers
  - PolicyKit rules for privilege management
EOF

    # Create preinst script (v108-item7c: now staged from packaging/deb/preinst,
    # mirroring prerm/postinst. Includes BEGIN GENERATED deprecated-unit cleanup
    # sentinel region populated by build/generate-systemd-maintainer-scripts.sh).
    if [[ -f "${PROJECT_ROOT}/packaging/deb/preinst" ]]; then
        cp "${PROJECT_ROOT}/packaging/deb/preinst" "${BUILD_DIR}/deb/DEBIAN/preinst"
    else
        log_error "packaging/deb/preinst not found; this file ships preinst content + generator-populated deprecated-unit cleanup sentinel region"
        return 1
    fi

    # Inject actual version and build distro into preinst
    sed -i "s/__PKG_VERSION__/${PKG_VERSION}/g; s/v1\.0\.0/v${PKG_VERSION}/g" "${BUILD_DIR}/deb/DEBIAN/preinst"
    # BUILD_DISTRO is set by CI (e.g., "ubuntu22.04", "debian12") or auto-detected
    local build_distro="${BUILD_DISTRO:-}"
    if [[ -z "$build_distro" ]] && [[ -f /etc/os-release ]]; then
        source /etc/os-release
        case "${ID:-}" in
            ubuntu) build_distro="ubuntu${VERSION_ID}" ;;
            debian) build_distro="debian${VERSION_ID%%.*}" ;;
        esac
    fi
    if [[ -n "$build_distro" ]]; then
        sed -i "s/__BUILD_DISTRO__/${build_distro}/g" "${BUILD_DIR}/deb/DEBIAN/preinst"
    fi
    chmod 755 "${BUILD_DIR}/deb/DEBIAN/preinst"

    # Use the comprehensive postinst from packaging/deb/postinst
    cp "${PROJECT_ROOT}/packaging/deb/postinst" "${BUILD_DIR}/deb/DEBIAN/postinst"

    # Inject actual version into postinst
    sed -i "s/v1\.0\.[0-9]*/v${PKG_VERSION}/g" "${BUILD_DIR}/deb/DEBIAN/postinst"
    chmod 0755 "${BUILD_DIR}/deb/DEBIAN/postinst"

    # v1.38.0: Use canonical prerm from packaging/deb/prerm (FULL unit list)
    if [[ -f "${PROJECT_ROOT}/packaging/deb/prerm" ]]; then
        cp "${PROJECT_ROOT}/packaging/deb/prerm" "${BUILD_DIR}/deb/DEBIAN/prerm"
    else
        # v1.234 (PR #1439): no inline fallback. The old fallback ran an
        # unchecked `chattr -i` on the owned files; the canonical prerm uses the
        # proven-ownership library. A missing source file is a build error.
        log_error "packaging/deb/prerm not found; refusing to generate a prerm without the proven-ownership library"
        return 1
    fi
    chmod 755 "${BUILD_DIR}/deb/DEBIAN/prerm"

    # P1-13 FIX: Include postrm for proper cleanup on apt-get purge
    if [[ -f "${PROJECT_ROOT}/packaging/deb/postrm" ]]; then
        cp "${PROJECT_ROOT}/packaging/deb/postrm" "${BUILD_DIR}/deb/DEBIAN/postrm"
        chmod 755 "${BUILD_DIR}/deb/DEBIAN/postrm"
    fi

    # v1.227 MAIL-F8: GENERATE the DEB conffiles from the actually-staged config set instead
    # of a hand-maintained list. dpkg has no %config wildcard (unlike the RPM spec), so the
    # prior explicit list silently drifted — it omitted real shipped operator configs
    # (mail.conf, stats.conf, login_alert.conf, nftables.conf, panels/*, connectors.conf, …),
    # so those edits were OVERWRITTEN on `apt upgrade` while RPM's %config(noreplace) wildcard
    # preserved them. Enumerating the staged tree (create_deb_control runs AFTER config staging)
    # keeps DEB↔RPM parity automatically and makes future configs drift-proof.
    #   protected = every operator-editable config under /etc/nftban:
    #     - all *.conf (covers /etc/nftban/nftables.conf + every conf.d/**/*.conf)
    #     - the botguard crawler profiles (conf.d/**/*.yaml|*.yml)
    #     - the sysctl drop-in (/etc/sysctl.d/90-nftban.conf)
    #     - the needrestart snippet (/etc/needrestart/conf.d/nftban.conf, v1.240)
    #   excluded = shipped references, never operator-owned-in-place:
    #     - *.default / *.example (always-replaced templates)
    #     - *.local (operator override files, dpkg must never touch)
    #   NOT protected = shipped runtime templates outside conf.d (e.g. suricata/profiles/*.yaml)
    {
        (
            cd "${BUILD_DIR}/deb" 2>/dev/null || exit 0
            # ⛔ /etc/nftban/nftables.conf is EXCLUDED: it is a GENERATED runtime
            #    publication artifact, not operator-owned configuration. NFTBan renders
            #    it from /usr/lib/nftban/templates/nftables.conf.tpl and republishes it
            #    over this path on every firewall reload/rebuild via a bare `mv` — no
            #    merge, no backup, no operator-content preservation. Declaring it a
            #    conffile made dpkg promise a preservation the runtime does not honour,
            #    and made ordinary upgrades stop at a conffile prompt: MEASURED, a host
            #    in the NORMAL rendered state upgrading .11 -> .12 returned APT_RC=100
            #    and dpkg status iU (unpacked, NOT configured), postinst never reached,
            #    so the correction was never delivered. The same seam was hit in
            #    v1.228.6 and answered with a release note telling operators to pass
            #    --force-confnew; that is evidence of the problem, not a mechanism.
            # v1.240 (P12-E01): whitelist.d/ and blacklist.d/ hold operator DATA (the CLI and the
            # daemon write them); excluded by path, not only by what happens to be staged.
            find etc/nftban -type f -name '*.conf' \
                 ! -name 'nftables.conf' \
                 ! -path 'etc/nftban/whitelist.d/*' ! -path 'etc/nftban/blacklist.d/*' \
                 ! -name '*.default' ! -name '*.example' ! -name '*.local' 2>/dev/null
            find etc/nftban/conf.d -type f \( -name '*.yaml' -o -name '*.yml' \) \
                 ! -name '*.default' ! -name '*.example' ! -name '*.local' 2>/dev/null
            [ -f etc/sysctl.d/90-nftban.conf ] && echo etc/sysctl.d/90-nftban.conf
            [ -f etc/needrestart/conf.d/nftban.conf ] && echo etc/needrestart/conf.d/nftban.conf
        ) | sed 's,^,/,' | LC_ALL=C sort -u
    } > "${BUILD_DIR}/deb/DEBIAN/conffiles"
}

build_deb() {
    log_info "Building DEB package..."

    local deb_root="${BUILD_DIR}/deb"
    rm -rf "${deb_root}"

    # MFST-C0b: directory creation comes from generator (build/fhs-spec.yaml -> nftban.dirs).
    # Tmpfiles-managed runtime dirs (/var/lib/nftban, /var/log/nftban, /var/cache/nftban,
    # /run/nftban) are intentionally NOT listed in nftban.dirs and NOT created here
    # (Option 4a — owned by /usr/lib/tmpfiles.d/nftban.conf at boot).
    local nftban_dirs="${PROJECT_ROOT}/install/packaging/deb/nftban.dirs"
    if [[ ! -f "$nftban_dirs" ]]; then
        log_error "nftban.dirs not found at $nftban_dirs; run 'bash build/generate-fhs-outputs.sh' first"
        return 1
    fi

    # Bucket 2 — DEB metadata + FHS system dirs (NOT package-territory; not in generator).
    # Bug #18: Debian/Ubuntu use /usr/share/polkit-1/rules.d/ for polkit rules.
    mkdir -p "${deb_root}/DEBIAN" \
             "${deb_root}/etc/logrotate.d" \
             "${deb_root}/etc/nftables" \
             "${deb_root}/etc/sysctl.d" \
             "${deb_root}/etc/needrestart/conf.d" \
             "${deb_root}/usr/bin" \
             "${deb_root}/usr/sbin" \
             "${deb_root}/usr/libexec" \
             "${deb_root}/usr/lib/systemd/system" \
             "${deb_root}/usr/lib/tmpfiles.d" \
             "${deb_root}/usr/share/bash-completion/completions" \
             "${deb_root}/usr/share/polkit-1/rules.d"

    # Package-territory dirs — consume generator output (closes D-NEW-1 DEB-side).
    while IFS= read -r path; do
        [[ -z "$path" || "$path" =~ ^[[:space:]]*# ]] && continue
        mkdir -p "${deb_root}${path}"
    done < "$nftban_dirs"

    # Copy binaries
    # v1.241 row 1286: 0750 in the payload (root:root); postinst converges the group to nftban
    # (nftban-installer, fhs.SetPermissions), then setcap on nftban-core only.
    install -m 0750 "${PROJECT_ROOT}/bin/nftban-core" "${deb_root}/usr/lib/nftban/bin/"
    install -m 0750 "${PROJECT_ROOT}/bin/nftband" "${deb_root}/usr/lib/nftban/bin/"
    install -m 0755 "${PROJECT_ROOT}/bin/nftban-botscan-matcher" "${deb_root}/usr/lib/nftban/bin/"
    install -m 0755 "${PROJECT_ROOT}/bin/nftban-validate" "${deb_root}/usr/lib/nftban/bin/"
    install -m 0755 "${PROJECT_ROOT}/bin/nftban-detect-ssh-ports" "${deb_root}/usr/lib/nftban/bin/"
    # NB-5: privileged binaries ship 0750 in .deb payload; postinst converges
    # ownership to root:nftban after the group is created.
    install -m 0750 "${PROJECT_ROOT}/cli/sbin/nftban" "${deb_root}/usr/sbin/"
    # v1.100.1b.A: nftban-ui + nftban-ui-auth binaries no longer installed
    # in DEB payload (GOTH PR-D4 stage 1).
    install -m 0755 "${PROJECT_ROOT}/bin/nftban-installer" "${deb_root}/usr/lib/nftban/bin/"

    # Download yq at BUILD time (supply-chain safe - not at install time)
    # SHA256 verified before bundling in package.
    # v1.157 PR-A: use the shared fetch_verified helper (retry + fail-fast +
    # atomic write + checksum verify) so a transient blip no longer leaves a
    # bad/partial body that the SHA pin then hard-fails on.
    log_info "Provisioning yq v${PROV_YQ_VERSION} for bundling (offline-aware)..."
    provision_yq "${BUILD_DIR}/yq_linux_amd64" || { log_error "yq provisioning failed"; exit 1; }
    install -m 0755 "${BUILD_DIR}/yq_linux_amd64" "${deb_root}/usr/lib/nftban/bin/yq"
    log_info "yq v${PROV_YQ_VERSION} bundled (SHA256 verified)"

    # Copy helper scripts to /usr/lib/nftban/sbin/
    # CRITICAL: These scripts are executed by systemd services and MUST have 755 permissions
    # Bug fix v1.9.4: Ensure sbin scripts are always installed with correct permissions
    local sbin_count=0
    for script in nftban-apply nftban-confirm nftban-queue-processor \
                  nftban-botscan-processor nftban-botscan-collector nftban-rollback nftban-service-alert; do
        if [[ -f "${PROJECT_ROOT}/cli/sbin/${script}" ]]; then
            install -m 0755 "${PROJECT_ROOT}/cli/sbin/${script}" "${deb_root}/usr/lib/nftban/sbin/"
            ((sbin_count++))
        else
            log_warn "Missing sbin script: ${script}"
        fi
    done
    log_info "Installed ${sbin_count} sbin helper scripts"

    # v1.147-A: AppArmor profile for the nftband daemon (DEB only; complain mode).
    # Loaded by postinst when AppArmor is present; no-op otherwise. Shipped under
    # /etc/apparmor.d/ so dpkg treats it as a conffile (auto-removed on purge).
    install -D -m 0644 "${PROJECT_ROOT}/install/apparmor/usr.lib.nftban.bin.nftband" \
        "${deb_root}/etc/apparmor.d/usr.lib.nftban.bin.nftband"
    log_info "Installed AppArmor profile (complain mode)"

    # Copy VERSION file (WARN-005: ensure it's non-empty)
    if [[ -s "${PROJECT_ROOT}/VERSION" ]]; then
        install -m 0644 "${PROJECT_ROOT}/VERSION" "${deb_root}/usr/lib/nftban/VERSION"
    else
        echo "${PKG_VERSION}" > "${deb_root}/usr/lib/nftban/VERSION"
        chmod 0644 "${deb_root}/usr/lib/nftban/VERSION"
        log_warn "VERSION file was empty, wrote PKG_VERSION=${PKG_VERSION}"
    fi

    # Copy the per-release date artifact. PKG_VERSION_DATE was already validated
    # as strict ISO at the top of the build (the build aborts on empty/malformed),
    # so a missing/empty source here is a hard error, not a silent ship.
    if [[ -s "${PROJECT_ROOT}/VERSION_DATE" ]]; then
        install -m 0644 "${PROJECT_ROOT}/VERSION_DATE" "${deb_root}/usr/lib/nftban/VERSION_DATE"
    else
        echo "FATAL: VERSION_DATE missing/empty for DEB build" >&2
        return 1
    fi

    # Write BUILD_TARGET from the build container's OS (distro detection at install time)
    if [[ -f /etc/os-release ]]; then
        # shellcheck source=/dev/null
        source /etc/os-release 2>/dev/null || true
        echo "${ID:-unknown}:${VERSION_ID:-0}" > "${deb_root}/usr/lib/nftban/BUILD_TARGET"
    else
        echo "unknown:0" > "${deb_root}/usr/lib/nftban/BUILD_TARGET"
    fi
    chmod 0644 "${deb_root}/usr/lib/nftban/BUILD_TARGET"

    # Copy libraries
    cp -r "${PROJECT_ROOT}/cli/lib/nftban"/* "${deb_root}/usr/lib/nftban/"

    # CRITICAL: Set executable permissions on all shell scripts
    # (cp -r doesn't preserve permissions from source)
    find "${deb_root}/usr/lib/nftban" -name "*.sh" -exec chmod 755 {} \;

    # Copy main configuration file
    install -m 0640 "${PROJECT_ROOT}/install/config/nftban.conf" "${deb_root}/etc/nftban/nftban.conf"

    # Copy nftables config (pre-rendered with safe defaults, boot-safe)
    install -m 0644 "${PROJECT_ROOT}/install/nftables/nftables.conf" "${deb_root}/etc/nftban/nftables.conf"

    # v1.50.0: Template with placeholders (always overwritten on upgrade)
    install -m 0644 "${PROJECT_ROOT}/install/nftables/nftables.conf.tpl" "${deb_root}/usr/lib/nftban/templates/nftables.conf.tpl"

    # Copy conf.d directory with subdirectories
    # NOTE: Central whitelist moved to whitelist.d/ - per-module whitelist.txt files removed
    cp -r "${PROJECT_ROOT}/etc/nftban/conf.d"/* "${deb_root}/etc/nftban/conf.d/"
    # Remove any stale whitelist.txt files (consolidated to whitelist.d/)
    find "${deb_root}/etc/nftban/conf.d" -name 'whitelist.txt' -delete 2>/dev/null || true
    # v1.148: never ship .conf.local (operator override surface) — parity with the
    # Go installer's recursive walker, which skips them. Honors the negative rule.
    find "${deb_root}/etc/nftban/conf.d" -name '*.conf.local' -delete 2>/dev/null || true
    install -m 0640 "${PROJECT_ROOT}/install/config/feeds.conf" "${deb_root}/etc/nftban/conf.d/feeds.conf"
    # v1.148 (5-A): watchdog/metrics/persistent.conf moved into canonical
    # etc/nftban/conf.d/ and staged by the cp -r above; explicit parity lines removed.

    # BotScan patterns (v1.234.0): the shipped rules are payload under
    # /usr/lib/nftban/data/botscan_*.patterns (from the cp -r of cli/lib/nftban above);
    # nothing is staged under /etc/nftban/patterns.d/botscan (operator surface, see the
    # RPM %install note). custom.patterns ships as a TEMPLATE, seeded by postinst.
    mkdir -p "${deb_root}/usr/share/nftban/templates/patterns.d/botscan"
    install -m 0644 "${PROJECT_ROOT}/etc/nftban/patterns.d/botscan/custom.patterns" "${deb_root}/usr/share/nftban/templates/patterns.d/botscan/custom.patterns"

    # Install logrotate configuration. Z2/Z3: the ACTIVE /etc/logrotate.d/nftban is
    # DERIVED STATE generated by postinst from the template (or copied from it as a
    # fail-safe) — it is NOT shipped in the payload and NOT a conffile, so
    # `dpkg --verify` never reports it "modified". Only the durable template is
    # packaged.
    install -m 0644 "${PROJECT_ROOT}/install/config/nftban.logrotate" "${deb_root}/etc/nftban/templates/nftban.logrotate"
    install -m 0644 "${PROJECT_ROOT}/install/config/nftban-suricata.logrotate" "${deb_root}/etc/nftban/templates/nftban-suricata.logrotate"

    # Copy Suricata profile templates
    install -m 0644 "${PROJECT_ROOT}/etc/nftban/suricata/profiles/minimal.yaml" "${deb_root}/etc/nftban/suricata/profiles/"
    install -m 0644 "${PROJECT_ROOT}/etc/nftban/suricata/profiles/standard.yaml" "${deb_root}/etc/nftban/suricata/profiles/"
    install -m 0644 "${PROJECT_ROOT}/etc/nftban/suricata/profiles/maximum.yaml" "${deb_root}/etc/nftban/suricata/profiles/"
    install -m 0664 "${PROJECT_ROOT}/etc/nftban/suricata/config/profile.conf" "${deb_root}/etc/nftban/suricata/config/"

    # BotGuard v2 profiles (v1.79.0 - disabled by default)
    install -m 0644 "${PROJECT_ROOT}/etc/nftban/conf.d/botguard/profiles/generic.yaml" "${deb_root}/etc/nftban/conf.d/botguard/profiles/"
    install -m 0644 "${PROJECT_ROOT}/etc/nftban/conf.d/botguard/profiles/wordpress.yaml" "${deb_root}/etc/nftban/conf.d/botguard/profiles/"

    # Copy distro configuration files (CRITICAL for distro-aware paths)
    cp "${PROJECT_ROOT}/etc/nftban/distros"/*.conf "${deb_root}/etc/nftban/distros/"

    # Manual whitelist/blacklist files (user-managed, preserved on upgrade)
    # D3 (UNINSTALL-PR2): ship these as TEMPLATES, not as /etc payload.
    # Staging them under etc/ also enrolled them in the generated conffiles list
    # (create_deb_control globs etc/nftban/**/*.conf), which made dpkg the owner
    # of operator state — the DEB twin of the RPM %config(noreplace) defect.
    # Not staging them under etc/ removes them from that glob automatically.
    # postinst seeds the real paths only when absent.
    install -d -m 0755 "${deb_root}/usr/share/nftban/templates/whitelist.d"
    install -d -m 0755 "${deb_root}/usr/share/nftban/templates/blacklist.d"
    install -m 0644 "${PROJECT_ROOT}/etc/nftban/whitelist.d/99-manual.conf" "${deb_root}/usr/share/nftban/templates/whitelist.d/"
    install -m 0644 "${PROJECT_ROOT}/etc/nftban/blacklist.d/99-manual.conf" "${deb_root}/usr/share/nftban/templates/blacklist.d/"

    # MFST-C1: systemd units come from generator (install/systemd glob -> nftban-systemd-install.list).
    # Closes D1 install-list drift; the list is canonical and re-checked by CI --check.
    # File presence here does NOT auto-enable any unit; enablement is owned by
    # /usr/lib/nftban/bin/nftban-installer (PR-22B safety contract).
    local systemd_install_list="${PROJECT_ROOT}/install/packaging/systemd/nftban-systemd-install.list"
    if [[ ! -f "$systemd_install_list" ]]; then
        log_error "nftban-systemd-install.list not found at $systemd_install_list; run 'bash build/generate-systemd-install-list.sh' first"
        return 1
    fi
    while IFS= read -r unit; do
        [[ -z "$unit" || "$unit" =~ ^[[:space:]]*# ]] && continue
        install -m 0644 "${PROJECT_ROOT}/install/systemd/${unit}" "${deb_root}/usr/lib/systemd/system/"
    done < "$systemd_install_list"

    # v1.107.1: ship boot-delay helper referenced by nftban-firewall-init.service ExecStart=
    # (matches source-install staging at internal/installer/payload/payload.go install/helpers entry)
    install -m 0755 "${PROJECT_ROOT}/install/helpers/firewall-init-with-delay.sh" "${deb_root}/usr/lib/nftban/helpers/"
    # v1.235 row 486: early-boot guard (emergency bypass + disabled-at-boot), referenced by nftban-boot-*.service
    install -m 0755 "${PROJECT_ROOT}/install/helpers/nftban-boot-early.sh" "${deb_root}/usr/lib/nftban/helpers/"

    # v1.148 (5-A): community_stats.conf.default moved into canonical etc/nftban/conf.d/
    # (staged by the cp -r above); explicit line removed.

    # Sysctl tuning profile (v1.38.0)
    install -m 0644 "${PROJECT_ROOT}/install/sysctl/90-nftban.conf" "${deb_root}/etc/sysctl.d/"

    # v1.240: needrestart snippet (conffile; see the RPM install line)
    install -m 0644 "${PROJECT_ROOT}/install/needrestart/nftban.conf" "${deb_root}/etc/needrestart/conf.d/"

    # v1.47.0 DEPLOY-006: tmpfiles.d for /run/nftban ownership
    install -m 0644 "${PROJECT_ROOT}/install/systemd/tmpfiles.d/nftban.conf" "${deb_root}/usr/lib/tmpfiles.d/"

    # Copy PolicyKit rules (v1.0.19: Consolidated 6 files → 3 files)
    # Bug #18: Debian/Ubuntu use /usr/share/polkit-1/rules.d/ (not /etc/polkit-1/rules.d/)
    install -m 0644 "${PROJECT_ROOT}/packaging/polkit-1/rules.d/10-nftban-systemd.rules" "${deb_root}/usr/share/polkit-1/rules.d/"
    install -m 0644 "${PROJECT_ROOT}/packaging/polkit-1/rules.d/20-nftban-auditor.rules" "${deb_root}/usr/share/polkit-1/rules.d/"

    # Copy validator spec
    install -m 0644 "${PROJECT_ROOT}/install/share/nftban/specs/structure_default.json" "${deb_root}/usr/share/nftban/specs/"

    # Copy templates (mail, reports, email, partials)
    find "${PROJECT_ROOT}/install/share/nftban/templates" -type f -name "*.html" | while read -r tmpl; do
        rel_path="${tmpl#${PROJECT_ROOT}/install/share/nftban/templates/}"
        install -D -m 0644 "$tmpl" "${deb_root}/usr/share/nftban/templates/$rel_path"
    done

    # Man page deliberately not shipped (registry-canonical since v1.95.0).
    # CLI documentation lives in `commands.registry.yml` + `nftban help`
    # (registry-driven, current). PR #646 deleted the source files
    # (install/man/man8/nftban.8 + nftban-suricata.8); V123 B-1 residual-refs
    # PR completed the surrounding installer/uninstall/script/CI cleanup
    # across DEB+RPM symmetrically. Historical note (preserved for context):
    # PKG-EFFECTIVE-PARITY Slot 5a Phase 6 dpkg --verify previously failed on
    # ubuntu22.04/24.04 because the shipped man page interacted unpredictably
    # with mandb post-install; not shipping it removed that failure mode
    # without weakening L6.

    # Copy bash completion
    install -m 0644 "${PROJECT_ROOT}/install/bash-completion/nftban" "${deb_root}/usr/share/bash-completion/completions/"

    # Copy commands registry (v1.0.16 - single source of truth)
    install -m 0644 "${PROJECT_ROOT}/commands.registry.yml" "${deb_root}/etc/nftban/"

    # Copy documentation generators (v1.0.16)
    install -m 0755 "${PROJECT_ROOT}/scripts/generate-help.sh" "${deb_root}/usr/lib/nftban/scripts/"
    install -m 0755 "${PROJECT_ROOT}/scripts/generate-wiki-operator.sh" "${deb_root}/usr/lib/nftban/scripts/"
    install -m 0755 "${PROJECT_ROOT}/scripts/generate-wiki-auditor.sh" "${deb_root}/usr/lib/nftban/scripts/"
    # v1.98.1: Soak validation script (invoked by nftban-soak.service)
    install -m 0755 "${PROJECT_ROOT}/scripts/nftban-soak-check.sh" "${deb_root}/usr/lib/nftban/scripts/"

    # Documentation moved to wiki (v1.0.20+)
    # See: https://github.com/itcmsgr/nftban/wiki

    # Copy test scripts
    find "${PROJECT_ROOT}/cli/lib/nftban/tests" -type f -name "*.sh" -exec install -m 0755 {} "${deb_root}/usr/lib/nftban/tests/" \;

    # PR-LICENSE (D1): ship machine-readable license metadata. Debian policy 12.5
    # expects /usr/share/doc/<pkg>/copyright; the DEP-5 copyright declares MPL-2.0
    # and carries the license notice + upstream text URL. We deliberately do NOT
    # ship a separate /usr/share/doc/nftban-core/LICENSE: minimal Debian/Ubuntu
    # Docker images set `path-exclude=/usr/share/doc/*` with only
    # `path-include=/usr/share/doc/*/copyright`, so a separate LICENSE would be
    # dropped on install yet remain in md5sums -> `dpkg --verify` reports it
    # missing. The copyright file is the canonical, path-included license surface.
    install -D -m 0644 "${PROJECT_ROOT}/packaging/deb/copyright" \
        "${deb_root}/usr/share/doc/nftban-core/copyright"

    # Create control file
    create_deb_control

    # PKG-EFFECTIVE-PARITY Slot 5a (row 14) — DEB ownership authority moved to postinst.
    # Per V107_PKG_EFFECTIVE_PARITY_DEB_POSTINST_OWNERSHIP_SCOPE.md (Option α + Option A):
    # the .deb archive ships with root:root metadata only; postinst chown + chmod +
    # dpkg-statoverride converge ownership to root:nftban / nftban:nftban after the
    # nftban identities exist on the target host. Build-time fakeroot per-directory
    # ownership baking was structurally wrong for DEB because dpkg archives store
    # numeric UID/GID, not portable names — on a target host without matching numeric
    # IDs, /etc/nftban resolved to root:systemd-journal (or root:UNKNOWN). RPM is
    # unaffected because %attr() in nftban-files.inc is a name-based directive
    # re-applied at install time. The attrs list is shipped inside the DEB at
    # /usr/share/nftban/packaging/nftban-dir-attrs.list so postinst can consume it.
    local nftban_dir_attrs="${PROJECT_ROOT}/install/packaging/deb/nftban-dir-attrs.list"
    if [[ ! -f "$nftban_dir_attrs" ]]; then
        log_error "nftban-dir-attrs.list not found at $nftban_dir_attrs; run 'bash build/generate-fhs-outputs.sh' first"
        return 1
    fi
    install -D -m 0644 "$nftban_dir_attrs" \
        "${deb_root}/usr/share/nftban/packaging/nftban-dir-attrs.list"

    # PKG-EFFECTIVE-PARITY Slot 5a — chmod-only mode convergence at build time.
    # Numeric modes are portable across hosts (unlike numeric UID/GID which
    # broke ownership baking pre-Slot-5a), so it is safe and correct to apply
    # the per-path mode column from nftban-dir-attrs.list during the build.
    # Postinst still converges OWNERSHIP (and re-applies mode for symmetry +
    # statoverride registration), but the DEB archive layer (L3) now ships
    # the directories at their final mode (typically 0750) so L3 cross-
    # packager parity reports the documented end state. Owner/group columns
    # are intentionally NOT used here — this loop is chmod-only.
    local _chmod_count=0 _chmod_skipped=0
    while IFS='|' read -r _mc_path _mc_mode _mc_owner _mc_group; do
        [[ -z "$_mc_path" || "$_mc_path" =~ ^[[:space:]]*# ]] && continue
        local _mc_target="${deb_root}${_mc_path}"
        if [[ -d "$_mc_target" ]]; then
            chmod "$_mc_mode" "$_mc_target"
            _chmod_count=$((_chmod_count + 1))
        else
            _chmod_skipped=$((_chmod_skipped + 1))
        fi
    done < "$nftban_dir_attrs"
    log_info "DEB build-time chmod convergence: ${_chmod_count} dirs chmod'd, ${_chmod_skipped} skipped (missing in deb_root)"
    unset _chmod_count _chmod_skipped _mc_path _mc_mode _mc_owner _mc_group _mc_target

    # SEC-INFRA Gate A (staging): scan the CONCRETE staged DEB payload for
    # unapproved private identifiers immediately before archive generation.
    # BLOCKING — catches packaging-only files, generated metadata, and any stray
    # staging addition not represented in the source manifest. Binaries are
    # skipped (NUL-byte detection); synthetic/test/approved-infra stay advisory.
    if command -v python3 >/dev/null 2>&1 && [[ -f "${PROJECT_ROOT}/scripts/ci/privacy-scan.py" ]]; then
        log_info "SEC-INFRA: scanning staged DEB payload for private-identifier disclosure..."
        if ! python3 "${PROJECT_ROOT}/scripts/ci/privacy-scan.py" --scope staging --root "${deb_root}" --strict; then
            log_error "SEC-INFRA: staged DEB payload contains unapproved private identifiers — refusing to package"
            return 1
        fi
    fi

    log_info "Building DEB with root:root archive metadata (postinst converges ownership)..."
    local deb_out="${BUILD_DIR}/nftban-core_${PKG_VERSION}_amd64.deb"
    if ! fakeroot -- bash -ec '
        deb_root="$1"; deb_out="$2"

        # Baseline: own everything as root:root. Postinst applies per-path
        # ownership for the 41 paths in nftban-dir-attrs.list after target-host
        # nftban / nftban-auditor identities exist; statoverride keeps dpkg DB
        # in sync so dpkg --verify stays clean.
        find "$deb_root/usr" -type f -exec chown root:root {} +
        find "$deb_root/usr" -type d -exec chown root:root {} +
        find "$deb_root/etc" -type f -exec chown root:root {} +
        find "$deb_root/etc" -type d -exec chown root:root {} +
        find "$deb_root/var" -type d -exec chown root:root {} + 2>/dev/null || true

        dpkg-deb --build "$deb_root" "$deb_out"
    ' _ "$deb_root" "$deb_out"; then
        log_error "DEB build failed inside fakeroot session (see output above)"
        return 1
    fi

    # Verify the artifact actually exists. build_deb is invoked as
    # `build_deb || { ... }` in main(), which disables errexit inside the
    # function (Bash gotcha) — without this explicit check, a fakeroot
    # session that printed errors but exited 0 anyway would still reach
    # log_success and produce the misleading "DEB built" log line that
    # PKG-EFFECTIVE-PARITY caught in CI.
    if [[ ! -s "$deb_out" ]]; then
        log_error "DEB build did not produce ${deb_out}"
        return 1
    fi

    log_success "DEB built: ${deb_out}"
}

main() {
    local build_type="${1:-both}"

    # Validate
    if [[ ! "$build_type" =~ ^(deb|rpm|both)$ ]]; then
        log_error "Invalid argument: $build_type"
        echo "Usage: $0 [deb|rpm|both] [--offline] [--module-cache DIR] [--use-prebuilt --prebuilt-manifest FILE]"
        exit 1
    fi

    # Parse build-mode flags (--offline / --use-prebuilt / --prebuilt-manifest / --module-cache)
    parse_build_flags "$@" || exit 1
    log_info "Build mode: ${PROV_MODE}$([[ "$PROV_OFFLINE" == 1 ]] && echo ' (offline)')"

    # Check dependencies (Go required for source builds; jq for prebuilt)
    check_dependencies "$build_type" || exit 1

    # Build binaries first
    build_binaries || exit 1

    # Create build directory
    mkdir -p "${BUILD_DIR}"

    log_info "Building NFTBan v${PKG_VERSION} packages (${build_type})"
    echo ""

    # Build packages
    if [[ "$build_type" =~ (rpm|both) ]]; then
        build_rpm || {
            log_error "RPM build failed"
            exit 1
        }
        verify_package_sha_chain rpm || exit 1
        echo ""
    fi

    if [[ "$build_type" =~ (deb|both) ]]; then
        build_deb || {
            log_error "DEB build failed"
            exit 1
        }
        verify_package_sha_chain deb || exit 1
        echo ""
    fi

    # Show results
    log_success "Build complete!"
    echo ""
    log_info "Generated packages:"
    ls -lh "${BUILD_DIR}"/*.{deb,rpm} 2>/dev/null || ls -lh "${BUILD_DIR}/RPMS"/*/*.rpm 2>/dev/null || true
    echo ""
    log_info "To install on lab servers:"
    # v1.235 F1: install through the package manager so nftables (a pre-install dependency) is
    # resolved first; dpkg -i / rpm -i do not resolve dependencies.
    echo "  DEB: sudo apt-get update && sudo apt-get install ${BUILD_DIR}/nftban-core_${PKG_VERSION}_amd64.deb"
    echo "  RPM: sudo dnf install ${BUILD_DIR}/RPMS/x86_64/nftban-core-${PKG_VERSION}-${PKG_RELEASE}.*.rpm"
}

# Run main only when executed directly (allows sourcing for unit tests).
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
