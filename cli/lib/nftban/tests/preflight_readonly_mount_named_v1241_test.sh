#!/usr/bin/env bash
# =============================================================================
# NFTBan - update preflight names a read-only mount (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="preflight_readonly_mount_named_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="BUG-UPDATE-WRITE-DENIED-MESSAGE-SAYS-NOT-READONLY-MOUNT: nftban_fs_preflight read `findmnt -no TARGET,OPTIONS` with a plain `read`; findmnt separates columns with spaces, so under the CLI's IFS=$'\\n\\t' the options were never parsed and a read-only mount (systemd ProtectSystem=strict in nftban-update-apply.service, measured on EL9 and Debian 13) was reported as 'WRITE-DENIED ... not a read-only mount'. Drives the REAL cli/lib/nftban/lib/nftban_immutable_owned.sh under IFS=$'\\n\\t' with a findmnt stub that pads its columns like the real one, over a root-owned sandbox directory the test user cannot write. T1 read-only mount: BLOCKED READ-ONLY naming the read-only mount and its likely origin, no WRITE-DENIED. T2 read-write mount, no write permission: BLOCKED WRITE-DENIED '... not a read-only mount: permission, ACL ...'. T3 findmnt gives nothing: UNMEASURED and a WRITE-DENIED that does not claim the mount is read-write. T4 the operator report names the ProtectSystem case. Must run as a non-root user (the CI runner; on a lab: runuser -u nobody). Temp files only, no system change."
# meta:input="cli/lib/nftban/lib/nftban_immutable_owned.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,grep,rm,chmod"
# meta:inventory.files="cli/lib/nftban/lib/nftban_immutable_owned.sh"
# meta:inventory.binaries="bash,mktemp,grep,rm,chmod"
# meta:inventory.env_vars="PATH,IFS"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="preflight_readonly_mount_named_v1241_test"
# meta:ta.owner="update"
# meta:ta.module="immutable-lifecycle"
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

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBF="$(cd "$HERE/.." && pwd)/lib/nftban_immutable_owned.sh"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

if [[ $(id -u) -eq 0 ]]; then
    echo "SKIP: needs a non-root user (root can write the sandbox directory)"; exit 0
fi
T=$(mktemp -d); trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/ro"; chmod 0555 "$T/ro"     # the test user cannot write here
# findmnt stub: prints "$FM_LINE" (real findmnt pads TARGET with spaces before OPTIONS)
cat > "$T/bin/findmnt" <<'EOF'
#!/bin/sh
[ -n "${FM_LINE:-}" ] && printf '%s\n' "$FM_LINE"
exit 0
EOF
chmod +x "$T/bin/findmnt"

run_pf() {   # run_pf FINDMNT-LINE -> preflight output for one payload path under $T/ro
    FM_LINE="$1" PATH="$T/bin:$PATH" LIBF="$LIBF" P="$T/ro/payload.file" bash -c '
        IFS=$'"'"'\n\t'"'"'          # the CLI IFS (strict.sh)
        . "$LIBF"
        printf "%s\n" "$P" | nftban_fs_preflight /dev/null
        echo "rc=$?"
    ' 2>&1
}

echo "T1: read-only mount (ProtectSystem-style), CLI IFS"
out=$(run_pf "/      ro,relatime,seclabel")
if [[ "$out" == *"BLOCKED READ-ONLY dir $T/ro (read-only mount /: ro,relatime,seclabel; systemd ProtectSystem="* ]]; then
    ok "T1 named as a read-only mount with its likely origin"
else no "T1 not named READ-ONLY: [$out]"; fi
if [[ "$out" != *WRITE-DENIED* ]]; then ok "T1 no WRITE-DENIED"; else no "T1 still WRITE-DENIED: [$out]"; fi

echo "T2: read-write mount, no write permission"
out=$(run_pf "/      rw,relatime")
if [[ "$out" == *"BLOCKED WRITE-DENIED dir $T/ro (no immutable flag and not a read-only mount: permission, ACL"* && "$out" != *READ-ONLY* ]]; then
    ok "T2 WRITE-DENIED, mount measured read-write"
else no "T2: [$out]"; fi

echo "T3: mount options not measurable"
out=$(run_pf "")
if [[ "$out" == *"UNMEASURED mount options for $T/ro"* && "$out" == *"mount options not measured, so a read-only mount is not ruled out"* ]]; then
    ok "T3 UNMEASURED, and WRITE-DENIED does not claim the mount is read-write"
else no "T3: [$out]"; fi

echo "T4: operator report"
rep=$(bash -c '. "'"$LIBF"'"; nftban_fs_preflight_report' 2>&1)
if [[ "$rep" == *"systemd ProtectSystem="* && "$rep" == *"run the update outside that unit"* ]]; then
    ok "T4 report names the ProtectSystem case"
else no "T4: [$rep]"; fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
