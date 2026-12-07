#!/usr/bin/env bash
# =============================================================================
# NFTBan - community v3 payload fixtures from the REAL builder (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="generate_community_v3_v1240_fixtures"
# meta:type="script"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-07"
# meta:description="Generates the portal fixtures F1-F7 by running the REAL nftban_community_build_payload_v3 of this tree under controlled inputs, and derives the negatives N1/N2 from F1 with one documented jq edit each (the builder cannot produce them by design). Controlled inputs: fixed clock (a PATH stub for date only; no clock in product code), fixed anonymous_install_id (community_stats.conf), a stub nftban-validate / validate-unit result, temp config/cache trees, PATH stubs for systemctl/nft/dpkg/uname/nproc, and a private mount namespace in which /etc/os-release, /proc/meminfo, /proc/1/cgroup and /var/log/nftban are replaced by fixed files, so no value of the host it runs on can enter a fixture. Needs root + unshare (lab only). Writes <out>/<name>.json (exact wire bytes: what nftban_community_submit passes to curl -d), <out>/MANIFEST.tsv. Sends nothing."
#
# meta:inventory.files="tests/fixtures/community_v3_v1240/"
# meta:inventory.binaries="bash,jq,unshare,mount,sha256sum,git"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# =============================================================================
# Usage (on a lab, as root, inside a git checkout of the builder commit):
#   bash tests/fixtures/community_v3_v1240/generate.sh <out_dir>
set -Eeuo pipefail

if [[ "${1:-}" == "--inner" ]]; then
    # --- inside the private mount namespace: replace host facts with fixed files ------------
    shift
    W="$1"; shift
    mount --make-rprivate /
    mount --bind "$W/host/os-release" /etc/os-release
    mount --bind "$W/host/meminfo" /proc/meminfo
    mount --bind "$W/host/cgroup" /proc/1/cgroup
    mount -t tmpfs none /var/log/nftban 2>/dev/null || true
    [[ -e /.dockerenv ]] && { echo "ERROR: /.dockerenv present; refusing (container fact would leak)" >&2; exit 1; }
    exec bash "$@"
fi

OUT="${1:?usage: generate.sh <out_dir>}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SELF="$REPO/tests/fixtures/community_v3_v1240/generate.sh"
[[ $EUID -eq 0 ]] || { echo "ERROR: needs root (private mount namespace)" >&2; exit 1; }
command -v jq >/dev/null && command -v unshare >/dev/null || { echo "ERROR: jq and unshare are required" >&2; exit 1; }
COMMIT="$(git -C "$REPO" rev-parse HEAD 2>/dev/null)" || { echo "ERROR: run inside a git checkout (the builder commit is recorded)" >&2; exit 1; }
[[ -z "$(git -C "$REPO" status --porcelain -- cli/lib/nftban)" ]] || { echo "ERROR: cli/lib/nftban has uncommitted changes; the fixtures must come from a commit" >&2; exit 1; }
VERSION="$(cat "$REPO/VERSION")"

W="$(mktemp -d -t nftban-cfix.XXXXXX)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$OUT" "$W/host" "$W/bin"
NOW_EPOCH=1796601600                      # 2026-12-07T08:00:00Z, fixed
NOW_ISO="2026-12-07T08:00:00Z"
INSTALL_ID="3f1c2a7e-9b4d-4e8a-a1c6-5d2e8f0b7c91"   # fixed random-format id (not machine-derived)

# fixed host facts (private namespace)
printf 'ID=ubuntu\nVERSION_ID="24.04"\nNAME="Ubuntu"\n' > "$W/host/os-release"
printf 'MemTotal:        4028508 kB\n' > "$W/host/meminfo"
printf '0::/system.slice/nftban-community-stats.service\n' > "$W/host/cgroup"
# PATH stubs
cat > "$W/bin/date" <<EOF
#!/bin/bash
for a in "\$@"; do case "\$a" in +%s) echo $NOW_EPOCH; exit 0 ;; +%Y-%m-%dT%H:%M:%SZ) echo "$NOW_ISO"; exit 0 ;; esac; done
exec /bin/date "\$@"
EOF
cat > "$W/bin/uname" <<'EOF'
#!/bin/sh
case "$1" in -r) echo "6.8.0-48-generic" ;; -m) echo "x86_64" ;; *) echo Linux ;; esac
EOF
printf '#!/bin/sh\necho 2\n' > "$W/bin/nproc"
printf '#!/bin/sh\nexit 0\n' > "$W/bin/dpkg"
# nft: a running host's table list from $NFTBAN_FIX_CASE/nft.tables; no file = the read fails
printf '#!/bin/sh\n[ -f "$NFTBAN_FIX_CASE/nft.tables" ] || exit 1\ncat "$NFTBAN_FIX_CASE/nft.tables"\n' > "$W/bin/nft"
cat > "$W/bin/systemctl" <<'EOF'
#!/bin/bash
v=""; u=""
for a in "$@"; do case "$a" in -*) ;; *) if [[ -z "$v" ]]; then v="$a"; elif [[ -z "$u" ]]; then u="$a"; fi ;; esac; done
f="$NFTBAN_FIX_CASE/systemctl.$v.${u:-none}"
[[ -f "$f" ]] && { cat "$f"; exit 0; }
case "$v" in is-active) echo inactive; exit 3 ;; is-enabled) exit 1 ;; *) exit 0 ;; esac
EOF
chmod 0755 "$W/bin/"*

