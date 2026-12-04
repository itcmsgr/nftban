#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.240 needrestart snippet: oneshot/timer units are never restarted by needrestart
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="needrestart_oneshot_override_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="PKG-NEEDRESTART-RESTARTS-TIMER-ONESHOTS-BLOCKS-DNF. needrestart restarted nftban-maintenance.service (Type=oneshot, timer-run) during dnf update; the restart blocks for a full run. install/needrestart/nftban.conf (shipped as /etc/needrestart/conf.d/nftban.conf) sets override_rc = 0 for every unit in install/systemd/ that is Type=oneshot or triggered by a .timer, plus nftban-firewall-init.service by exact name (owner 2026-12-03: its ExecStop deletes the ip/ip6 nftban tables), derived here from the unit files so a new unit cannot be forgotten; nftband.service (and any other non-oneshot, non-timer unit) stays restartable. The snippet is evaluated with needrestart's own conf.d loader (eval do { local(@ARGV, $/) = $fn; <> }) and override_rc match loop (sorted keys, $rc =~ /$re/, first match wins), quoted from liske/needrestart. Both packages ship it as a conffile (RPM %config(noreplace), DEB conffiles predicate) and the conffile-mutation gate tracks its source."
# meta:input="None (repo source read-only)"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure"
# meta:depends="bash,awk,grep,perl"
# meta:inventory.files="install/needrestart/nftban.conf,install/systemd,packaging/build_nftban.sh,scripts/ci/check-conffile-mutation.sh"
# meta:inventory.binaries="bash,awk,grep,perl"
# meta:inventory.env_vars=""
# meta:inventory.config_files="/etc/needrestart/conf.d/nftban.conf"
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="needrestart_oneshot_override_v1240_test"
# meta:ta.owner="packaging"
# meta:ta.module="needrestart"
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
REPO_ROOT="${REPO_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

SNIP="$REPO_ROOT/install/needrestart/nftban.conf"
UNITS="$REPO_ROOT/install/systemd"
BUILD="$REPO_ROOT/packaging/build_nftban.sh"
GATE="$REPO_ROOT/scripts/ci/check-conffile-mutation.sh"
for f in "$BUILD" "$GATE"; do [[ -f "$f" ]] || { echo "missing: $f"; exit 1; }; done

echo "=== 1. the snippet exists ==="
if [[ -f "$SNIP" ]]; then ok "install/needrestart/nftban.conf present"; else
    no "install/needrestart/nftban.conf missing"; echo "RESULT: PASS=$PASS FAIL=$FAIL"; exit 1; fi

