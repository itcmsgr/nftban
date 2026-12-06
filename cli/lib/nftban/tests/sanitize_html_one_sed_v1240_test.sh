#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 nftban_sanitize_html: one sed process, same bytes
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="sanitize_html_one_sed_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 (REPORT-HTML-SANITIZER-PROCESS-OVERHEAD). nftban_sanitize_html (lib/validation.sh) piped printf through five chained sed processes. The report generators stopped calling it per field in fa6ecfcd7 (inline _nftban_report_esc, bound to this function by ESCAPING_INLINE_MATCHES_AUTHORITY); the remaining caller is sbin/nftban-service-alert. It now runs ONE sed with the same five -e expressions in the same order (& first). Sources the REAL validation.sh and puts a recording sed shim first on PATH (it execs the real sed). Asserts exactly one sed process per call, and byte-identical output (compared as hex, so trailing newlines count) against the previous five-stage chain, run inline as the reference, over: the eleven exact-output cases of test_validation.sh, multi-line input, input with and without a final newline, a lone newline, a backslash, sed-special text (\\1, /, &&), UTF-8, and a 64 KB mixed string. Explicitly no bash ${v//p/r} form: in bash 5.2+ an unescaped & in the replacement expands to the match. No network, no firewall change."
# meta:input="cli/lib/nftban/lib/validation.sh (repo, read-only); temp dir"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,sed,od,mktemp"
# meta:inventory.files="cli/lib/nftban/lib/validation.sh"
# meta:inventory.binaries="bash,sed,od,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="sanitize_html_one_sed_v1240_test"
# meta:ta.owner="reporting"
# meta:ta.module="validation"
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
IFS=$'\n\t'

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
SRC="$REPO_ROOT/cli/lib/nftban/lib/validation.sh"

W="$(mktemp -d)"; trap 'rm -rf -- "${W:?}"' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  [PASS] $1"; }
no(){ FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }

REAL_SED="$(command -v sed)"
mkdir -p "$W/bin"
cat > "$W/bin/sed" <<EOF
#!/bin/bash
printf 'x\n' >> "$W/sed.calls"
exec "$REAL_SED" "\$@"
EOF
chmod 0755 "$W/bin/sed"

# The previous five-stage form, run inline as the reference (not read from git).
ref_sanitize() {
    printf '%s' "$1" | \
        sed 's/&/\&amp;/g' | \
        sed 's/</\&lt;/g' | \
        sed 's/>/\&gt;/g' | \
        sed 's/"/\&quot;/g' | \
        sed "s/'/\&#39;/g"
}

# new_hex <input>: hex of the subject's stdout (bytes, including trailing newlines),
# with the sed shim first on PATH; the shim counts processes.
new_hex() {
    PATH="$W/bin:$PATH" bash -c 'set -Eeuo pipefail; source "$1" >/dev/null 2>&1; nftban_sanitize_html "$2"' _ "$SRC" "$1" \
        | od -An -tx1 -v | tr -d ' \n'
}
ref_hex() { ref_sanitize "$1" | od -An -tx1 -v | tr -d ' \n'; }

big="$(for i in $(seq 1 2048); do printf '<a href="x?a=%d&b=2">it'"'"'s</a>' "$i"; done)"
CASES=(
    'curl&jq' 'A&B' '<' '>' '"quoted"' "it's" '<script>' '<>&"'"'" '&amp;' '' 'plain text 123'
    $'line one <b>\nline two & "three"'
    $'trailing newline <x>\n'
    $'\n'
    'back\slash \1 / && \&'
    'ünïcødé <€> “quotes”'
    "$big"
)
EXPECT=( 'curl&amp;jq' 'A&amp;B' '&lt;' '&gt;' '&quot;quoted&quot;' 'it&#39;s' '&lt;script&gt;'
    '&lt;&gt;&amp;&quot;&#39;' '&amp;amp;' '' 'plain text 123' )

echo "=== v1.240 nftban_sanitize_html: one sed, byte-identical ==="
for i in "${!CASES[@]}"; do
    in="${CASES[$i]}"
    more=""; (( ${#in} > 24 )) && more="..., ${#in} chars"
    label="case $i ($(printf '%q' "${in:0:24}")$more)"
    : > "$W/sed.calls"
    n="$(new_hex "$in")"
    calls="$(awk 'END{print NR}' "$W/sed.calls")"
    r="$(ref_hex "$in")"
    [[ "$n" == "$r" ]] && ok "$label: byte-identical to the five-stage chain" || no "$label: differs (new=$n ref=$r)"
    [[ "$calls" == 1 ]] && ok "$label: one sed process" || no "$label: $calls sed processes"
    if (( i < ${#EXPECT[@]} )); then
        want="$(printf '%s' "${EXPECT[$i]}" | od -An -tx1 -v | tr -d ' \n')"
        [[ "$n" == "$want" ]] && ok "$label: exact expected output" || no "$label: want '${EXPECT[$i]}'"
    fi
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
((FAIL == 0))
