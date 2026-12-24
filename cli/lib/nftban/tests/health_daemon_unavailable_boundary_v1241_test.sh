#!/usr/bin/env bash
# =============================================================================
# NFTBan - harness boundary of health_daemon_unavailable_v1240_test (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="health_daemon_unavailable_boundary_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-15"
# meta:description="Negative arms for the harness boundary of health_daemon_unavailable_v1240_test.sh. On 2026-12-15 a run of that test from a tree whose bin was linked to an installed tree overwrote the installed nftban-validate with its stub (cp -a keeps symlinks; cat > follows them). The test is copied into a scratch tree (cli/lib/nftban/tests/) whose lib carries (1) bin -> a scratch target directory, (2) a real bin/ with nftban-validate -> a scratch target file; (3) a real bin/ whose nftban-validate is a hardlink of the target file; each run must refuse with 'FAIL: harness:' and a non-zero exit, and the target's sha256 must be unchanged. Control: a scratch tree with a real bin/ and a real file passes the boundary (the run gets past it and fails later only because the scratch lib has no cmd_health.sh). Everything is inside a mktemp directory; nothing installed is read or written."
# meta:inventory.files="health_daemon_unavailable_boundary_v1241_test.sh,health_daemon_unavailable_v1240_test.sh"
# meta:inventory.binaries="bash,sha256sum,realpath"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="health_daemon_unavailable_boundary_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="health"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUBJECT="$SCRIPT_DIR/health_daemon_unavailable_v1240_test.sh"
[[ -f "$SUBJECT" ]] || { echo "FAIL: subject not found: $SUBJECT"; exit 1; }
FAILS=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAILS=$((FAILS+1)); }

S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
mkdir -p "$S/target"
printf '#!/bin/sh\necho installed-validator\n' > "$S/target/nftban-validate"
chmod 0755 "$S/target/nftban-validate"
sha() { sha256sum "$S/target/nftban-validate" | cut -d' ' -f1; }

# tree <name>: scratch repo layout cli/lib/nftban/{tests,bin}; prints the lib path
tree() {
    local lib="$S/$1/cli/lib/nftban"
    mkdir -p "$lib/tests"
    cp "$SUBJECT" "$lib/tests/"
    printf '%s' "$lib"
}
run_subject() { bash "$1/tests/health_daemon_unavailable_v1240_test.sh" > "$S/out" 2>&1; echo $?; }

# Arm 1: bin is a symlink to the "installed" directory
lib="$(tree arm1)"; ln -s "$S/target" "$lib/bin"
before="$(sha)"; rc="$(run_subject "$lib")"; after="$(sha)"
if [[ "$rc" != 0 ]] && grep -q 'FAIL: harness: .*lib/bin is a symlink' "$S/out" && [[ "$before" == "$after" ]]; then
    pass "bin -> outside directory: refused (rc=$rc), target sha unchanged ${after:0:12}"
else
    fail "bin symlink: rc=$rc sha $before -> $after: $(head -3 "$S/out")"
fi

# Arm 2: real bin/, but bin/nftban-validate is a symlink to the "installed" binary
lib="$(tree arm2)"; mkdir -p "$lib/bin"; ln -s "$S/target/nftban-validate" "$lib/bin/nftban-validate"
before="$(sha)"; rc="$(run_subject "$lib")"; after="$(sha)"
if [[ "$rc" != 0 ]] && grep -q 'FAIL: harness: .*nftban-validate is a symlink' "$S/out" && [[ "$before" == "$after" ]]; then
    pass "bin/nftban-validate -> outside file: refused (rc=$rc), target sha unchanged ${after:0:12}"
else
    fail "file symlink: rc=$rc sha $before -> $after: $(head -3 "$S/out")"
fi

# Arm 3: real bin/ whose nftban-validate is a HARDLINK of the "installed" binary. cp -a does
# not carry a link whose other name is outside the copied tree, and the stub is renamed into
# place, so the target must stay byte-identical either way.
lib="$(tree arm3)"; mkdir -p "$lib/bin"; ln "$S/target/nftban-validate" "$lib/bin/nftban-validate"
before="$(sha)"; links="$(stat -c %h "$S/target/nftban-validate")"; rc="$(run_subject "$lib")"; after="$(sha)"
if [[ "$links" == 2 && "$before" == "$after" ]]; then
    pass "bin/nftban-validate hardlinked to the target (links=$links): target sha unchanged ${after:0:12}"
else
    fail "hardlink: links=$links rc=$rc sha $before -> $after: $(head -3 "$S/out")"
fi
rm -f "$lib/bin/nftban-validate"

# Control: real bin/ and real file pass the boundary (no 'FAIL: harness:'); the run then
# fails later only because this scratch lib has no cmd_health.sh.
lib="$(tree ctl)"; mkdir -p "$lib/bin"; printf '#!/bin/sh\n' > "$lib/bin/nftban-validate"
before="$(sha)"; rc="$(run_subject "$lib")"; after="$(sha)"
if ! grep -q 'FAIL: harness:' "$S/out" && grep -q 'FAIL: no Daemon line' "$S/out" && [[ "$before" == "$after" ]]; then
    pass "control: real bin/ passes the boundary (later 'no Daemon line' is the expected scratch-tree failure)"
else
    fail "control: rc=$rc $(head -3 "$S/out")"
fi

echo "=== health_daemon_unavailable_boundary: FAILS=$FAILS ==="
[[ $FAILS -eq 0 ]]
