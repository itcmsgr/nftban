#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: old port text, and the firewall-init unit deletes nothing
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="port_kernel_only_and_init_stop_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="PORT-AFTER-SSH-MOVE and BUG-FIREWALL-INIT-UNIT-EXECSTOP-DELETES-ALL-TABLES. P1-P4 run the real port remove with a stub nft: a port that is only in the kernel is named with the reload command, a port that is nowhere says so, an unreadable kernel is UNKNOWN, and nothing is written. U1 the unit has no ExecStop. U2 the packages remove the tables themselves. On v1.241.1 all but U2 fail."
# meta:input="cli/cmd_port.sh, install/systemd/nftban-firewall-init.service, packaging (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,grep,mktemp"
# meta:inventory.files="cli/lib/nftban/cli/cmd_port.sh,install/systemd/nftban-firewall-init.service,packaging/build_nftban.sh,packaging/deb/postrm"
# meta:inventory.binaries="bash,awk,grep,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="port_kernel_only_and_init_stop_v1242_test"
# meta:ta.owner="firewall"
# meta:ta.module="ports"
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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; ROOT="$(cd "$LIB/../../.." && pwd)"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ -- $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/bin" "$W/etc/ports.d" "$W/data" "$W/log"
echo "22/T/I" > "$W/etc/ports.d/00-ssh.conf"
# The kernel: port 2222 is in ip tcp_ports_in and in ssh_ports. MODE=dead: nothing can be read.
cat > "$W/bin/nft" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FIX/nft.log"
[[ "${MODE:-}" == dead ]] && exit 1
case "$*" in
  "get element ip nftban tcp_ports_in { 2222 }"|"get element ip nftban ssh_ports { 2222 }") exit 0 ;;
  "get element"*) exit 1 ;;
  "-t list sets "*) printf 'table %s nftban {\n' "${4}"
      for s in tcp_ports_in tcp_ports_out udp_ports_in udp_ports_out ssh_ports; do printf '\tset %s {\n\t}\n' "$s"; done
      echo '}'; exit 0 ;;
esac
exit 1
EOF
printf '#!/usr/bin/env bash\necho 0\n' > "$W/bin/id"
printf '#!/usr/bin/env bash\nexit 0\n' > "$W/bin/ss"
chmod 755 "$W/bin/"*
# The shipped function; only its root check is set to "privileged" (the test runs as any user).
cat > "$W/load.sh" <<'EOF'
source "$NFTBAN_LIB_DIR/cli/cmd_port.sh"
eval "$(declare -f nftban_cmd_port | sed -E 's@\[\[ \$EUID -ne 0 \]\]@[[ 1 -eq 0 ]]@')"
EOF
run() { env -i PATH="$W/bin:/usr/bin:/bin" FIX="$W" MODE="${MODE:-}" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIB" NFTBAN_DATA_DIR="$W/data" NFTBAN_STATE_DIR="$W/data" NFTBAN_LOG_DIR="$W/log" bash -c '
  source "$FIX/load.sh"; nftban_detect_ssh_ports() { echo 22; }; nftban_cmd_port remove "$1"' _ "$1" 2>&1; }

out=$(run 2222); rc=$?
[[ $rc -ne 0 && "$out" == *"still active in the running firewall (ip tcp_ports_in, ip ssh_ports)"* && "$out" == *"nftban firewall reload"* ]] \
    && ok "P1 a port that only the running firewall has is named, with the command" || no "P1" "rc=$rc $out"
out=$(run 3333); rc=$?
[[ $rc -ne 0 && "$out" == *"not active in the running firewall either"* && "$out" != *"firewall reload"* ]] \
    && ok "P2 a port that is nowhere gives no repair command" || no "P2" "rc=$rc $out"
out=$(MODE=dead run 2222); rc=$?
[[ $rc -ne 0 && "$out" == *"UNKNOWN: the running firewall could not be read"* ]] \
    && ok "P3 an unreadable firewall is UNKNOWN" || no "P3" "rc=$rc $out"
if [[ ! -s "$W/nft.log" ]] || grep -qvE '^(get element|(-t )?list) ' "$W/nft.log"; then no "P4 something other than a read was sent to nft" "$(grep -vE '^(get element|(-t )?list) ' "$W/nft.log")"
else ok "P4 only reads were sent to nft"; fi

U="$ROOT/install/systemd/nftban-firewall-init.service"
if grep -qE '^Exec(Stop|StopPost)=' "$U"; then no "U1 the unit still runs a command when it stops"; else ok "U1 the unit runs nothing when it stops"; fi
del='^ *nft (delete) table'
grep -qE "$del ip nftban " "$ROOT/packaging/deb/postrm" && grep -qE "$del ip6 nftban " "$ROOT/packaging/deb/postrm" \
    && grep -qE "$del ip nftban " "$ROOT/packaging/build_nftban.sh" \
    && ok "U2 the package removal deletes the tables itself" || no "U2 the package removal depends on the unit"
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
