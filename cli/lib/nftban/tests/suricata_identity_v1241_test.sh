#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: the suricata account is not an nftban group member
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="suricata_identity_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-16"
# meta:description="v1.241 owner GO 2026-12-16 item c. Permission enforcement used to ADD the suricata account to the nftban group (usermod -aG), which gave it the nftban IPC socket, read of /etc/nftban and exec of the nftban binaries, when it only needs to write /var/log/nftban/suricata. perms_enforce_suricata_identity now grants traverse-only (ACL u:suricata:x) on the log dir, then removes the membership, then restarts a running suricata whose process still holds the nftban group. The suricata log dir is 2770 (setgid) so files suricata creates keep group nftban. Hermetic: nftban_permissions.sh is sourced into a TMPDIR sandbox; id/getent/getfacl/setfacl/gpasswd/usermod/systemctl/chown/chmod are PATH shims that log calls; /proc is redirected with PERMS_PROCFS. Asserts: (1) member + no ACL + running process with the group => setfacl before gpasswd, then restart; (2) compliant host => no mutating call; (3) no suricata account => no call, rc 0; (4) no setfacl => rc 1 and the membership is NOT removed (suricata keeps its path); (5) the legacy log branch never calls usermod and sets 2770; (6) the FHS spec declares 2770."
# meta:input="None (self-contained; PATH shims + env redirection)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,grep,mktemp,awk"
# meta:inventory.files="cli/lib/nftban/core/nftban_permissions.sh,cli/lib/nftban/core/nftban_fhs_spec.sh"
# meta:inventory.binaries="bash,grep,mktemp,awk"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_VAR_DIR,NFTBAN_LOG_DIR,NFTBAN_SBIN_DIR,NFTBAN_SHARE_DIR,PERMS_PROCFS,PATH"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="suricata_identity_v1241_test"
# meta:ta.owner="suricata"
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
set -Eeuo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CORE_DIR="$TEST_DIR/../core"

PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
mkdir -p "$SB/bin" "$SB/etc" "$SB/var" "$SB/log/suricata" "$SB/sbin" "$SB/share" "$SB/proc/4242" "$SB/state"
CALLS="$SB/calls.log"; : > "$CALLS"

# State files the shims read: suricata account present, its groups, ACL present, setfacl present.
st(){ printf '%s' "$2" > "$SB/state/$1"; }
cat > "$SB/bin/id" <<SHIM
#!/usr/bin/env bash
u=""; for a in "\$@"; do case "\$a" in -*) ;; *) u="\$a";; esac; done
[ "\$u" = suricata ] || { echo 0; exit 0; }
[ "\$(cat $SB/state/user)" = 1 ] || exit 1
case "\$1" in -nG) echo "suricata \$(cat $SB/state/groups)";; *) echo "uid=993(suricata)";; esac
SHIM
cat > "$SB/bin/getent" <<'SHIM'
#!/usr/bin/env bash
[ "$1 $2" = "group nftban" ] && { echo "nftban:x:991:"; exit 0; }; exit 2
SHIM
cat > "$SB/bin/getfacl" <<SHIM
#!/usr/bin/env bash
echo "user::rwx"; [ "\$(cat $SB/state/acl)" = 1 ] && echo "user:suricata:--x"; echo "group::r-x"
SHIM
cat > "$SB/bin/systemctl" <<SHIM
#!/usr/bin/env bash
case "\$1" in show) echo 4242;; *) echo "systemctl \$*" >> "$CALLS";; esac
SHIM
for b in setfacl gpasswd usermod chown chmod; do
    printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\n' "$b" "$CALLS" > "$SB/bin/$b"
