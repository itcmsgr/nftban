#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - rollback boundary on a real kernel
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="commit_confirm_lists_kernel_v1241_test"
# meta:type="test"
# meta:version="1.241.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="The rollback of a rebuild --confirm on a REAL kernel, in an own network namespace (IPv4 and IPv6). Before the apply: ban A removed, whitelist entry B added. During the confirmation window: bans by hand, by a detector and by the web protection, a range ban, an unban, a whitelist entry, a timed session entry, a port. After the rollback: A stays removed, everything else stays in file and kernel with its lifetime, and only what the apply itself put in force is undone. Stubbed: systemd-run, systemctl, logger, selinuxenabled. Documentation addresses, no traffic, the host firewall is not touched."
# meta:inventory.files=""
# meta:inventory.binaries="bash,nft,unshare,sed,grep,awk,tar,flock"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# meta:ta.id="commit_confirm_lists_kernel_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="lifecycle"
# meta:ta.execution_class="ROOT_LAB"
# meta:ta.gate="lab-manual"
# meta:ta.hermetic="false"
# meta:ta.requires_root="true"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="true"
# meta:ta.requires_package="false"
# =============================================================================
set -u
if [[ $(id -u) -ne 0 ]] || ! command -v nft >/dev/null 2>&1 || ! command -v unshare >/dev/null 2>&1; then
    echo "NOT_EXECUTED: needs root, nft and unshare"; exit 0
fi
if [[ -z "${NFTBAN_CCL_NS:-}" ]]; then NFTBAN_CCL_NS=1 exec unshare -n bash "$0"; fi
# Never on the host ruleset: the variable alone is not trusted.
if [[ "$(readlink /proc/self/ns/net)" == "$(readlink /proc/1/ns/net)" ]]; then
    echo "NOT_EXECUTED: this is the network namespace of the host"; exit 0