echo "=== 2. list == Type=oneshot or timer-triggered units in install/systemd ==="
# A timer triggers <name>.service unless it names another unit with Unit=.
triggered=""
for t in "$UNITS"/*.timer; do
    u=$(awk -F= '/^Unit=/ {print $2; exit}' "$t")
    [[ -n "$u" ]] || u="$(basename "$t" .timer).service"
    triggered+="$u"$'\n'
done
expected=""; restartable=""
for s in "$UNITS"/*.service; do
    n=$(basename "$s")
    ty=$(awk -F= '/^\[Service\]/ {f=1; next} /^\[/ {f=0} f && /^Type=/ {print $2; exit}' "$s")
    # owner decision 2026-12-03: firewall-init's ExecStop deletes the ip/ip6 nftban tables.
    if [[ "$ty" == oneshot || "$n" == nftban-firewall-init.service ]] || grep -qxF "$n" <<<"$triggered"; then expected+="$n"$'\n'
    else restartable+="$n"$'\n'; fi
done
# unit name -> the anchored regex the snippet must carry (template: instance part is .+)
to_re(){ local n="$1"; n="${n//./\\.}"; n="${n/@\\.service/@.+\\.service}"; printf '^%s$' "$n"; }
exp_re=$(while IFS= read -r n; do if [[ -n "$n" ]]; then to_re "$n"; echo; fi; done <<<"$expected" | LC_ALL=C sort)
got_re=$(sed -nE 's/^\$nrconf\{override_rc\}->\{qr\((.*)\)\} = 0;$/\1/p' "$SNIP" | LC_ALL=C sort)
n_exp=$(grep -c . <<<"$exp_re" || true)
[[ "$n_exp" -ge 20 ]] && ok "derived $n_exp oneshot/timer units (non-vacuous)" || no "derived only $n_exp units"
if [[ "$exp_re" == "$got_re" ]]; then ok "snippet list == derived list ($n_exp entries)"; else
    no "snippet list differs from install/systemd" "$(diff <(echo "$exp_re") <(echo "$got_re") | grep '^[<>]' | tr '\n' ' ')"; fi
other=$(grep -vE '^[[:space:]]*(#|$)' "$SNIP" | grep -vcE '^\$nrconf\{override_rc\}->\{qr\(.*\)\} = 0;$' || true)
[[ "$other" -eq 0 ]] && ok "snippet sets nothing but override_rc = 0 entries" || no "snippet has $other other statements"
grep -qxF 'qr(^nftban-firewall-init\.service$)} = 0;' <(sed 's/^.*->{//' "$SNIP") && ok "nftban-firewall-init.service listed by exact name" || no "nftban-firewall-init.service not listed"
grep -qF 'nftband' <(grep -vE '^[[:space:]]*#' "$SNIP") && no "nftband listed" || ok "nftband.service not listed"
grep -qxF 'nftband.service' <<<"$restartable" && ok "nftband.service is not oneshot/timer (stays restartable)" || no "nftband.service classified oneshot/timer"
# grep -c reads all of its input (no early exit), so the upstream grep never gets SIGPIPE under pipefail.
broad=$(grep -vE '^[[:space:]]*#' "$SNIP" | grep -cE 'qr\(\^nftban\)|qr\(\^nftban[^-]' || true)
if [[ "${broad:-0}" -gt 0 ]]; then no "broad prefix regex present (would match nftband)"; else ok "no broad qr(^nftban) prefix"; fi

echo "=== 3. needrestart's own loader + match loop (perl) ==="
if command -v perl >/dev/null 2>&1; then
    # Loader: needrestart ex/needrestart.conf conf.d block. Match: needrestart override_rc loop
    # (sort keys; next unless $rc =~ /$re/; $restart = value; last). Default = restart (1).
    # shellcheck disable=SC2016  # Perl code, expanded by perl
    pl='our %nrconf; my $fn = shift;
        eval do { local(@ARGV, $/) = $fn; <> }; die "Error parsing $fn: $@" if($@);
        my @k = sort keys %{$nrconf{override_rc}};
        for my $rc (@ARGV) { my $restart = 1;
            foreach my $re (@k) { next unless($rc =~ /$re/); $restart = $nrconf{override_rc}->{$re}; last; }
            print "$rc $restart\n"; }'
    probe=()
    while IFS= read -r n; do if [[ -n "$n" ]]; then probe+=("${n/@.service/@example.service}"); fi; done <<<"$expected$restartable"
    out=$(perl -e "$pl" "$SNIP" "${probe[@]}" 2>&1) && ok "perl evaluates the snippet without error" || no "perl eval failed" "$out"
    bad=""
    while IFS= read -r n; do [[ -z "$n" ]] && continue
        grep -qxF "${n/@.service/@example.service} 0" <<<"$out" || bad+=" $n"; done <<<"$expected"
    [[ -z "$bad" ]] && ok "every oneshot/timer unit resolves to restart=0 (incl. template instance)" || no "not deferred:$bad"
    bad=""
    while IFS= read -r n; do [[ -z "$n" ]] && continue
        grep -qxF "$n 1" <<<"$out" || bad+=" $n"; done <<<"$restartable"
    grep -qxF 'nftban-firewall-init.service 0' <<<"$out" && grep -qxF 'nftban-maintenance.service 0' <<<"$out" \
        && grep -qxF 'nftband.service 1' <<<"$out" && ok "firewall-init 0, maintenance 0, nftband 1" || no "named selection" "$out"
    [[ -z "$bad" ]] && ok "restartable units unaffected ($(grep -c . <<<"$restartable") incl. nftband.service)" || no "wrongly deferred:$bad"
else
    echo "  (perl not installed: loader/match check not executed)"
fi

echo "=== 4. shipped as a conffile in both packages ==="
grep -qF 'install -D -m 0644 install/needrestart/nftban.conf %{buildroot}/etc/needrestart/conf.d/nftban.conf' "$BUILD" && ok "RPM %install stages it" || no "RPM install line"
grep -qxF '%config(noreplace) /etc/needrestart/conf.d/nftban.conf' "$BUILD" && ok "RPM %files: %config(noreplace)" || no "RPM %config(noreplace)"
grep -qF 'install -m 0644 "${PROJECT_ROOT}/install/needrestart/nftban.conf" "${deb_root}/etc/needrestart/conf.d/"' "$BUILD" && ok "DEB stages it" || no "DEB install line"
grep -qF '"${deb_root}/etc/needrestart/conf.d"' "$BUILD" && ok "DEB creates etc/needrestart/conf.d" || no "DEB mkdir"
grep -qxF '            [ -f etc/needrestart/conf.d/nftban.conf ] && echo etc/needrestart/conf.d/nftban.conf' "$BUILD" && ok "DEB conffiles predicate lists it" || no "DEB conffiles"
grep -qF '$0 == "install/needrestart/nftban.conf" { print; next }' "$GATE" && ok "conffile-mutation gate tracks its source" || no "mutation gate"

echo ""
echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
