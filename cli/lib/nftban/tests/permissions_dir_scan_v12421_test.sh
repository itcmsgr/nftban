#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242.1 Directories that are right start no process
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="permissions_dir_scan_v12421_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-30"
# meta:description="v1.242.1. The maintenance run walked every directory of the specification twice with several processes each. The REAL _perms_dirs_scan, _perms_dir_right and _perms_fix_dir, the directory loop of helpers/autoheal.sh and perms_enforce_from_fhs_spec run on a temp tree. A right directory is answered from one stat; a missing, different, linked or replaced one, a link anywhere above it, a file at the name and an unusual path go to the safe walk, with the same end state and the same report as the walk alone. The number of stat processes does not grow with the number of right directories. Hermetic: temp tree and a counting stat."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,sed,stat,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,sed,stat,mktemp"
# meta:inventory.env_vars="NFTBAN_TEST_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="permissions_dir_scan_v12421_test"
# meta:ta.owner="core"
# meta:ta.module="permissions"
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
R="${NFTBAN_TEST_ROOT:-$(cd "$HERE/../../../.." && pwd)}"
L="$R/cli/lib/nftban"
W="$(mktemp -d)" || exit 1
trap 'rm -rf -- "$W"' EXIT
P=0; F=0
ok(){ P=$((P+1)); echo "  [PASS] $1"; }
no(){ F=$((F+1)); echo "  [FAIL] $1"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1 (got '$2', want '$3')"; fi; }
has(){ if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1 (no '$3' in: ${2:0:300})"; fi; }
fn(){ sed -n "/^$2() *[{(]/,/^[})]/p" "$1"; }
PM="$L/core/nftban_permissions.sh"; ME="$(id -un)"; GR="$(id -gn)"; REAL="$(command -v stat)"
mkdir -p "$W/bin"; printf '#!/bin/sh\necho x >> "%s/n"\nexec %s "$@"\n' "$W" "$REAL" > "$W/bin/stat"; chmod 755 "$W/bin/stat"
export PATH="$W/bin:$PATH"
PRE="set -Eeuo pipefail; IFS=$'\n\t'; $(grep '^declare -gA _PERMS_DIR_SEEN' "$PM"); $(fn "$PM" _perms_fix_dir); $(fn "$PM" _perms_dirs_scan); $(fn "$PM" _perms_dir_right); perms_log_audit(){ :; }; perms_say(){ echo \"\$*\"; }; perms_not_applied(){ echo \"NOT \$2: \$4\"; }; $(fn "$PM" perms_fix_dir); $(fn "$PM" perms_enforce_from_fhs_spec)"
LOOP="$(sed -n '/^fixed_dirs=0/,/^log_info "Permission fixes complete/p' "$L/helpers/autoheal.sh" | sed '/^source .*nftban_permissions.sh/d')"
N="$W/t/nftban"
spec(){ echo "declare -gA NFTBAN_FHS_DIRECTORIES=()"; local d; for d in "$@"; do echo "NFTBAN_FHS_DIRECTORIES['$d']='0750|$ME|$GR|x'"; done; }
heal(){ bash -c "$PRE; log_info(){ echo \"I \$*\"; }; log_warn(){ echo \"W \$*\"; }; $(spec "$@"); $LOOP" 2>&1; }
enf(){ bash -c "$PRE; $(spec "$@"); rc=0; perms_enforce_from_fhs_spec || rc=\$?; echo rc=\$rc" 2>&1; }
right(){ bash -c "$PRE; _perms_dirs_scan '$1'; if _perms_dir_right '$1' '$ME:$GR' ${2:-0750}; then echo right; else echo walk; fi" 2>&1; }
tree(){ rm -rf "$W/t" "$W/out"; mkdir -p "$N/a/b/c" "$W/out/b"; chmod 0750 "$N" "$N/a" "$N/a/b" "$N/a/b/c"; chmod 0711 "$W/out" "$W/out/b"; }

echo "== 1. what the scan answers"
tree; is "right owner and mode" "$(right "$N/a/b")" right
is "mode without the leading zero" "$(right "$N/a/b" 750)" right
is "a special bit in the specification that is not there" "$(right "$N/a/b" 2750)" walk
chmod 2750 "$N/a/b"; is "a special bit that the specification has" "$(right "$N/a/b" 2750)" right
is "a special bit that the specification does not have" "$(right "$N/a/b")" walk
tree; chmod 0700 "$N/a/b"; is "wrong mode" "$(right "$N/a/b")" walk
tree; rm -rf "$N/a/b"; is "missing" "$(right "$N/a/b")" walk
tree; rm -rf "$N/a/b"; echo f > "$N/a/b"; chmod 0750 "$N/a/b"; is "a file at the name" "$(right "$N/a/b")" walk
tree; rm -rf "$N/a/b"; ln -s "$W/out/b" "$N/a/b"; chmod 0750 "$W/out/b"; is "a link at the name, target with the right mode" "$(right "$N/a/b")" walk
tree; chmod 0750 "$W/out/b"; rm -rf "$N/a"; ln -s "$W/out" "$N/a"; is "a link at the parent, target with the right mode" "$(right "$N/a/b")" walk
tree; mv "$N" "$W/t/real"; ln -s "$W/t/real" "$N"; is "a link at the first nftban directory" "$(right "$N/a/b")" walk
tree; for p in "$N//a/b" "$N/./a/b" "$N/a/../a/b" "$N/a/b/" "relative/b" "/"; do is "unusual path $p" "$(right "$p")" walk; done
tree; mkdir -m 0750 "$N/a b|c"; is "blank and bar in the name" "$(right "$N/a b|c")" right
is "no scan: no answer" "$(bash -c "$PRE; if _perms_dir_right '$N/a' '$ME:$GR' 0750; then echo right; else echo walk; fi" 2>&1)" walk

echo "== 2. same result as the walk alone"
walkonly="$PRE; _perms_dir_right(){ return 1; }"
damage(){ # one tree with every kind of difference
    tree; mkdir -p "$N/ok" "$N/bad" "$N/links"; chmod 0750 "$N/ok" "$N/links"; chmod 0777 "$N/bad"
    ln -s "$W/out/b" "$N/links/x"; ln -s "$W/out" "$N/lp"; echo f > "$N/file"; }
ALL=("$N" "$N/a" "$N/a/b" "$N/ok" "$N/bad" "$N/new/deep" "$N/links/x" "$N/lp/b" "$N/lp/n" "$N/file")
snap(){ (cd "$W" && find t out -printf '%p %y %m %l\n' | sort); }
damage; a="$(enf "${ALL[@]}" | sort)"; as="$(snap)"
damage; b="$(PRE="$walkonly" enf "${ALL[@]}" | sort)"; bs="$(snap)"
is "enforce: same end state" "$as" "$bs"; is "enforce: same report" "$a" "$b"
has "enforce: a link is still named" "$a" "NOT $N/links/x: refused"
damage; a="$(heal "${ALL[@]}" | sort)"; as="$(snap)"
damage; b="$(PRE="$walkonly" heal "${ALL[@]}" | sort)"; bs="$(snap)"
is "autoheal: same end state" "$as" "$bs"; is "autoheal: same report" "$a" "$b"

tree; o="$(bash -c "$PRE; trap 'echo ERR' ERR; _perms_dirs_scan '$N/a' '$N/absent'; echo end" 2>&1)"; is "a missing directory raises no error" "$o" end

echo "== 3. cost"
many(){ local i; tree; for ((i=0;i<$1;i++)); do mkdir -m 0750 "$N/d$i"; echo "$N/d$i"; done; }
for loop in heal enf; do
    for n in 5 60; do mapfile -t dirs < <(many "$n"); : > "$W/n"; "$loop" "${dirs[@]}" >/dev/null; is "$loop, $n right directories: one stat" "$(wc -l < "$W/n")" 1; done
done
echo; echo "RESULT: $P passed, $F failed"
[[ "$F" -eq 0 ]]
