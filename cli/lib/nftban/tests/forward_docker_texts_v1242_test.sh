#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242: forwarding texts on a Docker host name the problem and the command
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="forward_docker_texts_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="DEC-EGRESS-PINNED-BRIDGE-NAME, FWD-EGRESS-ALL-OR-NOTHING, ENABLE-DOCKER-TEXT. Runs the real functions with stub ip and id. A1 the refusal of an egress allow for a bridge with its own name gives the route row, with the uplink of the host, and writes nothing. A2 two default routes give <uplink>. A3 status prints the egress scope. E1-E4 the note of 'nftban enable': shown on a forwarding host with a bridge, names stored rows, silent without forwarding or without a bridge. On v1.241.1 A1, A2, A3, E1 and E2 fail."
# meta:input="lib/nftban_forward.sh, lib/service_control.sh (repo, read-only)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,grep,mktemp"
# meta:inventory.files="cli/lib/nftban/lib/nftban_forward.sh,cli/lib/nftban/lib/service_control.sh"
# meta:inventory.binaries="bash,awk,grep,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="forward_docker_texts_v1242_test"
# meta:ta.owner="firewall"
# meta:ta.module="forward"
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
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }; no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1${2:+ -- $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/bin" "$W/etc/forward.d"; STORE="$W/etc/forward.d/forward.conf"
cat > "$W/bin/ip" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "-o route show default") cat "$FIX/routes" ;;
  "-6 -o route show default") : ;;
  "-o link show type bridge") cat "$FIX/bridges" ;;
  "-o link show") cat "$FIX/bridges"; echo "9: wan0: <UP> mtu 1500" ;;
  *) : ;;
esac
EOF
printf '#!/usr/bin/env bash\necho 0\n' > "$W/bin/id"
printf '#!/usr/bin/env bash\nexit 0\n' > "$W/bin/nft"
printf '#!/usr/bin/env bash\nexit 1\n' > "$W/bin/docker"
chmod 755 "$W/bin/"*
echo "default via 192.0.2.1 dev wan0" > "$W/routes"
echo "3: br-kiosk: <UP> mtu 1500" > "$W/bridges"
fwd() { env -i PATH="$W/bin:/usr/bin:/bin" FIX="$W" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_LIB_DIR="$LIB" bash -c 'IFS=$'"'\\n\\t'"'; source "$NFTBAN_LIB_DIR/lib/nftban_forward.sh"; "$@"' _ "$@" 2>&1; }

out=$(fwd nftban_forward_allow_remove allow egress br-kiosk); rc=$?
[[ $rc -ne 0 && ! -e "$STORE" && "$out" == *"allow route --family 4 --in br-kiosk --out wan0 --proto any --action accept"* ]] \
    && ok "A1 the refusal gives the route row that works and writes nothing" || no "A1" "rc=$rc $out"
echo "default via 198.51.100.1 dev wan1" >> "$W/routes"
out=$(fwd nftban_forward_allow_remove allow egress br-kiosk)
[[ "$out" == *"--in br-kiosk --out <uplink> "* ]] && ok "A2 two default routes: no guess" || no "A2" "$out"
echo "egress|docker0|t|2026-12-25" > "$STORE"
out=$(fwd nftban_forward_status)
[[ "$out" == *"Egress scope: UNRESTRICTED"* ]] && ok "A3 status prints the egress scope" || no "A3" "$out"

awk '/^_nftban_enable_forward_note\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$LIB/lib/service_control.sh" > "$W/n.sh"
note() { env -i PATH="$W/bin:/usr/bin:/bin" FIX="$W" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_IP_FORWARD_FILE="$W/fwd" bash -c 'set -euo pipefail; IFS=$'"'\\n\\t'"'; source "$1"; _nftban_enable_forward_note' _ "$W/n.sh" 2>&1; }
echo 1 > "$W/fwd"; rm -f "$STORE"
out=$(note); rc=$?
[[ $rc -eq 0 && "$out" == *"br-kiosk"* && "$out" == *"nothing is allowed yet"* && "$out" == *"nftban firewall forward status"* ]] \
    && ok "E1 enable names what is dropped on a Docker host" || no "E1" "rc=$rc $out"
printf 'uplink|wan0|t|d\negress|docker0|t|d\n' > "$STORE"
out=$(note); rc=$?
[[ $rc -eq 0 && "$out" == *"(1 allow row(s) are stored)"* && "$out" != *"nothing is allowed yet"* ]] && ok "E2 stored rows are counted" || no "E2" "rc=$rc $out"
echo 0 > "$W/fwd"; out=$(note); rc=$?
[[ -s "$W/n.sh" && $rc -eq 0 && -z "$out" ]] && ok "E3 silent when the host does not forward" || no "E3" "rc=$rc $out"
echo 1 > "$W/fwd"; : > "$W/bridges"; out=$(note); rc=$?
[[ -s "$W/n.sh" && $rc -eq 0 && -z "$out" ]] && ok "E4 silent without a bridge" || no "E4" "rc=$rc $out"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
