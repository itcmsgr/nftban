#!/usr/bin/env bash
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="deb_postinst_result_truth_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="DEB postinst: the directory list is applied by name only where every parent belongs to root alone; any other path is logged and left to nftban-installer (no chown, chmod or dpkg-statoverride). The AppArmor message says what apparmor_parser returned, and a failure does not stop the script. Runs the real postinst blocks with recording stand-ins."
# meta:input="packaging/deb/postinst (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,mktemp,grep,sed"
# meta:inventory.files=""
# meta:inventory.binaries="bash,mktemp,grep,sed"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="deb_postinst_result_truth_v1241_test"
# meta:ta.owner="packaging"
# meta:ta.module="postinst"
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
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ - $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/bin"
POSTINST="$ROOT/packaging/deb/postinst"
LOGFN='log_info(){ echo "INFO $*"; }; log_warn(){ echo "WARN $*"; }'

echo "=== A. directory list ==="
sed -n '/^        _nftban_attrs="\/usr\/share/,/^        unset _nftban_attrs$/p' "$POSTINST" > "$W/loop.sh"
grep -q 'dpkg-statoverride --update --add' "$W/loop.sh" || { no "loop not found in postinst"; exit 1; }
sed -i "s#/usr/share/nftban/packaging/nftban-dir-attrs.list#$W/list#" "$W/loop.sh"
for c in chown chmod dpkg-statoverride; do printf '#!/bin/bash\necho "%s $*" >> "%s/log"\n[ "$1" != --list ]\n' "$c" "$W" > "$W/bin/$c"; done
# stand-in for stat: owner and mode of a parent come from $W/parents, else root 0755
cat > "$W/bin/stat" <<SHIM
#!/bin/bash
p="\${!#}"
while IFS='|' read -r q v; do [ "\$q" = "\$p" ] && { echo "\$v"; exit 0; }; done < "$W/parents"
echo "0:drwxr-xr-x"
SHIM
/bin/chmod +x "$W/bin/"*
D="$W/lib"; mkdir -p "$D/reports/auditors" "$D/community" "$W/real"; ln -s "$W/real" "$D/linked"
printf '%s\n' "# comment" "$D/reports/auditors|0770|root|aud" "$D/community|0750|nftban|nftban" "$D/linked|0750|root|nftban" "$D/absent|0750|root|nftban" > "$W/list"
run() { : > "$W/log"; PATH="$W/bin:$PATH" bash -Eeuo pipefail -c "$LOGFN; . '$W/loop.sh'; echo END" 2>&1; }

: > "$W/parents"; out=$(run)
for c in "chown root:aud $D/reports/auditors" "chmod 0770 $D/reports/auditors" "dpkg-statoverride --update --add root aud 0770 $D/reports/auditors" "chown nftban:nftban $D/community"; do
    grep -qxF -- "$c" "$W/log" && ok "root's parents: $c" || no "root's parents: missing" "$c"
done
grep -qF "$D/linked" "$W/log" && no "a link was changed by name" || ok "a link is not changed"
[[ "$out" == *END ]] && ok "the script continues" || no "stopped" "$out"

i=0
for v in "990:drwxr-x---" "0:drwxrwx---" "0:drwxr-xrwx" "0:drwxrwxrwt" "0:lrwxrwxrwx" ""; do
    for parent in "$D/reports" "$D"; do
        echo "$parent|$v" > "$W/parents"; out=$(run); i=$((i+1))
        if grep -qF "$D/reports/auditors" "$W/log"; then no "parent ${parent##*/} '$v': path was changed" "$(cat "$W/log")"
        elif [[ "$out" != *"INFO DEB ownership convergence: $D/reports/auditors left to nftban-installer"* || "$out" != *END ]]; then no "parent '$v': not logged" "$out"
        else ok "parent ${parent##*/} '${v:-unreadable}': left to nftban-installer, logged"; fi
    done
done
echo "$D/reports|990:drwxr-x---" > "$W/parents"; run >/dev/null
grep -qF "chown nftban:nftban $D/community" "$W/log" && ok "other listed paths are still set" || no "other paths were skipped too"

echo "=== B. AppArmor message ==="
sed -n '/^        if command -v apparmor_parser/,/^        fi$/p' "$POSTINST" > "$W/aa.sh"
grep -q 'apparmor_parser -r' "$W/aa.sh" || { no "AppArmor block not found"; exit 1; }
mkdir -p "$W/sys"; : > "$W/profile"
sed -i -e "s#/sys/kernel/security/apparmor#$W/sys#g" -e "s#/etc/apparmor.d/usr.lib.nftban.bin.nftband#$W/profile#g" "$W/aa.sh"
aa() { printf '#!/bin/bash\n%s\n' "$1" > "$W/bin/apparmor_parser"; /bin/chmod +x "$W/bin/apparmor_parser"; PATH="$W/bin:$PATH" bash -Eeuo pipefail -c "$LOGFN; . '$W/aa.sh'; echo END" 2>&1; }
out=$(aa 'exit 0')
[[ "$out" == $'INFO AppArmor: nftband profile loaded (complain mode)\nEND' ]] && ok "loaded: says loaded" || no "loaded" "$out"
out=$(aa 'echo "syntax error in profile"; echo second; exit 1')
[[ "$out" == $'WARN AppArmor: nftband profile NOT loaded (apparmor_parser exit 1): syntax error in profile\nEND' ]] \
    && ok "failed: says NOT loaded with the cause, and the script continues" || no "failed" "$out"

echo "PASS=$PASS FAIL=$FAIL"; [[ $FAIL -eq 0 ]]
