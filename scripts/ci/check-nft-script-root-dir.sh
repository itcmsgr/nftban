#!/usr/bin/env bash
# =============================================================================
# NFTBan - nft script integrity gate (v1.241, firewall integrity, RC1)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="check-nft-script-root-dir"
# meta:type="ci-script"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="Rule (owner, v1.241 RC1; design FS_SECURITY_RUN_ROOT_FILES_DESIGN_v1241.md §2.4a): an nft script or fragment that root loads is produced in a ROOT-ONLY directory (/run/nftban-writers, 2710 root:nftban), and apply_ruleset applies the content read from the descriptor it verified. A directory the nftban service account owns (/run/nftban, /var/cache/nftban) lets it replace a checked NAME, and nft then loads any syntax as root. This gate fails if: setsync's scriptTempDir is not /run/nftban-writers; Go code creates a .nft temp file under /run/nftban; apply_ruleset accepts the run directory as a root, keeps the service-account owner exception, re-opens the file by name for the scan, or hands nft a path instead of the verified Content; shipped shell code creates an nft fragment under NFTBAN_RUN_DIR / /run/nftban or builds the feeds fallback in the feeds cache directory; the fhs-spec entry for /run/nftban-writers is not 2710 root:nftban; v1.241 D21: any non-test Go file under internal/ or cmd/ (any depth) names an .nft file in /tmp or creates one in the default temp directory (an nft script in world-writable /tmp: the installer emergency-SSH rule and the installer syntax check pass the text to nft on stdin). Comment lines are not code. --selftest proves each check fails on a planted violation."
# meta:inventory.files="internal/**/*.go, cmd/**/*.go, internal/setsync/nft_cli.go, internal/setsync/nft_elements.go, cmd/nftband/daemon_handlers_elements.go, cmd/nftband/daemon_apply_ruleset_owner.go, cli/lib/nftban/**/*.sh, build/fhs-spec.yaml"
# meta:inventory.binaries="bash,awk,grep,find,mktemp,cp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
# Usage:  check-nft-script-root-dir.sh [--root DIR]   # source tree (default: this repo)
#         check-nft-script-root-dir.sh --selftest      # every check fails on a planted violation
# Exit:   0 PASS · 1 violations · 2 NOT_EXECUTED (input missing)
set -Eeuo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# code FILE : the file with comment lines (shell #, Go //) blanked, so line numbers stay true.
code() { awk '{ l = $0; sub(/^[ \t]+/, "", l); print (l ~ /^(#|\/\/)/) ? "" : $0 }' "$1"; }
# has FILE ERE : the code of FILE matches. Captured first: `code | grep -q` would kill the
# writer with SIGPIPE on an early match, and pipefail would turn the match into a failure.
has() { local c; c=$(code "$1"); grep -qE -- "$2" <<<"$c"; }