fi
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SB=$(mktemp -d); trap 'rm -rf "$SB"' EXIT; umask 022
mkdir -p "$SB/bin" "$SB/etc/conf.d" "$SB/etc/ports.d" "$SB/etc/generated" "$SB/etc/blacklist.d" "$SB/etc/whitelist.d" "$SB/data/state" "$SB/run"
printf "#!/bin/bash\nexit 1\n" > "$SB/bin/selinuxenabled"; chmod +x "$SB/bin/selinuxenabled"; for x in systemd-run systemctl logger; do printf '#!/bin/bash\nexit 0\n' > "$SB/bin/$x"; chmod +x "$SB/bin/$x"; done
for f in "ip ipv4 4" "ip6 ipv6 6"; do set -- $f
b6=""; [ $1 = ip6 ] && b6=6
nft -f - <<EOF
table $1 nftban {
 set whitelist_$2 { type $2_addr; flags interval,timeout; auto-merge; }
 set blacklist_$2 { type $2_addr; flags interval,timeout; auto-merge; }
 set blacklist_manual_$2 { type $2_addr; flags timeout; counter; }
 set http_bot_ban$b6 { type $2_addr; size 65535; flags dynamic,timeout; timeout 1h; }
 set tcp_ports_in { type inet_service; flags interval; auto-merge; }
 set udp_ports_in { type inet_service; flags interval; auto-merge; }
 chain input { type filter hook input priority 0; policy accept; }
}
EOF
done
E="$SB/etc"; BL="$E/blacklist.d/99-manual.conf"; WL="$E/whitelist.d/99-manual.conf"
cc(){ env -i PATH="$SB/bin:/usr/sbin:/usr/bin:/bin" HOME="$SB" NFTBAN_CONFIG_DIR="$E" NFTBAN_DATA_DIR="$SB/data" NFTBAN_RUN_DIR="$SB/run" NFTBAN_WRITERS_DIR="$SB/run" NFTBAN_LIB_DIR="$LIB" CC_TRUST_UID=0 CC_TRUST_TOP="$SB" bash -c 'set -Eeuo pipefail; IFS=$'"'"'\n\t'"'"'; source "$1"; _firewall_publish_conf(){ mv -f "$1" "$2"; }; eval "$2"' _ "$LIB/lib/commit_confirm.sh" "$1"; }
in4(){ nft get element ip nftban "$1" "{ $2 }" >/dev/null 2>&1; }; in6(){ nft get element ip6 nftban "$1" "{ $2 }" >/dev/null 2>&1; }
P=0;F=0; t(){ if eval "$2"; then P=$((P+1)); echo "PASS $1"; else F=$((F+1)); echo "FAIL $1"; fi; }
echo A=1 > "$E/conf.d/a.conf"; echo 22/T/I > "$E/ports.d/00-ssh.conf"; echo p > "$E/generated/nftban-boot.nft"
printf '%s\n' '198.51.100.1 # A' '198.51.100.9 # other' '2001:db8:bad::1 # A6' > "$BL"; echo '198.51.100.20 # admin' > "$WL"
nft add element ip nftban tcp_ports_in '{ 22 }'; nft add element ip6 nftban tcp_ports_in '{ 22 }'
nft add element ip nftban blacklist_manual_ipv4 '{ 198.51.100.1, 198.51.100.9 }'; nft add element ip6 nftban blacklist_manual_ipv6 '{ 2001:db8:bad::1 }'
nft add element ip nftban whitelist_ipv4 '{ 198.51.100.20 }'
echo r > "$SB/loaded.nft"; cc "cc_record_applied_baseline $SB/loaded.nft"
# 10:01 unban A; 10:02 whitelist B; a pending unapplied entry; 10:03 rebuild --confirm
# v1.242: timed network bans from before the apply: one stays, one is lifted during the window
nft add element ip nftban blacklist_ipv4 '{ 198.51.100.128/26 timeout 1h, 203.0.113.128/26 timeout 1h }'; nft add element ip6 nftban blacklist_ipv6 '{ 2001:db8:d1::/64 timeout 1h, 2001:db8:d2::/64 timeout 1h }'
sed -i '/# A/d' "$BL"; nft delete element ip nftban blacklist_manual_ipv4 '{ 198.51.100.1 }'; nft delete element ip6 nftban blacklist_manual_ipv6 '{ 2001:db8:bad::1 }'
printf '%s\n' '203.0.113.2 # B' '2001:db8:b::2 # B6' >> "$WL"; nft add element ip nftban whitelist_ipv4 '{ 203.0.113.2 }'; nft add element ip6 nftban whitelist_ipv6 '{ 2001:db8:b::2 }'
echo '203.0.113.77 # onlyapply' >> "$WL"; echo '198.51.100.88 # banonlyapply' >> "$BL"; echo '8443/T/I' > "$E/ports.d/90-custom.conf"; echo A=2 > "$E/conf.d/a.conf"
cc 'cc_apply_begin 120' || echo BEGIN_RC=$?
for f in ip ip6; do nft add element $f nftban tcp_ports_in '{ 8443 }'; done
nft add element ip nftban whitelist_ipv4 '{ 203.0.113.77 }'; nft add element ip nftban blacklist_manual_ipv4 '{ 198.51.100.88 }'
cp "$E/generated/nftban-boot.nft" "$SB/data/state/commit-confirm/candidate-projection.nft"
# 10:04 window: detector ban C, timed ban, web ban, unban "other", whitelist D, port 9443
echo '198.51.100.3 # C' >> "$BL"; nft add element ip nftban blacklist_manual_ipv4 '{ 198.51.100.3 }'
nft add element ip nftban blacklist_manual_ipv4 '{ 198.51.100.4 timeout 1h }'; nft add element ip6 nftban http_bot_ban6 '{ 2001:db8:c::4 timeout 30m }'
sed -i '/other/d' "$BL"; nft delete element ip nftban blacklist_manual_ipv4 '{ 198.51.100.9 }'
echo '203.0.113.5 # D' >> "$WL"; nft add element ip nftban whitelist_ipv4 '{ 203.0.113.5 }'; echo '9443/T/I' > "$E/ports.d/95-late.conf"
echo "203.0.113.60 # Session EXPIRES_AT=$(date -u -d '+20 min' +%Y-%m-%dT%H:%M:%SZ)" >> "$E/whitelist.d/00-session.conf"; echo '192.0.2.0/25 # range' >> "$BL"
# A stored entry with a timed neighbour (nft joins them into one range). NFTBAN_TEST_CORE: a built
# nftban-core; without it that arm and its fixture are skipped and the rollback runs without the binary.
WC=""; [[ -x "${NFTBAN_TEST_CORE:-}" ]] && WC=1
mkdir -p "$SB/lib"; for x in "$LIB"/*; do ln -s "$x" "$SB/lib/"; done; rm -f "$SB/lib/bin"; mkdir "$SB/lib/bin"; LIB="$SB/lib"
[[ -z "$WC" ]] || cp "$NFTBAN_TEST_CORE" "$SB/lib/bin/core.real"
# v1.242: "ruleset content" of the real binary reads /etc/nftban. This stand-in prints what it prints for the
# two range sets: the stored ranges and the live timed bans with their remaining time.
cat > "$SB/lib/bin/nftban-core" <<EOF
#!/bin/bash
[ "\$3" != --rendered-at ] || [ -x "$SB/lib/bin/core.real" ] || { cat > "$SB/exact.in"; exit 0; }
[ "\$1 \$2" = "ruleset content" ] || { [ -x "$SB/lib/bin/core.real" ] && exec "$SB/lib/bin/core.real" "\$@"; exit 1; }
[ ! -e "$SB/content.fail" ] || { echo "no netlink" >&2; exit 1; }
for f in "ip ipv4" "ip6 ipv6"; do
    l=\$(nft list set \${f% *} nftban blacklist_\${f#* }) || exit 1
    { tr '\n\t' '  ' <<<"\$l" | sed -n 's/.*elements = {\([^}]*\)}.*/\1/p' | tr , '\n' | { cat; echo; } | sed -n 's/[0-9]*ms *$//; s/timeout [^ ]* expires /timeout /p'
      sed 's/#.*//; s/ //g' "$BL" | grep / | if [ "\${f% *}" = ip ]; then grep -v :; else grep :; fi; } | while read -r e; do
        echo "add element \${f% *} nftban blacklist_\${f#* } { \$e }"; done
