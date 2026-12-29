#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.242 a broken download never replaces a stored list (shell downloaders)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="feeds_broken_list_shell_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-29"
# meta:description="v1.242. The REAL nftban_feeds_update_single (fallback without nftban-core) and the REAL nftban_geoban_fetch_bash with a stub curl: an empty body, comments only, a web page, binary data, mostly unusable text, an error page or a cut transfer keeps the stored list byte for byte and fails; a list of three entries, a list with a heading and a much smaller list are stored. Runs in the locales C, en_US, el_GR and zh_CN where they exist. Temp dirs only; no network, no firewall change."
# meta:input="None (repo source read-only; temp dirs)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,grep,cmp"
# meta:inventory.files="cli/lib/nftban/core/nftban_feeds.sh,cli/lib/nftban/core/nftban_geoban.sh"
# meta:inventory.binaries="bash,awk,grep,cmp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="feeds_broken_list_shell_v1242_test"
# meta:ta.owner="core"
# meta:ta.module="feeds"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="policy-gates"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -Eeuo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CORE="$(cd "$TEST_DIR/../core" && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/feeds" "$W/geo" "$W/cache" "$W/track"

# curl: FAKE_RC 22 = an HTTP error (only with -f, else the page is the answer), 18 = a cut transfer
cat > "$W/bin/curl" <<'EOF'
#!/usr/bin/env bash
out=/dev/stdout; fail=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out="$2"; shift ;;
        --*) ;;
        -*f*) fail=1 ;;
    esac
    shift
done
cat "$FAKE_BODY" > "$out"
[[ "${FAKE_RC:-0}" == 22 && $fail -eq 0 ]] && exit 0
exit "${FAKE_RC:-0}"
EOF
chmod 755 "$W/bin/curl"

# a "}" at the start of a line inside a here-document does not end the function
fn(){ awk -v f="$1()" 'index($0, f) == 1 {p=1} p {print} doc && $0 == "EOF" {doc=0; next} p && /<<EOF$/ {doc=1} p && !doc && /^}/ {exit}' "$2"; }
FEED_FN="$(fn _nftban_feeds_list_problem "$CORE/nftban_feeds.sh")
$(fn nftban_feeds_update_single "$CORE/nftban_feeds.sh")"
GEO_FN="$(fn nftban_geoban_fetch_bash "$CORE/nftban_geoban.sh")"
[[ "$FEED_FN" == *nftban_feeds_update_single* && -n "$GEO_FN" ]] || { echo "functions not found"; exit 1; }

run_feed(){ # -> exit code of the real function
    env PATH="$W/bin:$PATH" LC_ALL="$LOC" FAKE_BODY="$W/body" FAKE_RC="$1" W="$W" bash -c '
        set -Eeuo pipefail
        NFTBAN_CORE_BIN="$W/none"; NFTBAN_FEEDS_STORAGE_DIR="$W/feeds"; NFTBAN_FEEDS_CONFIG="$W/feeds.conf"
        nftban_feeds_get_property(){ case "$2" in URL) echo https://example.invalid/x ;; ENABLED) echo true ;; esac; }
        nftban_feeds_log(){ echo "$*" >> "$W/log"; }
        nftban_mktemp_dir(){ mktemp -d "$W/dl.XXXXXX"; }
        chown(){ :; }
        eval "$1"; nftban_feeds_update_single T true' _ "$FEED_FN" >/dev/null 2>&1
}
run_geo(){
    env PATH="$W/bin:$PATH" LC_ALL="$LOC" FAKE_BODY="$W/body" FAKE_RC="$1" W="$W" bash -c '
        set -Eeuo pipefail
        GEOBAN_CACHE_DIR="$W/cache"; GEOBAN_FILES_DIR="$W/geo"; GEOBAN_TRACKING_DIR="$W/track"
        nftban_info(){ :; }; nftban_warn(){ :; }; nftban_success(){ :; }; nftban_error(){ echo "$*" >> "$W/log"; }
        chown(){ :; }
        eval "$1"; nftban_geoban_fetch_bash XX ban' _ "$GEO_FN" >/dev/null 2>&1
}
list(){ local i; for ((i = 0; i < $1; i++)); do echo "11.$((i / 250)).$((i % 250)).0/24"; done; }
list 400 > "$W/old.feed"
{ echo "# IP Ranges: 400"; list 400; } > "$W/old.geo"
printf 'FEEDS_MIN_ENTRIES="10"\n' > "$W/feeds.conf"

check(){ # kind want(keep|store) name [curl rc]
    local kind="$1" want="$2" name="$3" crc="${4:-0}" rc=0 f="$W/feeds/t.txt"
    [[ "$kind" == geo ]] && f="$W/geo/50-ban-XX.conf"
    cp "$W/old.$kind" "$f"; : > "$W/log"
    "run_$kind" "$crc" || rc=$?
    if [[ "$want" == keep ]]; then
        if [[ $rc -ne 0 ]] && cmp -s "$W/old.$kind" "$f" && [[ -s "$W/log" ]]; then
            ok "[$LOC] $kind: $name: refused, reason logged, stored list unchanged"
        else
            no "[$LOC] $kind: $name" "rc=$rc, $(grep -c '^11' "$f" || true) of 400 entries left"
        fi
    elif [[ $rc -eq 0 && "$(grep '^11' "$f" | sort)" == "$(grep '^11' "$W/body" | sort)" ]]; then
        ok "[$LOC] $kind: $name: stored"
    else
        no "[$LOC] $kind: $name" "rc=$rc: $(tail -n 1 "$W/log")"
    fi
}

have=$(locale -a 2>/dev/null || true)
for LOC in C en_US.UTF-8 el_GR.UTF-8 zh_CN.UTF-8; do
    if [[ "$LOC" != C ]] && ! grep -qix "${LOC%.*}.utf-\?8" <<<"$have"; then
        echo "  - $LOC is not installed: not run"; continue
    fi
    for kind in feed geo; do
        : > "$W/body";                                             check $kind keep "empty body"
        printf '<html>\n<body>blocked</body>\n' > "$W/body";       check $kind keep "web page"
        { echo '<pre>'; list 300; } > "$W/body";                   check $kind keep "web page with addresses"
        { list 300; printf '\000\001\377 junk\n'; } > "$W/body";   check $kind keep "binary with addresses"
        { list 12; for ((i = 0; i < 60; i++)); do echo "try later"; done; } > "$W/body"; check $kind keep "text with 12 addresses"
        for ((i = 0; i < 40; i++)); do echo "999.1.$i.0/99"; done > "$W/body"; check $kind keep "no address in range"
        list 200 > "$W/body";                                      check $kind keep "cut transfer" 18
        list 300 > "$W/body";                                      check $kind keep "error page" 22
        list 3 > "$W/body";                                        check $kind store "three entries"
        list 40 > "$W/body";                                       check $kind store "much smaller list"
    done
    printf '# comment only\n' > "$W/body";                         check feed keep "comments only"
    { echo "network"; list 5; } > "$W/body";                       check feed store "heading without a comment sign"
done

echo ""
echo "TOTAL: pass=$PASS fail=$FAIL"
[[ $FAIL -eq 0 ]]
