#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 IFS sweep (update): space-separated input under IFS=$'\n\t'
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_immut_ifs_split_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 IFS sweep (#1760 class), update. lib/nftban_immutable_owned.sh is sourced by the CLI update/repair paths (IFS=$'\n\t', no space) and inlined into the DEB/RPM maintainer scripts (POSIX sh, default IFS). Under the CLI IFS the REAL _nftban_immut_candidates printed its space-separated list as ONE line, so every candidate loop saw one non-existent path. C: the REAL nftban_immut_unlock_owned over two sandbox candidates that a stub lsattr reports as +i, with no ownership record, must report NOT_PROVEN for each (old code: nothing). D: the default list yields two candidates. P: under sh (default IFS) the same two. Stub lsattr/chattr in a sandbox; no attribute change."
# meta:input="cli/lib/nftban/lib/nftban_immutable_owned.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,sh,mktemp,stat,awk"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sh,mktemp,stat,awk"
# meta:inventory.env_vars="NFTBAN_IMMUT_CANDIDATES,NFTBAN_IMMUT_RECORD,NFTBAN_IMMUT_INSTALLER_LOG"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_immut_ifs_split_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="update"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf -- "$W"' EXIT
mkdir -p "$W/bin"; : > "$W/a.conf"; : > "$W/b.sh"
printf '#!/bin/sh\nprintf -- "----i---------e----- %%s\\n" "$2"\n' > "$W/bin/lsattr"
printf '#!/bin/sh\necho "chattr $*" >> "%s/chattr.calls"\n' "$W" > "$W/bin/chattr"
chmod +x "$W/bin/lsattr" "$W/bin/chattr"
LIB="$LIBDIR/lib/nftban_immutable_owned.sh"
strict() { # strict <code> : run under the CLI IFS with the library sourced
    env PATH="$W/bin:$PATH" NFTBAN_IMMUT_RECORD="$W/rec" NFTBAN_IMMUT_INSTALLER_LOG="$W/none.log" \
        ${CANDS:+NFTBAN_IMMUT_CANDIDATES="$CANDS"} LIB="$LIB" bash -c '
        IFS=$'"'"'\n\t'"'"'; . "$LIB" >/dev/null 2>&1 || { echo SOURCE-FAILED; exit 0; }
        IFS=$'"'"'\n\t'"'"'; '"$1" 2>&1
}

echo "=== C. nftban_immut_unlock_owned under IFS=\$'\\n\\t' ==="
r=$(CANDS="$W/a.conf $W/b.sh" strict 'nftban_immut_unlock_owned')
[[ "$r" == "NOT_PROVEN $W/a.conf"$'\n'"NOT_PROVEN $W/b.sh" ]] && ok "each +i candidate reported NOT_PROVEN (left untouched)" || no "unlock_owned candidates" "[$(tr '\n' '|' <<<"$r")]"
[[ ! -e "$W/chattr.calls" ]] && ok "(negative) no chattr without proven ownership" || no "chattr was called" "$(cat "$W/chattr.calls")"

echo "=== D. default candidate list under IFS=\$'\\n\\t' ==="
r=$(CANDS="" strict 'n=0; for f in $(_nftban_immut_candidates); do n=$((n+1)); echo "$f"; done; echo "n=$n"')
[[ "$r" == "/etc/nftban/nftban.conf"$'\n'"/usr/lib/nftban/lib/nft_schema.sh"$'\n'"n=2" ]] && ok "two default candidates" || no "default list" "[$(tr '\n' '|' <<<"$r")]"

echo "=== G. a candidate is never glob-expanded and no IFS is assigned ==="
: > "$W/g1.x"; : > "$W/g2.x"
r=$(CANDS="$W/*.x $W/a.conf" strict '_nftban_immut_candidates | while IFS= read -r f; do echo "$f"; done' | grep -c -- '\.x$')
[[ "$r" == "1" ]] && ok "'$W/*.x' stays one literal candidate" || no "glob expanded" "count=$r"
r=$(sed -n '/^_nftban_immut_candidates()/,/^}/p' "$LIB" | sed 's/#.*//' | grep -c 'IFS=')
[[ "$r" == "0" ]] && ok "candidates assigns no IFS" || no "candidates assigns IFS" "lines=$r"

echo "=== P. POSIX sh (maintainer scripts), default IFS ==="
r=$(LIB="$LIB" sh -c '. "$LIB" >/dev/null 2>&1; n=0; for f in $(_nftban_immut_candidates); do n=$((n+1)); done; echo "n=$n"' 2>&1)
[[ "$r" == "n=2" ]] && ok "sh: two default candidates" || no "sh list" "[$r]"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
