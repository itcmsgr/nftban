#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - nftban version --update
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="version_update_check_v1241_test"
# meta:type="test"
# meta:version="1.241.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="The REAL cmd_version.sh with a stub curl (no network), strict mode as in the CLI: only the official repository is asked, also when NFTBAN_REPO names another one; newer release exit 2, same or older release exit 0, a failed request or an answer without a version is UNKNOWN with the reason and exit 1, never 'latest'; no download-and-run advice; no shipped file names another repository."
# meta:inventory.files="cli/lib/nftban/cli/cmd_version.sh"
# meta:inventory.binaries="bash,grep,mktemp,sort"
# meta:inventory.env_vars="NFTBAN_REPO,NFTBAN_VERSION,NFTBAN_NO_BANNER"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="version_update_check_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="cli-dispatch"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
LIBROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; REPO="$(cd "$LIBROOT/../../.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; bad(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1: $(tr '\n' '|' < "$T/out")"; }
has(){ grep -qF -- "$1" "$T/out"; }
mkdir -p "$T/bin"
cat > "$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$STUB_DIR/urls"
[[ -f "$STUB_DIR/err" ]] && { cat "$STUB_DIR/err" >&2; exit 22; }
cat "$STUB_DIR/answer"
EOF
chmod 0755 "$T/bin/curl"
run(){ # installed answer-tag|ERR|BAD
    rm -f "$T/err" "$T/urls"; rc=0
    case "$2" in
        ERR) echo 'curl: (22) The requested URL returned error: 404' > "$T/err" ;;
        BAD) echo '{"message": "something else"}' > "$T/answer" ;;
        *) printf '{\n  "tag_name": "%s",\n  "published_at": "2026-12-15T10:00:00Z"\n}\n' "$2" > "$T/answer" ;;
    esac
    env -i PATH="$T/bin:/usr/bin:/bin" STUB_DIR="$T" NFTBAN_REPO="example/other" NFTBAN_VERSION="$1" NFTBAN_NO_BANNER=1 NFTBAN_LIB_DIR="$LIBROOT" \
        bash -c 'set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'; eval "$(sed -n "/^nftban_check_for_updates()/,/^}/p" "$1")"; nftban_check_for_updates' _ "$LIBROOT/cli/cmd_version.sh" > "$T/out" 2>&1 || rc=$?
}
run 1.240.0 v1.241.0
if [[ $rc -eq 2 ]] && has "v1.241.0 (2026-12-15)" && has "nftban update"; then ok "newer release: exit 2 and the update command"; else bad "newer rc=$rc"; fi
if grep -qF "repos/itcmsgr/nftban/releases/latest" "$T/urls" && ! grep -qF "example/other" "$T/urls"; then ok "only the official repository is asked"; else bad "repository"; fi
if ! has "| sudo bash" && ! has "curl -"; then ok "no download-and-run advice"; else bad "advice"; fi
run 1.241.0 v1.241.0; if [[ $rc -eq 0 ]] && has "is the latest release"; then ok "same version: exit 0"; else bad "same rc=$rc"; fi
run 1.241.0 v1.240.0; if [[ $rc -eq 0 ]] && has "newer than the latest release" && ! has "nftban update"; then ok "an older release is not offered as an update"; else bad "older rc=$rc"; fi
run 1.9.0 v1.10.0; if [[ $rc -eq 2 ]]; then ok "1.10.0 is newer than 1.9.0"; else bad "numeric order rc=$rc"; fi
run 1.241.0 ERR; if [[ $rc -eq 1 ]] && has "UNKNOWN" && has "error: 404" && ! has "is the latest release"; then ok "failed request: UNKNOWN, reason, exit 1"; else bad "failed rc=$rc"; fi
run 1.241.0 BAD; if [[ $rc -eq 1 ]] && has "UNKNOWN" && ! has "is the latest release"; then ok "answer without a version: UNKNOWN, exit 1"; else bad "bad answer rc=$rc"; fi
if ! grep -rnE '^[[:space:]]*NFTBAN_REPO=' "$REPO/etc/nftban" > "$T/out"; then ok "no shipped configuration sets NFTBAN_REPO"; else bad "conf"; fi
echo "TOTAL: pass=$PASS fail=$FAIL"
[[ $FAIL -eq 0 ]]
