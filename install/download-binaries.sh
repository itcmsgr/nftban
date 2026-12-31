#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# =============================================================================
# NFTBan v1.0.0 - Binary Download with SHA256 check
# =============================================================================
# meta:name="download_binaries"
# meta:type="script"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="Download and verify NFTBan Go binaries from GitHub releases"
# meta:inventory.files=""
# meta:inventory.binaries="nftban-core, nftband"
# meta:inventory.env_vars="DOWNLOAD_DIR, INSTALL_DIR, SKIP_INSTALL"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network="GitHub API"
# meta:inventory.privileges="root"
# =============================================================================
# Usage: ./download-binaries.sh [VERSION]
#        VERSION: Tag like v1.0.0 (default: latest)
#
# Features:
#   - Downloads binaries from GitHub releases
#   - Every file (package or binary) must match its line in the release SHA256SUMS,
#     else nothing is installed and the script exits non-zero (integrity, not origin)
#   - Also verifies SLSA provenance of a binary when the release has it and slsa-verifier is available
#   - x86_64 (amd64) only: no other architecture is built or supported
# =============================================================================

set -Eeuo pipefail

# Configuration
GITHUB_REPO="itcmsgr/nftban"
GITHUB_API="https://api.github.com/repos/${GITHUB_REPO}"
GITHUB_RELEASES="https://github.com/${GITHUB_REPO}/releases/download"

# v1.19.20 FIX: Validate version tag format to prevent injection
# Valid formats: "latest", "v1.19.20", "1.19.20"
validate_version_tag() {
    local tag="$1"
    if [[ "$tag" == "latest" ]]; then
        return 0
    fi
    # Match v1.2.3 or 1.2.3 (optional v prefix, x.y.z format)
    if [[ "$tag" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9._-]+)?$ ]]; then
        return 0
    fi
    return 1
}

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

VERSION="${1:-latest}"
if [[ "$VERSION" != "-h" && "$VERSION" != "--help" ]] && ! validate_version_tag "$VERSION"; then
    echo -e "${RED}[ ERROR  ]${NC} Invalid version tag format: $VERSION" >&2
    echo -e "${RED}[ ERROR  ]${NC} Expected format: v1.19.20 or 1.19.20" >&2
    exit 1
fi

# Directories
DOWNLOAD_DIR="${DOWNLOAD_DIR:-$(mktemp -d /tmp/nftban-binaries.XXXXXX)}"
INSTALL_DIR="${INSTALL_DIR:-/usr/lib/nftban/bin}"

log()   { echo -e "${BLUE}[DOWNLOAD]${NC} $*" >&2; }
ok()    { echo -e "${GREEN}[  OK    ]${NC} $*" >&2; }
warn()  { echo -e "${YELLOW}[ WARN   ]${NC} $*" >&2; }
error() { echo -e "${RED}[ ERROR  ]${NC} $*" >&2; exit 1; }

# refuse <message> <file>...: delete the files that were not accepted, then stop.
refuse() {
    local msg="$1"; shift
    rm -f -- "$@"
    error "$msg Nothing was installed."
}

# =============================================================================
# FUNCTIONS
# =============================================================================

detect_arch() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64)  echo "amd64" ;;
        *)       error "Unsupported architecture: $arch. NFTBan is for x86_64 (amd64) only." ;;
    esac
}

detect_os() {
    # Returns: ubuntu22.04, ubuntu24.04, debian12, debian13, el9, el10, suse16
    if [[ -f /etc/os-release ]]; then
        # shellcheck source=/dev/null
        source /etc/os-release
        case "$ID" in
            ubuntu)
                echo "ubuntu${VERSION_ID}"
                ;;
            debian)
                local major="${VERSION_ID%%.*}"
                echo "debian${major}"
                ;;
            rhel|centos|rocky|almalinux|ol|centos-stream)
                local major="${VERSION_ID%%.*}"
                echo "el${major}"
                ;;
            opensuse-leap|sles)
                echo "suse${VERSION_ID%%.*}"
                ;;
            fedora)
                echo "el10"  # Fedora uses el10 compatible packages
                ;;
            *)
                echo "unknown"
                ;;
        esac
    else
        echo "unknown"
    fi
}