VJSON_OK='{"schema_version":"1.84.0","status":"protected","service_state":{"nftband":"RUNNING","timer_count":9},"modules":{"ddos":{"config":"enabled","structural":"present","effective":"enforcing"},"portscan":{"config":"enabled","structural":"present","effective":"enforcing"},"loginmon":{"config":"enabled","structural":"present","runtime":"running","effective":"idle"},"botguard":{"config":"enabled","structural":"present","runtime":"running","effective":"observing"},"blacklist":{"manual":{"state":"enforcing"},"feeds":{"state":"loaded"},"geoban":{"state":"enforcing"}}},"consistency":{"kernel_vs_validator":"ok"},"findings":[]}'

# case <name>: a clean tree for one fixture; the normal host (F1) is the base every case edits.
case_tree() {
    C="$W/case.$1"; rm -rf "$C"; mkdir -p "$C/cache/metrics" "$C/validate"
    cp -a "$REPO/cli/lib/nftban" "$C/lib"; mkdir -p "$C/lib/bin"; cp "$REPO/VERSION" "$C/lib/VERSION"
    cp -a "$REPO/etc/nftban" "$C/etc"
    printf 'COMMUNITY_STATS_ENABLED=yes\nCOMMUNITY_STATS_ID="%s"\n' "$INSTALL_ID" > "$C/etc/conf.d/community_stats.conf"
    sed -i 's/^DDOS_ENABLED=.*/DDOS_ENABLED="true"/' "$C/etc/conf.d/ddos/main.conf"
    sed -i 's/^PORTSCAN_ENABLED=.*/PORTSCAN_ENABLED="true"/' "$C/etc/conf.d/portscan/main.conf"
    sed -i 's/^HTTP_BOTGUARD_ENABLED=.*/HTTP_BOTGUARD_ENABLED="true"/' "$C/etc/conf.d/botguard/main.conf"
    sed -i 's/^NFTBAN_RBL_ENABLED=.*/NFTBAN_RBL_ENABLED="YES"/' "$C/etc/conf.d/rbl/main.conf"
    sed -i 's/^NFTBAN_TUNNEL_ENABLED=.*/NFTBAN_TUNNEL_ENABLED="YES"/' "$C/etc/conf.d/tunnel/main.conf"
    sed -i 's/^NFTBAN_MAIL_ENABLED=.*/NFTBAN_MAIL_ENABLED="YES"/' "$C/etc/conf.d/mail.conf"
    printf 'NFTBAN_FEEDS_ENABLED="true"\n' > "$C/etc/nftban.conf.local"
    printf '# watchlist\n198.51.100.5|mail relay|mail|\n203.0.113.7|web||\n' > "$C/etc/conf.d/rbl/watchlist.conf"
    echo '{}' > "$C/cache/metrics/stats.json"
    echo "nftban-rbl-check.timer enabled" > "$C/systemctl.list-unit-files.none"
    echo active > "$C/systemctl.is-active.nftband"
    printf 'table ip nftban\ntable ip6 nftban\n' > "$C/nft.tables"
    validator "$VJSON_OK"
}
validator() {
    if [[ "$1" == none ]]; then printf '#!/bin/sh\nexit 1\n' > "$C/lib/bin/nftban-validate"
    else printf '#!/bin/sh\ncat <<'"'"'J'"'"'\n%s\nJ\n' "$1" > "$C/lib/bin/nftban-validate"; fi
    chmod 0755 "$C/lib/bin/nftban-validate"
}
# emit <name>: run the real builder for the current case, write the exact wire bytes
emit() {
    local body
    body=$(unshare -m bash "$SELF" --inner "$W" -c '
        export NFTBAN_FIX_CASE="$1" PATH="$2:/usr/bin:/bin" NFTBAN_LIB_DIR="$1/lib" NFTBAN_CONFIG_DIR="$1/etc" \
               NFTBAN_CACHE_DIR="$1/cache" NFTBAN_VALIDATE_DIR="$1/validate" NFTBAN_COMMUNITY_CONF="$1/etc/conf.d/community_stats.conf"
        source "$NFTBAN_LIB_DIR/lib/nftban_pro.sh" >/dev/null 2>&1; set +e +u; trap - ERR
        NFTBAN_COMMUNITY_CONF="$1/etc/conf.d/community_stats.conf"   # the module sets the /etc path at load
        nftban_community_build_payload_v3' _ "$C" "$W/bin")
    printf '%s' "$body" > "$OUT/$1.json"      # $(...) strips the trailing newline, as submit does
    jq -e . "$OUT/$1.json" >/dev/null || { echo "ERROR: $1 is not JSON" >&2; exit 1; }
    [[ "$(jq -r .anonymous_install_id "$OUT/$1.json")" == "$INSTALL_ID" ]] || { echo "ERROR: $1: install id not the fixed one" >&2; exit 1; }
    for leak in "198.51.100.5" "203.0.113.7" "mail relay" "$(hostname)"; do
        grep -qF -- "$leak" "$OUT/$1.json" && { echo "ERROR: $1 contains '$leak'" >&2; exit 1; }
    done
    return 0
}

# F1 normal host: every agreed field has a measured value
case_tree F1; emit F1_normal_host
# F2 agreed fields unknown: no validator result, metrics not determinable, RBL config absent,
#    nft table list not readable
case_tree F2; validator none; rm -f "$C/cache/metrics/stats.json" "$C/etc/conf.d/rbl/main.conf" "$C/nft.tables"
emit F2_agreed_fields_unknown
# F3 counts 0: validator IDLE (no OK/WARN/DEGRADED/FATAL status keys), no failed units, empty watchlist
case_tree F3; validator "$(jq -c '.status = "idle"' <<< "$VJSON_OK")"; printf '# watchlist\n' > "$C/etc/conf.d/rbl/watchlist.conf"
emit F3_counts_zero
# F4 last_validate_age_bucket ">7d": no direct validator, the unit result is 8 days old
case_tree F4; validator none; printf '%s\n' "$VJSON_OK" > "$C/validate/last.json"; touch -d "@$((NOW_EPOCH - 8*86400))" "$C/validate/last.json"
emit F4_last_validate_over_7d
# F5 modules differ: DDoS disabled (.local), PortScan fatal (structural missing)
case_tree F5; printf 'DDOS_ENABLED="false"\n' > "$C/etc/conf.d/ddos/main.conf.local"
validator "$(jq -c '.modules.portscan.structural = "missing" | .status = "down"' <<< "$VJSON_OK")"
emit F5_modules_differ
# F6 rbl/rblmon normalised: true / false / unknown
case_tree F6t; emit F6_rbl_true
case_tree F6f; sed -i 's/^NFTBAN_RBL_ENABLED=.*/NFTBAN_RBL_ENABLED="NO"/' "$C/etc/conf.d/rbl/main.conf"; emit F6_rbl_false
case_tree F6u; rm -f "$C/etc/conf.d/rbl/main.conf"; emit F6_rbl_unknown
# F7 duplicate: the F1 inputs built again; must be byte-identical to F1 (same body sent twice)
case_tree F7; emit F7_duplicate_of_F1
cmp -s "$OUT/F1_normal_host.json" "$OUT/F7_duplicate_of_F1.json" || { echo "ERROR: F7 differs from F1 (builder not deterministic)" >&2; exit 1; }

# Negatives: NOT builder output (the builder has no node_id/hostname and no machine-derived id).
# N1 = F1 + a node_id field:
jq -c '. + {node_id: "n-0000000000000000"}' "$OUT/F1_normal_host.json" | tr -d '\n' > "$OUT/N1_F1_plus_node_id.json"
# N2 = F1 with anonymous_install_id = sha256(fake machine-id "0123456789abcdef0123456789abcdef"), the
#      v2-style machine-derived form, instead of the random opt-in UUID:
N2_ID="$(printf '%s' 0123456789abcdef0123456789abcdef | sha256sum | cut -d' ' -f1)"
jq -c --arg id "$N2_ID" '.anonymous_install_id = $id' "$OUT/F1_normal_host.json" | tr -d '\n' > "$OUT/N2_F1_machine_id_install_id.json"

{
    printf '# community v3 fixtures (v1.240). core_version=%s builder_commit=%s payload_created_at=%s\n' "$VERSION" "$COMMIT" "$NOW_ISO"
    printf '# F1-F7: real nftban_community_build_payload_v3 output (exact wire bytes). N1/N2: derived from F1 by the jq edit named in generate.sh.\n'
    printf 'name\tsha256\tbuilder_commit\tcore_version\tpayload_created_at\tsource\n'
    for f in "$OUT"/*.json; do
        n="$(basename "$f" .json)"
        src=builder; [[ "$n" == N* ]] && src="derived-from-F1 (jq, see generate.sh)"
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$(sha256sum "$f" | cut -d' ' -f1)" "$COMMIT" "$VERSION" "$(jq -r .payload_created_at "$f")" "$src"
    done
} > "$OUT/MANIFEST.tsv"
cat "$OUT/MANIFEST.tsv"
