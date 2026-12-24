#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241 decisions do not depend on the language of the system
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="locale_independence_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-23"
# meta:description="v1.241 locale independence: with a system or SSH locale other than English, the PortScan journal reader dropped every line (localized month) and validation refused values (Turkish letter ranges). For each of 17 locales that this host has or that localedef can build in a temp dir, and for a mixed LANG/LC_TIME/LC_NUMERIC case: proves that the locale is really active, then sources the real env.sh and compares month name, decimal number, country codes, letter case and the nft table probe with the C.UTF-8 run. J: the PortScan journal reader starts journalctl with LC_ALL=C without env.sh. G: the Go programs set the locale first in main. A locale that is not available is SKIPPED, never PASS; at least one localized run must be executed. No firewall, unit or network is touched."
# meta:input="lib/env.sh, lib/validation.sh, lib/nft_probe.sh, core/nftban_portscan_classic.sh, cmd/*/main.go (repo, read-only)"
# meta:output="Pass/fail assertions on stdout; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,date,locale,mktemp"
# meta:inventory.files=""
# meta:inventory.binaries="bash,awk,date,locale,localedef,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="locale_independence_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="locale"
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
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0; OUT=""; RC=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1 rc=$RC — $(tr '\n' '|' <<<"$OUT" | tail -c 600)"; }
set -uo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; ROOT="$(cd "$SRC/../../.." && pwd)"
PASS=0; FAIL=0; SKIP=0; RAN=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1"; }
T=$(mktemp -d) || exit 2; trap 'rm -rf -- "$T"' EXIT
mkdir -p "$T/loc" "$T/bin"
printf '#!/bin/sh\necho "table ip nftban {"\necho "}"\n' > "$T/bin/nft"
printf '#!/bin/sh\necho "LC_ALL=$LC_ALL"\necho "-- cursor: s=1"\n' > "$T/bin/journalctl"
chmod 755 "$T/bin/nft" "$T/bin/journalctl"

# The decisions, printed as text. $1: directory of the libraries.
cat > "$T/probe.sh" <<'EOF'
source "$1/lib/env.sh" || exit 90
source "$1/lib/validation.sh" >/dev/null 2>&1 || exit 91
source "$1/lib/nft_probe.sh" >/dev/null 2>&1 || exit 92
set +eEu; trap - ERR
echo "month=$(date -d @1798000000 +%b)"
printf 'number=%.2f\n' 12.75
for c in IT IN CN GR; do nftban_validate_country_code "$c" && echo "$c=valid" || echo "$c=refused"; done
v=directadmin; echo "upper=${v^^} lower=$(echo ABUSEIPDB | tr '[:upper:]' '[:lower:]')"
nftban_nft_probe_table ip nftban >/dev/null 2>&1; echo "table=$? class=${NFTBAN_NFT_PROBE_CLASS:-}"
EOF
run() { # run <VAR=value>...; LP: directory of the built locales, empty for the system ones
    local -a lp=(); [[ -z "$LP" ]] || lp=("LOCPATH=$LP")
    env -i PATH="$T/bin:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$T" NFTBAN_LIB_DIR="$SRC" ${lp[@]+"${lp[@]}"} "$@" bash "$T/probe.sh" "$SRC" 2>&1
}
LP=""; REF="$(run LC_ALL=C.UTF-8)"
if [[ "$REF" == *"month=Dec"* && "$REF" == *"number=12.75"* && "$REF" == *"IT=valid"* && "$REF" == *"table=0"* ]]; then ok "R0 reference run in C.UTF-8"; else no "R0 reference run: $REF"; fi

# active <locale>: rc 0 when the locale is really in use (system, else built in the temp dir).
active() {
    local l="$1" want="${1%.*}"
    LP=""
    if [[ "$(LC_ALL="$l" locale charmap 2>/dev/null)" == UTF-8 && "$(LC_ALL="$l" locale 2>&1)" != *"Cannot set"* ]]; then return 0; fi
    command -v localedef >/dev/null && localedef -i "$want" -f UTF-8 "$T/loc/$l" >/dev/null 2>&1
    [[ -d "$T/loc/$l" ]] || return 1
    LP="$T/loc"
    [[ "$(LOCPATH="$LP" LC_ALL="$l" locale charmap 2>/dev/null)" == UTF-8 ]]
}
echo "=== L. the same decisions in every locale ==="
for l in C en_US.UTF-8 el_GR.UTF-8 de_DE.UTF-8 fr_FR.UTF-8 es_ES.UTF-8 pt_BR.UTF-8 it_IT.UTF-8 tr_TR.UTF-8 ru_RU.UTF-8 zh_CN.UTF-8 zh_TW.UTF-8 ja_JP.UTF-8 ko_KR.UTF-8 ar_SA.UTF-8 hi_IN.UTF-8; do
    LP=""
    if [[ "$l" != C ]] && ! active "$l"; then SKIP=$((SKIP+1)); echo "  - SKIPPED $l: not available here"; continue; fi
    [[ "$l" == C ]] || RAN=$((RAN+1))
    out="$(run LANG="$l" LC_ALL="$l" LANGUAGE="${l%%_*}")"
    if [[ "$out" == "$REF" ]]; then ok "L $l"; else no "L $l: $(tr '\n' '|' <<<"$out")"; fi
done
if active el_GR.UTF-8 && active de_DE.UTF-8; then
    out="$(run LANG=C.UTF-8 LC_TIME=el_GR.UTF-8 LC_NUMERIC=de_DE.UTF-8)"
    if [[ "$out" == "$REF" ]]; then ok "L mixed LANG, LC_TIME and LC_NUMERIC (as SSH forwards them)"; else no "L mixed: $(tr '\n' '|' <<<"$out")"; fi
else SKIP=$((SKIP+1)); echo "  - SKIPPED mixed case"; fi

echo "=== J. the PortScan journal reader ==="
J="$(env -i PATH="$T/bin:/usr/bin:/bin" LC_ALL=el_GR.UTF-8 PORTSCAN_CLASSIC_CURSOR_DIR="$T" bash -c '
    for f in _nftban_portscan_classic_journal_fetch _nftban_portscan_classic_journal_stream; do
        eval "$(awk -v n="$f" "index(\$0, n \"() {\") == 1 {p=1} p {print} p && /^}/ {exit}" "$1")"; done
    _nftban_portscan_classic_log() { :; }
    _nftban_portscan_classic_journal_fetch "$2" 60 >/dev/null; cat "$2"; _nftban_portscan_classic_journal_stream "" 60' _ "$SRC/core/nftban_portscan_classic.sh" "$T/batch" 2>/dev/null)"
if [[ "$(grep -c '^LC_ALL=C$' <<<"$J")" == 2 ]]; then ok "J both reads ask journalctl for English dates"; else no "J: $J"; fi

echo "=== G. the Go programs ==="
for p in nftband nftban-core nftban-installer; do
    b="$(awk '/^func main\(\)/{p=1; next} p{print; if (++n==3) exit}' "$ROOT/cmd/$p/main.go")"
    if [[ "$b" == *'Unsetenv("LANGUAGE")'* && "$b" == *'Setenv("LC_ALL", "C.UTF-8")'* ]]; then ok "G $p"; else no "G $p"; fi
done

echo; echo "PASS=$PASS FAIL=$FAIL SKIPPED=$SKIP localized runs=$RAN"
[[ $RAN -gt 0 ]] || { echo "NOT_EXECUTED: no localized locale is available" >&2; [[ $FAIL -eq 0 ]] && exit 2; }
[[ $FAIL -eq 0 ]]