get_package_type() {
    if command -v dpkg &>/dev/null; then
        echo "deb"
    elif command -v rpm &>/dev/null; then
        echo "rpm"
    else
        echo "none"
    fi
}

download_package() {
    local version="$1"
    local os="$2"
    local arch="$3"
    local pkg_type="$4"

    local filename=""
    local url=""

    case "$pkg_type" in
        deb)
            filename="nftban-${os}-${arch}.deb"
            ;;
        rpm)
            # RPM uses different arch naming: amd64→x86_64
            local rpm_arch="$arch"
            case "$arch" in
                amd64)  rpm_arch="x86_64" ;;
            esac
            filename="nftban-${os}-${rpm_arch}.rpm"
            ;;
    esac

    url="${GITHUB_RELEASES}/${version}/${filename}"

    log "Attempting to download package: $filename"

    rm -f "$DOWNLOAD_DIR/$filename"
    if curl -fsSL -o "$DOWNLOAD_DIR/$filename" "$url" 2>/dev/null; then
        ok "Downloaded: $filename"
        echo "$DOWNLOAD_DIR/$filename"
        return 0
    else
        rm -f "$DOWNLOAD_DIR/$filename"
        warn "Package not found: $filename"
        return 1
    fi
}

install_package() {
    local pkg_path="$1"
    local pkg_type="$2"

    log "Installing package: $(basename "$pkg_path")"

    case "$pkg_type" in
        deb)
            # Use apt install to resolve dependencies (like README instructions)
            if apt-get install -y "$pkg_path" 2>/dev/null || dpkg -i "$pkg_path"; then
                ok "Package installed successfully"
                return 0
            else
                # Try to fix broken dependencies
                apt-get install -f -y 2>/dev/null || true
                error "Failed to install DEB package"
                return 1
            fi
            ;;
        rpm)
            # Use dnf/yum to resolve dependencies (like README instructions)
            # zypper: the checksum was verified before; the package has no signature
            if [[ "$OS" == suse* ]]; then
                zypper --non-interactive install --allow-unsigned-rpm "$pkg_path" || error "Failed to install RPM package"
                ok "Package installed successfully"
                return 0
            fi
            if dnf install -y "$pkg_path" 2>/dev/null || yum install -y "$pkg_path" 2>/dev/null || rpm -Uvh "$pkg_path"; then
                ok "Package installed successfully"
                return 0
            else
                error "Failed to install RPM package"
                return 1
            fi
            ;;
    esac
    return 1
}

get_latest_version() {
    log "Fetching latest release version..."
    local latest
    latest=$(curl -fsSL "${GITHUB_API}/releases/latest" | jq -r '.tag_name' 2>/dev/null)
    if [[ -z "$latest" || "$latest" == "null" ]]; then
        error "Failed to get latest version from GitHub API"
    fi
    # v1.19.20 FIX: Validate version tag from API response
    if ! validate_version_tag "$latest"; then
        error "Invalid version tag from API: $latest"
    fi
    echo "$latest"
}

# v1.237 (Scorecard 1103, owner 2026-11-14): the verifier that checks NFTBan's downloads is itself pinned
# and verified. Before this, the Go path installed @latest and the prebuilt path downloaded v2.6.0 with no
# checksum. Version and sha256 values come from upstream SHA256SUM.md for v2.7.1. They were cross-checked
# on 2026-11-14 against an independent download (`slsa-verifier version` = 2.7.1).
SLSA_VERIFIER_VERSION="v2.7.1"
SLSA_VERIFIER_SHA256_AMD64="946dbec729094195e88ef78e1734324a27869f03e2c6bd2f61cbc06bd5350339"

