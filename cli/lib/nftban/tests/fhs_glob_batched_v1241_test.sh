#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 the permission policy for file patterns stays fast on a host with history
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="fhs_glob_batched_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="v1.241: the generated FHS policy checked each file of a pattern in a shell loop with several processes per file. With a week of recorder snapshots (about 10000 files) the upgrade step passed its 30 s limit and each maintenance pass took minutes. G: _nftban_fhs_glob handles 10000 correct files with a handful of processes, changes only what differs, removes a link without touching its target, leaves other names and hidden files alone, and changes nothing when the parent directory is not root's. S: with a read-only /etc the suricata step names the command and does not fail; otherwise it removes the membership as before. Hermetic: temp dir, own account, stubs."
# meta:input="cli/lib/nftban/setup/fhs-state-policy.sh,cli/lib/nftban/core/nftban_permissions.sh (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,find,stat,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,find,stat,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="fhs_glob_batched_v1241_test"
# meta:ta.owner="cli"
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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf -- "$W"' EXIT
O=$(id -un); G=$(id -gn); D="$W/snap"; mkdir "$D"
source "$LIB/setup/fhs-state-policy.sh"
declare -F _nftban_fhs_glob >/dev/null || { echo "  ✗ _nftban_fhs_glob is missing"; echo "PASS=0 FAIL=1"; exit 1; }
CLOSED=0; _nftban_fhs_parent_root_closed() { return $CLOSED; }   # the temp dir is not root's

echo "=== G. files of a pattern ==="
( cd "$D" && umask 027 && for ((i=0; i<10000; i++)); do : > "s$i.json"; done )
n=0; stat() { n=$((n+1)); command stat "$@"; }; chmod() { n=$((n+1)); command chmod "$@"; }
SECONDS=0; _nftban_fhs_glob "$O" "$G" 0640 "$D" '*.json'
if (( SECONDS < 10 && n == 0 )); then ok "G1 10000 correct files: ${SECONDS}s, no process per file"; else no "G1 10000 files" "${SECONDS}s, $n calls"; fi
unset -f stat chmod
chmod 0666 "$D/s1.json" "$D/s2.json"; : > "$D/other.txt"; : > "$D/.hidden.json"; chmod 0666 "$D/other.txt" "$D/.hidden.json"
: > "$W/target"; chmod 0666 "$W/target"; ln -s "$W/target" "$D/link.json"
before=$(stat -c %z "$D/s3.json")
CLOSED=1; err=$(_nftban_fhs_glob "$O" "$G" 0640 "$D" '*.json' 2>&1); CLOSED=0
if [[ "$err" == *"skipped"* && "$(stat -c %a "$D/s1.json")" == 666 && -L "$D/link.json" ]]; then ok "G2 parent not root's: nothing is changed, and it says so"; else no "G2 parent" "$err"; fi
err=$(_nftban_fhs_glob "$O" "$G" 0640 "$D" '*.json' 2>&1)
if [[ "$(stat -c %a "$D/s1.json" "$D/s2.json" | sort -u)" == 640 && "$(stat -c %z "$D/s3.json")" == "$before" ]]; then ok "G3 only the files that differ are changed"; else no "G3 differing files"; fi
if [[ ! -e "$D/link.json" && ! -L "$D/link.json" && "$(stat -c %a "$W/target")" == 666 && "$err" == *"removed symlink"* ]]; then ok "G4 a link is removed, its target is not touched"; else no "G4 link" "$err"; fi
if [[ "$(stat -c %a "$D/other.txt" "$D/.hidden.json" | sort -u)" == 666 ]]; then ok "G5 other names and hidden files are left alone"; else no "G5 other names"; fi
if _nftban_fhs_glob "$O" "$G" 0640 "$W/missing" '*.json'; then ok "G6 a missing directory is not an error"; else no "G6 missing directory"; fi

echo "=== S. suricata membership in the maintenance unit ==="
sur() { # sur <0 = /etc read-only, 1 = writable>
    env -i PATH=/usr/bin:/bin RO="$1" NFTBAN_LIB_DIR="$LIB" NFTBAN_LOG_DIR="$W" bash -c '
        source "$1/core/nftban_permissions.sh" >/dev/null 2>&1; set +eu
        id() { [[ "$1" == -nG ]] && echo "suricata nftban"; return 0; }
        setfacl() { :; }; getfacl() { echo "user:suricata:--x"; }; getent() { echo "nftban:x:990:"; }; systemctl() { echo 0; }
        perms_run() { local IFS=" "; echo "RUN $*" >&2; }; perms_warn() { echo "WARN $*"; }; perms_say() { :; }
        _perms_etc_readonly() { return "$RO"; }
        perms_enforce_suricata_identity; echo "rc=$?"' _ "$LIB" "$W" 2>&1
}
r=$(sur 0); if [[ "$r" == *"WARN"*"nftban permissions enforce"*"rc=0"* && "$r" != *RUN* ]]; then ok "S1 /etc read-only: the command is named, no failure"; else no "S1 read-only" "$r"; fi
r=$(sur 1); if [[ "$r" == *"RUN gpasswd -d suricata nftban"* || "$r" == "rc=0" ]] && [[ "$r" != *WARN* && "$r" == *"rc=0" ]]; then ok "S2 /etc writable: removed as before"; else no "S2 writable" "$r"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
(( FAIL == 0 ))