run_checks() {   # run_checks REPO -> prints FAIL lines, returns 1 on any
    local R=$1 v=0 f out
    local CLI="$R/internal/setsync/nft_cli.go" ELEM="$R/internal/setsync/nft_elements.go"
    local H="$R/cmd/nftband/daemon_handlers_elements.go" OWN="$R/cmd/nftband/daemon_apply_ruleset_owner.go"
    local SPEC="$R/build/fhs-spec.yaml"
    for f in "$CLI" "$ELEM" "$H" "$OWN" "$SPEC"; do
        [[ -r "$f" ]] || { echo "NOT_EXECUTED: missing $f"; return 2; }
    done

    # 1. setsync scripts: root-only directory
    has "$CLI" '^[[:space:]]*var scriptTempDir = "/run/nftban-writers"[[:space:]]*$' \
        || { echo "FAIL [SETSYNC_DIR] $CLI: scriptTempDir must be \"/run/nftban-writers\""; v=1; }
    out=$(for f in "$R"/internal/*/*.go "$R"/cmd/*/*.go; do
              [[ "$f" == *_test.go ]] && continue
              code "$f" | grep -nE 'CreateTemp\("/run/nftban"|CreateTemp\(runDir|"/run/nftban/[^"]*\.nft"' | sed "s|^|${f#"$R"/}:|" || true
          done)
    [[ -z "$out" ]] || { echo "FAIL [GO_NFT_IN_RUNDIR] $out"; v=1; }
    # 1b. v1.241 D21: no nft script in world-writable /tmp (fixed name, or the default temp dir)
    out=$(find "$R/internal" "$R/cmd" -name '*.go' ! -name '*_test.go' -print0 2>/dev/null \
          | while IFS= read -r -d '' f; do
              code "$f" | grep -nE '"/tmp/[^"]*\.nft"|CreateTemp\((""|os\.TempDir\(\))[^)]*\.nft' | sed "s|^|${f#"$R"/}:|" || true
            done)
    [[ -z "$out" ]] || { echo "FAIL [GO_NFT_IN_TMP] $out"; v=1; }

    # 2. apply_ruleset: no run-dir root, no owner exception, no re-open by name, content to nft
    has "$OWN" 'serviceAccountUID|runRoot' \
        && { echo "FAIL [APPLY_OWNER_EXCEPTION] $OWN still has the service-account / run-root exception"; v=1; }
    has "$OWN" 'func verifyApplyRulesetFile\(absPath, root string\) \(\[\]byte, error\)' \
        || { echo "FAIL [APPLY_VERIFY_CONTENT] $OWN: verifyApplyRulesetFile must return the content read from the verified descriptor"; v=1; }
    local hb
    hb=$(code "$H" | awk '/^func \(d \*Daemon\) (handleApplyRulesetRequest|applyRulesetFile)\(/ { p = 1 } p { print } p && /^}/ { p = 0 }')
    grep -qE 'runDir' <<<"$hb" \
        && { echo "FAIL [APPLY_RUNDIR_ROOT] $H: apply_ruleset must not accept the run directory as a root"; v=1; }
    grep -qE 'applyRulesetEnforcementElementAdd\(absPath\)|os\.Open\(|os\.ReadFile\(' <<<"$hb" \
        && { echo "FAIL [APPLY_REOPEN] $H: apply_ruleset re-opens the file by name after the check"; v=1; }
    grep -qE 'Content:[[:space:]]+content' <<<"$hb" \
        || { echo "FAIL [APPLY_CONTENT] $H: ApplyRuleset must be given the verified Content"; v=1; }
    has "$H" '^var applyRulesetWritersDir = "/run/nftban-writers"' \
        || { echo "FAIL [APPLY_WRITERS_ROOT] $H: applyRulesetWritersDir must be \"/run/nftban-writers\""; v=1; }

    # 3. shell producers
    out=$(find "$R/cli/lib/nftban" -name '*.sh' ! -path '*/tests/*' -print0 \
          | while IFS= read -r -d '' f; do
              code "$f" | grep -nE 'mktemp[^)]*(NFTBAN_RUN_DIR|/run/nftban[}/])[^)]*\.nft|NFTBAN_FEEDS_CACHE_DIR[^ ]*/feeds(\.nft|_ipv[46])' \
                  | sed "s|^|${f#"$R"/}:|" || true
            done)
    [[ -z "$out" ]] || { echo "FAIL [SHELL_NFT_IN_SERVICE_DIR] $out"; v=1; }

    # 4. the directory itself (fhs-spec)
    awk '/^    - path: \/run\/nftban-writers$/ { p = 1; next } p && /^    - path:/ { exit }
         p && /mode: "2710"/ { m = 1 } p && /owner: root$/ { o = 1 } p && /group: nftban$/ { g = 1 }
         END { exit !(m && o && g) }' "$SPEC" \
        || { echo "FAIL [WRITERS_DIR_SPEC] $SPEC: /run/nftban-writers must be 2710 root:nftban"; v=1; }
    return $v
}