install_slsa_verifier() {
    log "Installing SLSA verifier ${SLSA_VERIFIER_VERSION}..."

    # Check if Go is available
    if command -v go &>/dev/null; then
        go install "github.com/slsa-framework/slsa-verifier/v2/cli/slsa-verifier@${SLSA_VERIFIER_VERSION}"
        local gopath
        gopath=$(go env GOPATH)
        export PATH="$PATH:${gopath}/bin"
        return 0
    fi

    # Download pre-built binary
    local arch expected actual
    arch=$(detect_arch)
    case "$arch" in
        amd64) expected="$SLSA_VERIFIER_SHA256_AMD64" ;;
        *)     warn "No pinned slsa-verifier checksum for architecture: $arch"; return 1 ;;
    esac
    local verifier_url="https://github.com/slsa-framework/slsa-verifier/releases/download/${SLSA_VERIFIER_VERSION}/slsa-verifier-linux-${arch}"

    log "Downloading slsa-verifier ${SLSA_VERIFIER_VERSION}..."
    # v1.19.20 FIX: Check curl exit code and log error on failure
    if ! curl -fsSL -o "$DOWNLOAD_DIR/slsa-verifier" "$verifier_url"; then
        warn "Failed to download slsa-verifier from: $verifier_url"
        return 1
    fi
    actual=$(sha256sum "$DOWNLOAD_DIR/slsa-verifier" | awk '{print $1}')
    if [[ "$actual" != "$expected" ]]; then
        rm -f "$DOWNLOAD_DIR/slsa-verifier"
        warn "slsa-verifier checksum mismatch (expected $expected, got $actual) - refusing to use it"
        return 1
    fi
    chmod +x "$DOWNLOAD_DIR/slsa-verifier"
    export PATH="$PATH:$DOWNLOAD_DIR"

    return 0
}

verify_slsa() {
    local binary="$1"
    local provenance="${binary}.intoto.jsonl"
    local tag="$2"

    if [[ ! -f "$provenance" ]]; then
        warn "Provenance file not found: $provenance"
        return 1
    fi

    log "Verifying SLSA provenance for $(basename "$binary")..."

    if slsa-verifier verify-artifact "$binary" \
        --provenance-path "$provenance" \
        --source-uri "github.com/${GITHUB_REPO}" \
        --source-tag "$tag" 2>&1; then
        ok "SLSA verification PASSED: $(basename "$binary")"
        return 0
    else
        warn "SLSA verification FAILED: $(basename "$binary")"
        return 1
    fi
}

# download_sums <version>: the checksum list of the release. An older list in DOWNLOAD_DIR is not used.
download_sums() {
    local version="$1"

    log "Downloading SHA256SUMS..."
    rm -f "$DOWNLOAD_DIR/SHA256SUMS"
    if ! curl -fsSL -o "$DOWNLOAD_DIR/SHA256SUMS" "${GITHUB_RELEASES}/${version}/SHA256SUMS" 2>/dev/null; then
        rm -f "$DOWNLOAD_DIR/SHA256SUMS"
        warn "SHA256SUMS could not be downloaded for release $version"
        return 1
    fi
}

# verify_sha256 <file> <sums>: rc 0 only when <sums> has a line for exactly this file name and the hash agrees.
verify_sha256() {
    local binary="$1"
    local sums_file="$2"

    if [[ ! -f "$sums_file" ]]; then
        warn "SHA256SUMS file not found"
        return 1
    fi

    local basename
    basename=$(basename "$binary")
    local expected
    # The whole name must match ("*" before it marks binary mode)
    expected=$(awk -v name="$basename" 'NF == 2 && ($2 == name || $2 == "*" name) {print $1}' "$sums_file") || expected=""

    if [[ -z "$expected" ]]; then
        warn "No SHA256 entry for $basename in SHA256SUMS"
        return 1
    fi

    local actual
    actual=$(sha256sum "$binary" | awk '{print $1}')

    if [[ "$expected" == "$actual" ]]; then
        ok "SHA256 verification PASSED: $basename"
        return 0
    else
        # Hard failure - hash mismatch is a security issue
        echo -e "${RED}[ ERROR  ]${NC} SHA256 verification FAILED: $basename" >&2
        echo -e "${RED}[ ERROR  ]${NC} Expected: $expected" >&2
        echo -e "${RED}[ ERROR  ]${NC} Got:      $actual" >&2
        return 1  # Verification failed (hard failure)
    fi
}