done
cat "$SB/neighbours" 2>/dev/null; echo "RULESET_CONTENT elements=1" >&2
EOF
chmod +x "$SB/lib/bin/nftban-core"
if [[ -n "$WC" ]]; then
END=$(( $(date +%s) + 25 )); T=$(date -u -d "@$END" +%Y-%m-%dT%H:%M:%SZ)
printf '%s\n' '203.0.113.81 # stored' '2001:db8:e::81 # stored' >> "$WL"; printf '%s\n' "203.0.113.80 # Session EXPIRES_AT=$T" "2001:db8:e::80 # Session EXPIRES_AT=$T" >> "$E/whitelist.d/00-session.conf"
nft add element ip nftban whitelist_ipv4 '{ 203.0.113.81 }'; nft add element ip6 nftban whitelist_ipv6 '{ 2001:db8:e::81 }'
fi
nft delete element ip nftban blacklist_ipv4 '{ 203.0.113.128/26 }'; nft delete element ip6 nftban blacklist_ipv6 '{ 2001:db8:d2::/64 }'
nft add element ip nftban blacklist_ipv4 '{ 203.0.113.224/28 timeout 1h }'; nft add element ip6 nftban blacklist_ipv6 '{ 2001:db8:d3::/64 timeout 1h }'
# Two timed bans of neighbouring networks: nft joins them into one range with the shorter lifetime.
printf 'add element ip nftban blacklist_ipv4 { %s }\n' '192.0.2.160/28 timeout 600s, 192.0.2.176/28 timeout 3000s' > "$SB/neighbours"
id=$(sed -n 's/^apply_id=//p' "$SB/data/state/commit-confirm.state")
cc "cc_rollback $id --auto" > "$SB/rb.out" 2>&1; echo "ROLLBACK_RC=$?"; cat "$SB/rb.out"
t "A stays removed v4" '! in4 blacklist_manual_ipv4 198.51.100.1'; t "A stays removed v6" '! in6 blacklist_manual_ipv6 2001:db8:bad::1'
t "A not in file" '! grep -q "# A" "$BL"'; t "B kernel v4" 'in4 whitelist_ipv4 203.0.113.2'; t "B kernel v6" 'in6 whitelist_ipv6 2001:db8:b::2'; t "B file" 'grep -q "# B6" "$WL"'
t "C kernel" 'in4 blacklist_manual_ipv4 198.51.100.3'; t "C file" 'grep -q "# C" "$BL"'; t "timed ban kept" 'in4 blacklist_manual_ipv4 198.51.100.4'
t "timed ban keeps its timeout" 'nft list set ip nftban blacklist_manual_ipv4 | tr "," "\n" | grep "198.51.100.4 " | grep expires >/dev/null'
t "web ban v6 kept" 'in6 http_bot_ban6 2001:db8:c::4'; t "other stays unbanned" '! in4 blacklist_manual_ipv4 198.51.100.9 && ! grep -q other "$BL"'
t "D kept" 'in4 whitelist_ipv4 203.0.113.5 && grep -q "# D" "$WL"'; t "port 9443 kept" 'in4 tcp_ports_in 9443 && in6 tcp_ports_in 9443 && [ -f "$E/ports.d/95-late.conf" ]'
t "apply-only whitelist undone" '! in4 whitelist_ipv4 203.0.113.77 && ! grep -q onlyapply "$WL"'; t "apply-only ban undone" '! in4 blacklist_manual_ipv4 198.51.100.88 && ! grep -q banonly "$BL"'
t "apply-only port undone" '! in4 tcp_ports_in 8443 && [ ! -e "$E/ports.d/90-custom.conf" ]'; t "management kept" 'in4 whitelist_ipv4 198.51.100.20 && in4 tcp_ports_in 22'
t "setting undone" 'grep -qx A=1 "$E/conf.d/a.conf"'; t "status" 'grep -qx status=rolled-back "$SB/data/state/commit-confirm.state"'
t "session kept, timed" 'nft list set ip nftban whitelist_ipv4 | tr "," "\n" | grep 203.0.113.60 | grep expires >/dev/null'; t "range ban kept" 'in4 blacklist_ipv4 192.0.2.5'
timed(){ nft list set "$1" nftban "$2" | tr ',' '\n' | grep -F "$3 timeout" | grep expires >/dev/null; }   # "get" of nft 1.0.2 shows no lifetime of a range
t "timed network ban from before kept" 'timed ip blacklist_ipv4 198.51.100.128/26 && timed ip6 blacklist_ipv6 2001:db8:d1::/64'
t "timed network ban of the window kept" 'timed ip blacklist_ipv4 203.0.113.224/28 && timed ip6 blacklist_ipv6 2001:db8:d3::/64'
if [[ -n "$WC" ]]; then t "neighbouring bans keep their own lifetime" 'timed ip blacklist_ipv4 192.0.2.160/28 && nft list set ip nftban blacklist_ipv4 | tr "," "\n" | grep "192.0.2.176/28 timeout" | grep -E "expires (49|50)m" >/dev/null'
else t "neighbouring bans: written exactly after the load" 'grep -q "192.0.2.176/28 timeout 3000s" "$SB/exact.in" && ! grep -qv " nftban blacklist_ipv" "$SB/exact.in"'; fi
rm -f "$SB/neighbours"
t "network unbanned in the window stays away" '! in4 blacklist_ipv4 203.0.113.129 && ! in6 blacklist_ipv6 2001:db8:d2::1'
t "network bans: no warning" "! grep -q 'could not be kept' "$SB/rb.out""; t "no work file left" '[ ! -e "$SB/data/state/commit-confirm/.ranges" ]'
t "no fallback" "! grep -q 'could not be kept' "$SB/rb.out""
if [[ -n "$WC" ]]; then
    t "stored and timed neighbour present" 'in4 whitelist_ipv4 203.0.113.81 && in6 whitelist_ipv6 2001:db8:e::81 && in4 whitelist_ipv4 203.0.113.80 && in6 whitelist_ipv6 2001:db8:e::80'
    while (( $(date +%s) < END + 2 )); do sleep 1; done
    t "stored entry outlives its timed neighbour v4" 'in4 whitelist_ipv4 203.0.113.81 && ! in4 whitelist_ipv4 203.0.113.80'
    t "stored entry outlives its timed neighbour v6" 'in6 whitelist_ipv6 2001:db8:e::81 && ! in6 whitelist_ipv6 2001:db8:e::80'