if [[ "${1:-}" == --selftest ]]; then
    T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
    rc=0
    run_checks "$ROOT" >/dev/null || { echo "SELFTEST: the clean tree does not pass"; exit 1; }
    plant() {   # plant NAME FILE SED-EXPR -> the check must FAIL with NAME
        local name=$1 file=$2 expr=$3 out
        rm -rf "$T/r"; mkdir -p "$T/r"
        (cd "$ROOT" && cp --parents internal/setsync/nft_cli.go internal/setsync/nft_elements.go \
            cmd/nftband/daemon_handlers_elements.go cmd/nftband/daemon_apply_ruleset_owner.go build/fhs-spec.yaml "$T/r/")
        mkdir -p "$T/r/cli/lib/nftban/core"
        [[ -e "$T/r/$file" ]] || { mkdir -p "$T/r/$(dirname "$file")"; echo ":" > "$T/r/$file"; }
        sed -i -e "$expr" "$T/r/$file"
        out=$(run_checks "$T/r" 2>&1) && { echo "SELFTEST FAIL: $name not detected"; rc=1; return; }
        if grep -q "\[$name\]" <<<"$out"; then echo "SELFTEST ok: $name"; else echo "SELFTEST FAIL: $name: $out"; rc=1; fi
    }
    plant SETSYNC_DIR internal/setsync/nft_cli.go 's|^var scriptTempDir = "/run/nftban-writers"|var scriptTempDir = "/run/nftban"|'
    plant GO_NFT_IN_RUNDIR internal/setsync/nft_elements.go 's|CreateTemp(scriptTempDir, "nftban-elemrepl|CreateTemp("/run/nftban", "nftban-elemrepl|'
    plant GO_NFT_IN_TMP internal/installer/switchop/planted.go '1i tmpPath := "/tmp/.nftban-emergency-ssh.nft"'
    plant GO_NFT_IN_TMP internal/installer/executor/planted.go '1i tmp, err := os.CreateTemp("", "nftban-check-*.nft")'
    plant GO_NFT_IN_TMP cmd/nftban-installer/planted.go '1i f, _ := os.CreateTemp(os.TempDir(), "x-*.nft")'
    plant APPLY_OWNER_EXCEPTION cmd/nftband/daemon_apply_ruleset_owner.go 's|if int(st.Uid) != applyRulesetOwnerUID {|if int(st.Uid) != applyRulesetOwnerUID \&\& int64(st.Uid) != int64(serviceAccountUID) {|'
    plant APPLY_VERIFY_CONTENT cmd/nftband/daemon_apply_ruleset_owner.go 's|func verifyApplyRulesetFile(absPath, root string) (\[\]byte, error)|func verifyApplyRulesetFile(absPath, root string) error|'
    plant APPLY_RUNDIR_ROOT cmd/nftband/daemon_handlers_elements.go 's|_, configDir, dataDir, _ := getDaemonPaths()|runDir, configDir, dataDir, _ := getDaemonPaths(); _ = runDir|'
    plant APPLY_REOPEN cmd/nftband/daemon_handlers_elements.go 's|applyRulesetEnforcementElementAddFrom(bytes.NewReader(content))|applyRulesetEnforcementElementAdd(absPath)|'
    plant APPLY_CONTENT cmd/nftband/daemon_handlers_elements.go 's|Content:  content,|Content:  nil,|'
    plant APPLY_WRITERS_ROOT cmd/nftband/daemon_handlers_elements.go 's|^var applyRulesetWritersDir = "/run/nftban-writers"|var applyRulesetWritersDir = "/run/nftban"|'
    # shellcheck disable=SC2016  # literal shell text planted into a file
    plant SHELL_NFT_IN_SERVICE_DIR cli/lib/nftban/core/planted.sh '1i f=$(mktemp "${NFTBAN_RUN_DIR:-/run/nftban}/x_XXXXXX.nft")'
    # shellcheck disable=SC2016
    plant SHELL_NFT_IN_SERVICE_DIR cli/lib/nftban/core/planted.sh '1i local nft_file="${NFTBAN_FEEDS_CACHE_DIR}/feeds.nft"'
    plant WRITERS_DIR_SPEC build/fhs-spec.yaml '/^    - path: \/run\/nftban-writers$/,/created_by/ s|mode: "2710"|mode: "2775"|'
    exit $rc
fi

if [[ "${1:-}" == --root ]]; then ROOT=$(cd "$2" && pwd); fi
rc=0; run_checks "$ROOT" || rc=$?
if [[ $rc -eq 0 ]]; then echo "PASS: nft scripts and fragments root loads are produced in a root-only directory; apply_ruleset applies verified content"; fi
exit $rc