download_binary() {
    local name="$1"
    local arch="$2"
    local version="$3"
    local filename="${name}-linux-${arch}"
    local url="${GITHUB_RELEASES}/${version}/${filename}"

    log "Downloading $filename..."

    # Download binary (an older file or provenance in DOWNLOAD_DIR is not used)
    rm -f "$DOWNLOAD_DIR/$filename" "$DOWNLOAD_DIR/${filename}.intoto.jsonl"
    if ! curl -fsSL -o "$DOWNLOAD_DIR/$filename" "$url"; then
        warn "Failed to download $filename"
        return 1
    fi

    # Download provenance
    log "Downloading provenance for $filename..."
    curl -fsSL -o "$DOWNLOAD_DIR/${filename}.intoto.jsonl" "${url}.intoto.jsonl" 2>/dev/null || true

    ok "Downloaded: $filename"
    return 0
}

download_all() {
    local version="$1"
    local arch="$2"

    log "Downloading NFTBan binaries ${version} for ${arch}..."

    # Download main binaries
    local name files=("$DOWNLOAD_DIR/nftban-core-linux-${arch}" "$DOWNLOAD_DIR/nftband-linux-${arch}")
    for name in nftban-core nftband; do
        download_binary "$name" "$arch" "$version" ||
            refuse "${name}-linux-${arch} could not be downloaded for release $version." "${files[@]}"
    done

    # v1.100.1b.A: nftban-ui + nftban-ui-auth no longer published as
    # release assets (GOTH PR-D4 stage 1 — stop shipping). Removed
    # from download list.

    download_sums "$version" || refuse "The binaries cannot be checked without SHA256SUMS." "${files[@]}"
}

# Every binary must pass the SHA256 check. With method "slsa" a binary that has a provenance file
# must pass that check too; the release has provenance for nftban-core only.
SLSA_VERIFIED=""
verify_all() {
    local version="$1"
    local arch="$2"
    local method="$3"

    local binaries=("nftban-core-linux-${arch}" "nftband-linux-${arch}")
    local binary path failed=0

    for binary in "${binaries[@]}"; do
        path="$DOWNLOAD_DIR/$binary"
        if ! verify_sha256 "$path" "$DOWNLOAD_DIR/SHA256SUMS"; then
            failed=$((failed + 1))
        elif [[ "$method" == "slsa" && -f "${path}.intoto.jsonl" ]]; then
            if verify_slsa "$path" "$version"; then
                SLSA_VERIFIED="${SLSA_VERIFIED:+$SLSA_VERIFIED }$binary"
            else
                failed=$((failed + 1))
            fi
        fi
    done

    if [[ $failed -gt 0 ]]; then
        refuse "Verification failed for $failed binary(ies)." "${binaries[@]/#/$DOWNLOAD_DIR/}"
    fi
}

# show_checked <file name>...: what was checked, no more.
show_checked() {
    echo "Checked: SHA256 of $* matches SHA256SUMS of release $VERSION."
    if [[ -n "$SLSA_VERIFIED" ]]; then
        echo "Checked: SLSA provenance of $SLSA_VERIFIED."
    fi
    echo "SHA256SUMS comes from the same release: the match shows an intact download, not its origin."
}