done
chmod +x "$SB"/bin/*

export PATH="$SB/bin:$PATH" PERMS_PROCFS="$SB/proc"
export NFTBAN_LIB_DIR="$CORE_DIR/.." NFTBAN_CONFIG_DIR="$SB/etc" NFTBAN_VAR_DIR="$SB/var"
export NFTBAN_LOG_DIR="$SB/log" NFTBAN_SBIN_DIR="$SB/sbin" NFTBAN_SHARE_DIR="$SB/share"
unset PERMS_DRYRUN || true
# shellcheck source=/dev/null
source "$CORE_DIR/nftban_permissions.sh"
set +e

run_identity(){ : > "$CALLS"; rc=0; perms_enforce_suricata_identity >/dev/null 2>&1 || rc=$?; }
has(){ grep -qx -- "$1" "$CALLS"; }

echo "=== (1) member, no ACL, running suricata holds the nftban group ==="
st user 1; st groups "suricata nftban"; st acl 0
printf 'Name:\tSuricata-Main\nGroups:\t992 991 \n' > "$SB/proc/4242/status"
run_identity
[ "$rc" -eq 0 ] && ok "rc=0" || no "rc=$rc"
has "setfacl -m u:suricata:x $SB/log" && ok "ACL u:suricata:x on the log dir" || no "no ACL call" "$(cat "$CALLS")"
has "gpasswd -d suricata nftban" && ok "membership removed" || no "membership not removed" "$(cat "$CALLS")"
a=$(grep -n '^setfacl' "$CALLS" | cut -d: -f1); g=$(grep -n '^gpasswd' "$CALLS" | cut -d: -f1)
[ -n "$a" ] && [ -n "$g" ] && [ "$a" -lt "$g" ] && ok "ACL is set before the group is left" || no "order setfacl=$a gpasswd=$g"
has "systemctl restart suricata.service" && ok "running suricata restarted" || no "no restart" "$(cat "$CALLS")"
grep -q '^usermod' "$CALLS" && no "usermod called" || ok "no usermod"

echo "=== (2) compliant host: ACL present, not a member, process without the group ==="
st groups "suricata"; st acl 1
printf 'Name:\tSuricata-Main\nGroups:\t992 \n' > "$SB/proc/4242/status"
run_identity
[ "$rc" -eq 0 ] && [ ! -s "$CALLS" ] && ok "no mutating call" || no "rc=$rc calls" "$(cat "$CALLS")"

echo "=== (2b) not a member any more, but the running process still holds the group ==="
printf 'Name:\tSuricata-Main\nGroups:\t992 991 \n' > "$SB/proc/4242/status"
run_identity
has "systemctl restart suricata.service" && ! grep -q '^gpasswd' "$CALLS" && ok "restart only" || no "calls" "$(cat "$CALLS")"

echo "=== (3) no suricata account ==="
st user 0
run_identity
[ "$rc" -eq 0 ] && [ ! -s "$CALLS" ] && ok "rc=0, no call" || no "rc=$rc calls" "$(cat "$CALLS")"

echo "=== (4) setfacl unavailable: keep the membership (suricata must keep its path) ==="
st user 1; st groups "suricata nftban"; st acl 0
# PATH without setfacl: the shims plus exec wrappers for the plain tools the function uses.
mkdir -p "$SB/nobin"
for b in id getent getfacl systemctl gpasswd usermod chown chmod; do cp "$SB/bin/$b" "$SB/nobin/$b"; done
for b in bash awk grep tr cut cat date logger mkdir touch; do
    p=$(command -v "$b" 2>/dev/null) && printf '#!/bin/sh\nexec %s "$@"\n' "$p" > "$SB/nobin/$b"
done
env PATH=/usr/bin:/bin chmod +x "$SB"/nobin/*   # the chmod on PATH is the logging shim
OLDPATH=$PATH
# Deliberate: a PATH without setfacl.
# shellcheck disable=SC2123
PATH="$SB/nobin"
run_identity
PATH=$OLDPATH
[ "$rc" -ne 0 ] && ok "rc!=0" || no "rc=0 without setfacl"
grep -q '^gpasswd' "$CALLS" && no "membership removed without the ACL" "$(cat "$CALLS")" || ok "membership kept"

echo "=== (5) legacy log branch: no usermod, dir 2770 ==="
st groups "suricata"   # not a member: the v1.240 branch added it here
: > "$CALLS"
perms_enforce_log_files >/dev/null 2>&1
grep -q '^usermod' "$CALLS" && no "legacy branch calls usermod" "$(cat "$CALLS")" || ok "legacy branch: no usermod"
grep -qx "chmod -- 02770 \." "$CALLS" && ok "legacy branch: chmod 2770" || no "no chmod 2770" "$(cat "$CALLS")"

echo "=== (6) FHS spec: /var/log/nftban/suricata is 2770 ==="
spec=$(grep -F 'NFTBAN_FHS_DIRECTORIES["/var/log/nftban/suricata"]' "$CORE_DIR/nftban_fhs_spec.sh")
[[ "$spec" == *'"2770|suricata|nftban|'* ]] && ok "spec 2770 suricata:nftban" || no "spec: $spec"

echo ""
echo "Result: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