else echo "NOT_EXECUTED: exact whitelist after the rollback (needs NFTBAN_TEST_CORE)"; fi
# v1.242: the content cannot be made: the rollback goes first, single bans stay, and it says what is missing
echo r > "$SB/loaded.nft"; cc "cc_record_applied_baseline $SB/loaded.nft"; echo A=3 > "$E/conf.d/a.conf"; cc 'cc_apply_begin 120' || echo BEGIN_RC=$?
cp "$E/generated/nftban-boot.nft" "$SB/data/state/commit-confirm/candidate-projection.nft"
nft add element ip nftban blacklist_manual_ipv4 '{ 198.51.100.5 timeout 1h }'; : > "$SB/content.fail"
id=$(sed -n 's/^apply_id=//p' "$SB/data/state/commit-confirm.state"); cc "cc_rollback $id --auto" > "$SB/rb2.out" 2>&1 || echo "failed rc=$?" >> "$SB/rb2.out"
t "no content: rollback done" '! grep -q "^failed rc" "$SB/rb2.out" && grep -qx A=1 "$E/conf.d/a.conf" && grep -qx status=rolled-back "$SB/data/state/commit-confirm.state"'
t "no content: single timed ban kept, network bans of the snapshot" 'in4 blacklist_manual_ipv4 198.51.100.5 && timed ip blacklist_ipv4 203.0.113.224/28'
t "no content: said, with the reason" 'grep -q "Timed bans of networks are those from before the apply.*no netlink" "$SB/rb2.out"'
echo "TOTAL pass=$P fail=$F"
[[ $F -eq 0 ]]