install_binaries() {
    local arch="$1"

    log "Installing binaries to $INSTALL_DIR..."

    mkdir -p "$INSTALL_DIR"

    # Install nftban-core
    if [[ -f "$DOWNLOAD_DIR/nftban-core-linux-${arch}" ]]; then
        cp -f "$DOWNLOAD_DIR/nftban-core-linux-${arch}" "$INSTALL_DIR/nftban-core"
        chmod 755 "$INSTALL_DIR/nftban-core"
        ok "Installed: $INSTALL_DIR/nftban-core"
    fi

    # Install nftband (daemon)
    if [[ -f "$DOWNLOAD_DIR/nftband-linux-${arch}" ]]; then
        cp -f "$DOWNLOAD_DIR/nftband-linux-${arch}" "$INSTALL_DIR/nftband"
        chmod 755 "$INSTALL_DIR/nftband"
        ok "Installed: $INSTALL_DIR/nftband"
    fi

    # v1.100.1b.A: nftban-ui + nftban-ui-auth installation steps removed
    # (GOTH PR-D4 stage 1 — stop shipping). Old installs that have these
    # binaries should be cleaned up by the package's prerm transitional
    # handler when the next package is installed via apt/dnf.

    ok "Binaries installed successfully"
}

show_usage() {
    cat << EOF
NFTBan Binary Download with SHA256 check

Usage:
  $0 [VERSION]

Arguments:
  VERSION    Release tag (e.g., v1.0.0). Default: latest

Options:
  --help     Show this help

Environment Variables:
  DOWNLOAD_DIR   Directory for downloaded files (default: /tmp/nftban-binaries)
  INSTALL_DIR    Directory for installed binaries (default: /usr/lib/nftban/bin)
  SKIP_INSTALL   Set to 1 to download only, don't install

Examples:
  $0                    # Download and install latest version
  $0 v1.0.0            # Download specific version
  SKIP_INSTALL=1 $0    # Download only, don't install

Security:
  Every downloaded file (package or binary) must match its line in the
  SHA256SUMS file of the release. If SHA256SUMS or the line is missing, or
  the hash differs, nothing is installed and the exit code is not 0.
  This shows that the download is intact, not where it comes from.

  A binary with a provenance file is also checked with slsa-verifier when
  that tool is available.

  Learn more: https://slsa.dev/

EOF
}

# =============================================================================
# MAIN
# =============================================================================

# Handle help
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    show_usage
    exit 0
fi

# Check root for installation
if [[ "${SKIP_INSTALL:-0}" != "1" && $EUID -ne 0 ]]; then
    error "Root required for installation. Use sudo or set SKIP_INSTALL=1"
fi

echo ""
echo "================================================"
echo "  NFTBan Binary Download with SHA256 check"
echo "================================================"
echo ""

# Setup
ARCH=$(detect_arch)
OS=$(detect_os)
PKG_TYPE=$(get_package_type)
mkdir -p "$DOWNLOAD_DIR"

log "Architecture: $ARCH"
log "OS: $OS"
log "Package type: $PKG_TYPE"
log "Download dir: $DOWNLOAD_DIR"
echo ""

# Get version
if [[ "$VERSION" == "latest" ]]; then
    VERSION=$(get_latest_version)
fi
log "Version: $VERSION"
echo ""

# Try package-based installation first (preferred)
if [[ "$PKG_TYPE" != "none" && "$OS" != "unknown" ]]; then
    log "Attempting package-based installation..."
    if pkg_path=$(download_package "$VERSION" "$OS" "$ARCH" "$PKG_TYPE"); then
        pkg_name=$(basename "$pkg_path")
        download_sums "$VERSION" || refuse "$pkg_name cannot be checked without SHA256SUMS." "$pkg_path"
        verify_sha256 "$pkg_path" "$DOWNLOAD_DIR/SHA256SUMS" || refuse "$pkg_name was not accepted." "$pkg_path"
        if [[ "${SKIP_INSTALL:-0}" != "1" ]]; then
            if install_package "$pkg_path" "$PKG_TYPE"; then
                ok "NFTBan installed via $PKG_TYPE package"
                echo ""
                echo "================================================"
                echo "  Installation Complete!"
                echo "================================================"
                echo ""
                show_checked "$pkg_name"
                echo ""
                echo "Run: nftban version"
                echo ""
                exit 0
            fi
        else
            ok "Package downloaded to: $pkg_path"
            show_checked "$pkg_name"
            exit 0
        fi
    fi
    echo ""
    log "Package not available, falling back to binary download..."
    echo ""
