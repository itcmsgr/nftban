#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.240 — restorecon in the firewall publish never inherits a lock fd
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="restorecon_no_lock_fd_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-05"
# meta:description="BUG-RPM-POST-RESTORECON-INHERITS-NFT-OPERATIONS-LOCK-FD: `firewall rebuild` holds nft_operations.lock on fd 8 (opened >>) and publishes the rendered ruleset through _firewall_publish_conf, whose restorecon (setfiles_t) inherited the descriptor: SELinux `denied { append }` on nftban_var_run_t during the v1.239.1 RC upgrade. Sources the REAL cmd_firewall.sh, holds a sandbox lock on fd 8 and on an auto-allocated fd, and calls _firewall_publish_conf with PATH shims (selinuxenabled 0, semodule empty, restorecon records its own /proc fd table). Asserts: restorecon ran on the final path, saw no lock descriptor, and the caller still holds both locks afterwards. Sandbox only; no SELinux, no nft."
# meta:input="cli/lib/nftban/cli/cmd_firewall.sh"
# meta:output="PASS/FAIL per assertion; nonzero on any FAIL"
# meta:depends="bash,readlink,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,readlink,mktemp"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,PATH"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="restorecon_no_lock_fd_v1240_test"
# meta:ta.owner="core"
# meta:ta.module="firewall"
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
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
CMD="$ROOT/cli/lib/nftban/cli/cmd_firewall.sh"
P=0; F=0; ok(){ P=$((P+1)); echo "  PASS: $1"; }; no(){ F=$((F+1)); echo "  FAIL: $1"; }

SB=$(mktemp -d) || exit 1
trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin" "$SB/lib" "$SB/conf"
export NFTBAN_LIB_DIR="$SB/lib" NFTBAN_CONFIG_DIR="$SB/conf"

cat > "$SB/bin/selinuxenabled" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$SB/bin/semodule" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$SB/bin/restorecon" <<EOF
#!/bin/bash
for f in /proc/\$\$/fd/*; do readlink "\$f"; done > "$SB/restorecon.fds" 2>/dev/null
printf '%s\n' "\$*" > "$SB/restorecon.args"
exit 0
EOF
# v1.241 row 1307: publish always checks the type when SELinux is enabled. Give the
# sandbox a consistent labelled host (expected type == actual type).
cat > "$SB/bin/matchpathcon" <<'EOF'
#!/bin/sh
echo "system_u:object_r:nftban_nftables_conf_t:s0"
EOF
cat > "$SB/bin/stat" <<'EOF'
#!/bin/bash
if [[ "$1" == "-c" && "$2" == "%C" ]]; then echo "system_u:object_r:nftban_nftables_conf_t:s0"; exit 0; fi
exec /usr/bin/stat "$@"
EOF
chmod 755 "$SB/bin/"*
export PATH="$SB/bin:$PATH"

# cmd_firewall.sh only defines functions at top level.
# shellcheck source=/dev/null
source "$CMD" >/dev/null 2>&1
set +e
declare -F _firewall_publish_conf >/dev/null || { no "_firewall_publish_conf not loaded"; echo "Results: $P passed, $F failed"; exit 1; }

LOCK="$SB/nft_operations.lock"
PLAN_LOCK="$SB/plan.lock"
exec 8>>"$LOCK"
exec {plan_fd}>>"$PLAN_LOCK"
printf 'table ip nftban {}\n' > "$SB/conf/out.nft.tmp"

_firewall_publish_conf "$SB/conf/out.nft.tmp" "$SB/conf/out.nft"; rc=$?

[[ $rc -eq 0 ]] && ok "publish rc 0" || no "publish rc $rc"
[[ -f "$SB/conf/out.nft" ]] && ok "file published" || no "file not published"
if [[ -f "$SB/restorecon.args" ]] && [[ "$(<"$SB/restorecon.args")" == *"$SB/conf/out.nft"* ]]; then
    ok "restorecon ran on the final path"
else
    no "restorecon did not run on the final path"
fi
fds=$(cat "$SB/restorecon.fds" 2>/dev/null) || fds=""
if [[ "$fds" == *"$LOCK"* ]]; then
    no "restorecon inherited the rebuild lock (fd 8): $LOCK"
else
    ok "restorecon did not inherit the rebuild lock (fd 8)"
fi
if [[ "$fds" == *"$PLAN_LOCK"* ]]; then
    no "restorecon inherited the auto-allocated plan lock (fd $plan_fd)"
else
    ok "restorecon did not inherit the auto-allocated plan lock"
fi
[[ "$(readlink "/proc/$$/fd/8" 2>/dev/null)" == "$LOCK" ]] && ok "caller still holds fd 8" || no "caller lost fd 8"
[[ "$(readlink "/proc/$$/fd/$plan_fd" 2>/dev/null)" == "$PLAN_LOCK" ]] && ok "caller still holds the plan lock fd" || no "caller lost the plan lock fd"
exec 8>&-
exec {plan_fd}>&-

echo
echo "Results: $P passed, $F failed"
[[ $F -eq 0 ]]
