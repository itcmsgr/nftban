#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: `nftban update` installs the DEB with confdef+confold, never confnew
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="update_deb_confold_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-20"
# meta:description="BUG-UPDATE-DEB-FORCE-CONFNEW-REPLACES-OPERATOR-EDITED-CONFFILES (owner 2026-12-20: keep the user's file). Measured on Debian 13 (v1.240.0 -> repack with two changed conffiles): --force-confnew replaced an operator-edited conffile; --force-confdef --force-confold kept it, upgraded the unedited one, never prompted and ended ii. Static and hermetic: every apt-get install of the downloaded package in cli/lib/nftban/cli/cmd_update_methods.sh carries both --force-confdef and --force-confold, none carries --force-confnew, and there are exactly three such lines (force, normal, retry after the dependency fix); S1b: every apt-get install line in the file, including `apt-get --fix-broken install`, carries both (no line without confold); S1c: the same holds for every executable `apt-get install` and `dpkg --configure` line in cli/lib/nftban/cli/cmd_update*.sh (cmd_update.sh, cmd_update_helpers.sh, cmd_update_backup.sh included); the conffile-ack header no longer says nftban update uses --force-confnew. Reads repo files only: no apt, no dpkg, no root."
# meta:input="cli/lib/nftban/cli/cmd_update_methods.sh,scripts/ci/data/conffile-ack.txt"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,grep"
# meta:inventory.files="cli/lib/nftban/cli/cmd_update_methods.sh,cli/lib/nftban/cli/cmd_update.sh,cli/lib/nftban/cli/cmd_update_helpers.sh,cli/lib/nftban/cli/cmd_update_backup.sh,scripts/ci/data/conffile-ack.txt"
# meta:inventory.binaries="bash,grep"
# meta:inventory.env_vars="UDC_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="update_deb_confold_v1241_test"
# meta:ta.owner="core"
# meta:ta.module="update"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="policy-gates"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUBJ="${UDC_SUBJECT_ROOT:-$(cd "$SCRIPT_DIR/../../../.." && pwd)}"
F="$SUBJ/cli/lib/nftban/cli/cmd_update_methods.sh"
ACK="$SUBJ/scripts/ci/data/conffile-ack.txt"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
[[ -r "$F" && -r "$ACK" ]] || { echo "NOT_EXECUTED: subject files missing under $SUBJ"; exit 2; }
echo "subject: $SUBJ"

echo "=== S1: the package install lines ==="
n=0; good=0; bad=""
while IFS= read -r line; do
  # the package itself: apt-get install ... "$tmp_file"
  [[ "$line" == *'apt-get install'* && "$line" == *'"$tmp_file"'* ]] || continue
  n=$((n+1))
  if [[ "$line" == *'--force-confdef'* && "$line" == *'--force-confold'* && "$line" != *'--force-confnew'* ]]; then
    good=$((good+1))
  else
    bad="${bad}${line#"${line%%[![:space:]]*}"} | "
  fi
done < "$F"
[[ $n -eq 3 ]] && ok "three apt-get installs of the package (force, normal, retry)" || no "package install lines" "found $n, want 3"
[[ $good -eq $n && $n -gt 0 ]] && ok "each carries --force-confdef and --force-confold, none --force-confnew" || no "install options" "$bad"

echo "=== S1b: EVERY apt-get install in the file (incl. --fix-broken) carries confdef+confold ==="
m=0; mgood=0; mbad=""
while IFS= read -r line; do
  t="${line#"${line%%[![:space:]]*}"}"
  [[ "$t" == \#* ]] && continue
  [[ "$t" =~ apt-get[[:space:]]([^|\;]*[[:space:]])?install ]] || continue
  m=$((m+1))
  if [[ "$t" == *'--force-confdef'* && "$t" == *'--force-confold'* && "$t" != *'--force-confnew'* ]]; then
    mgood=$((mgood+1))
  else
    mbad="${mbad}${t} | "
  fi
done < "$F"
[[ $m -ge 4 ]] && ok "found $m apt-get install lines (3 package + --fix-broken)" || no "apt-get install lines" "found $m, want >= 4"
[[ $mgood -eq $m && $m -gt 0 ]] && ok "no apt-get install line without --force-confdef --force-confold" || no "apt-get install line without confold" "$mbad"

echo "=== S1c: every executable apt-get install / dpkg --configure in cli/cmd_update*.sh carries confdef+confold ==="
k=0; kgood=0; kbad=""
for uf in "$SUBJ"/cli/lib/nftban/cli/cmd_update*.sh; do
  [[ -r "$uf" ]] || continue
  while IFS= read -r line; do
    t="${line#"${line%%[![:space:]]*}"}"
    [[ "$t" == \#* ]] && continue
    # executable position only: line start, after `if`/`then`/`(`/`$(`/`;`/`&&`/`||` — never inside a quoted message
    if [[ "$t" =~ (^|if[[:space:]]+|then[[:space:]]+|\$\(|[\;\&\|][[:space:]]*)apt-get[[:space:]]([^|\;\"]*[[:space:]])?install([[:space:]]|$) ]] \
       || [[ "$t" =~ (^|if[[:space:]]+|then[[:space:]]+|\$\(|[\;\&\|][[:space:]]*)dpkg[[:space:]]([^|\;\"]*[[:space:]])?--configure([[:space:]]|$) ]]; then
      k=$((k+1))
      if [[ "$t" == *'--force-confdef'* && "$t" == *'--force-confold'* && "$t" != *'--force-confnew'* ]]; then
        kgood=$((kgood+1))
      else
        kbad="${kbad}${uf##*/}: ${t} | "
      fi
    fi
  done < "$uf"
done
# v1.242: 3 dpkg lines; the fourth belonged to the backup restore in 'update repair', which is gone.
[[ $k -ge 7 ]] && ok "found $k executable apt-get install / dpkg --configure lines (4 apt-get + 3 dpkg)" || no "apt-get/dpkg lines" "found $k, want >= 7"
[[ $kgood -eq $k && $k -gt 0 ]] && ok "none without --force-confdef --force-confold" || no "line without confold" "$kbad"

echo "=== S2: no --force-confnew anywhere in the update methods ==="
c=0
while IFS= read -r line; do [[ "$line" == *'force-confnew'* && "$line" != *'#'* ]] && c=$((c+1)); done < "$F"
[[ $c -eq 0 ]] && ok "no executable --force-confnew" || no "--force-confnew still used" "$c line(s)"

echo "=== S3: conffile-ack header states the v1.241 behaviour ==="
grep -q -- '--force-confdef --force-confold since v1.241' "$ACK" \
  && ok "conffile-ack.txt header: nftban update keeps the edited file" || no "conffile-ack.txt header"
grep -qE '^# --force-confnew; plain apt prompts' "$ACK" && no "conffile-ack.txt still says nftban update uses --force-confnew" \
  || ok "old confnew sentence gone"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