fi

# Fallback: Download raw binaries
download_all "$VERSION" "$ARCH"
echo ""

# Check for SLSA verifier
VERIFY_METHOD="sha256"
if command -v slsa-verifier &>/dev/null; then
    VERIFY_METHOD="slsa"
    log "SLSA verifier found"
else
    log "SLSA verifier not found, attempting to install..."
    if install_slsa_verifier; then
        if command -v slsa-verifier &>/dev/null; then
            VERIFY_METHOD="slsa"
            ok "SLSA verifier installed"
        fi
    fi
fi

# Check if provenance files exist (required for SLSA verification)
if [[ "$VERIFY_METHOD" == "slsa" ]]; then
    # Check if any provenance file exists
    _has_provenance=0
    for _binary in nftban-core nftband; do
        if [[ -f "$DOWNLOAD_DIR/${_binary}-linux-${ARCH}.intoto.jsonl" ]]; then
            _has_provenance=1
            break
        fi
    done

    if [[ $_has_provenance -eq 0 ]]; then
        warn "No provenance files found in release, only SHA256 is checked"
        VERIFY_METHOD="sha256"
    fi
fi

if [[ "$VERIFY_METHOD" == "slsa" ]]; then
    log "Using SHA256 verification, and SLSA provenance where the release has it"
else
    log "Using SHA256 verification"
fi
echo ""

# Verify all binaries
verify_all "$VERSION" "$ARCH" "$VERIFY_METHOD"
echo ""

# Install binaries
if [[ "${SKIP_INSTALL:-0}" != "1" ]]; then
    install_binaries "$ARCH"
    echo ""
fi

# Cleanup with safety guards (prevents catastrophic rm -rf accidents)
# Skip cleanup if SKIP_INSTALL is set (caller wants to keep binaries)
if [[ "${KEEP_DOWNLOADS:-0}" != "1" ]] && [[ "${SKIP_INSTALL:-0}" != "1" ]]; then
    # Safety Guard 1: Path must not be empty
    if [[ -z "$DOWNLOAD_DIR" ]]; then
        error "CRITICAL: DOWNLOAD_DIR is empty, refusing to delete"
    fi

    # Safety Guard 2: Path must not be root directory
    if [[ "$DOWNLOAD_DIR" == "/" ]]; then
        error "CRITICAL: DOWNLOAD_DIR is root (/), refusing to delete"
    fi

    # Safety Guard 3: Enforce safe prefix (must be under /tmp or /var/tmp)
    if [[ "$DOWNLOAD_DIR" != /tmp/* ]] && [[ "$DOWNLOAD_DIR" != /var/tmp/* ]]; then
        error "CRITICAL: DOWNLOAD_DIR ($DOWNLOAD_DIR) is outside safe paths (/tmp, /var/tmp)"
    fi

    # Safety Guard 4: Path must not contain directory traversal
    if [[ "$DOWNLOAD_DIR" == *..* ]]; then
        error "CRITICAL: DOWNLOAD_DIR contains directory traversal: $DOWNLOAD_DIR"
    fi

    # All guards passed - safe to delete
    rm -rf "$DOWNLOAD_DIR"
fi

echo ""
if [[ "${SKIP_INSTALL:-0}" == "1" ]]; then
    ok "Binaries of $VERSION downloaded to: $DOWNLOAD_DIR (not installed)"
    show_checked "nftban-core-linux-${ARCH}" "nftband-linux-${ARCH}"
    exit 0
fi
ok "Binaries of $VERSION installed in: $INSTALL_DIR"
show_checked "nftban-core-linux-${ARCH}" "nftband-linux-${ARCH}"
echo ""
echo "Next steps:"
echo "  nftban version        # Check installation"
echo "  nftban health         # Run health check"
echo ""
