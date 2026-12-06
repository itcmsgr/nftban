#!/usr/bin/env bash
# =============================================================================
# NFTBan — P12-E01 + OPEN-STALE-CONFFILE-ARTIFACT-SEMANTIC-REENTRY: displaced config recovery
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="displaced-config-report-p12e01-v1240-test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="P12-E01 + OPEN-STALE-CONFFILE-ARTIFACT-SEMANTIC-REENTRY (v1.240, owner decisions 2026-12-06). Drives the REAL lib/displaced_config.sh (report + heal), the REAL nftban_health_check_config and the REAL _collect_config_divergence against a sandbox /etc/nftban, with a stub `nftban` that records each ban call. Asserts: missing blacklist entries are re-banned through `nftban ban` with their original comment, entries already active are skipped, a refused entry is logged and never forced, a transient failure keeps the file for the next run; displaced whitelist entries are reported as needs-review and NOT restored or moved; .local copies and nftables.conf.* are archived (a differing .local names its keys); every handled file is moved to backups/displaced/<UTC>/<relative path> mode 0600; actions reach the installer log; a second heal is a no-op; the health WARNING is gone after heal except the whitelist review. Sandbox only; documentation IPs; no traffic, no firewall change."
# meta:inventory.files="cli/lib/nftban/lib/displaced_config.sh,cli/lib/nftban/core/nftban_health_checks_config.sh,cli/lib/nftban/cli/cmd_support.sh"
# meta:inventory.privileges="none"
# meta:ta.id="displaced_config_report_p12e01_v1240_test"
# meta:ta.owner="packaging"
# meta:ta.module="install-update-package"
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

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
LIBDIR="$REPO_ROOT/cli/lib/nftban"
DLIB="$LIBDIR/lib/displaced_config.sh"
HCFG="$LIBDIR/core/nftban_health_checks_config.sh"
SUPPORT="$LIBDIR/cli/cmd_support.sh"

PASS=0; FAIL=0
ok(){ echo "  ✅ $1"; PASS=$((PASS+1)); }
no(){ echo "  ❌ $1"; [ -n "${2:-}" ] && echo "       $2"; FAIL=$((FAIL+1)); }
has(){ case "$1" in *"$2"*) return 0;; esac; return 1; }

W=$(mktemp -d)
_owner=$$
trap '[ "$$" = "$_owner" ] && rm -rf "$W"' EXIT

C="$W/etc"; B="$W/backups/displaced"; LOG="$W/installer.log"; CALLS="$W/calls"
mkdir -p "$W/backups" "$W/bin"
: > "$CALLS"; : > "$LOG"

# Stub of the normal ban path: records the call; 192.0.2.66 is refused the way the real path
# refuses a documentation address; 203.0.113.99 fails transiently unless $W/ipc-up exists;
# anything else is persisted into blacklist.d/99-manual.conf ("IP  # reason").
cat > "$W/bin/nftban" <<STUB
#!/usr/bin/env bash
[ "\$1" = ban ] || exit 9
ip="\$2"; reason="\$4"
printf '%s|%s\n' "\$ip" "\$reason" >> "$CALLS"
case "\$ip" in
  192.0.2.66) echo "Error: refusing to persist non-public/non-bannable address \$ip to blacklist (reserved-doc-or-cgnat)"; exit 1 ;;
  203.0.113.99) [ -e "$W/ipc-up" ] || { echo "Error: failed to ban via IPC: connection refused"; exit 1; } ;;
esac
printf '%s  # %s\n' "\$ip" "\$reason" >> "$C/blacklist.d/99-manual.conf"
exit 0
STUB
chmod +x "$W/bin/nftban"

mkdir -p "$C/whitelist.d" "$C/blacklist.d" "$C/conf.d/rbl" "$C/conf.d/ddos" "$C/patterns.d/botscan"
printf '# active\n192.0.2.1   # kept\n' > "$C/whitelist.d/99-manual.conf"
printf '# saved\n192.0.2.1\n198.51.100.20  # office\n' > "$C/whitelist.d/99-manual.conf.rpmsave"
printf '192.0.2.1\n' > "$C/whitelist.d/10-old.conf.dpkg-old"
printf '# active\n203.0.113.0/24  # feed\n' > "$C/blacklist.d/99-manual.conf"
printf '# saved\n198.51.100.7  # brute force 2026-07\n203.0.113.0/24\n192.0.2.66  # doc addr\n-rf\n' \
    > "$C/blacklist.d/99-manual.conf.rpmsave"
printf '203.0.113.99  # scanner\n' > "$C/blacklist.d/40-extra.conf.rpmorig"
printf 'table ip nftban { }\n' > "$C/nftables.conf.rpmsave"
printf 'RBL_ENABLED="false"\nRBL_CACHE=3600\n' > "$C/conf.d/rbl/main.conf"
printf '# default\nRBL_ENABLED=false\n' > "$C/conf.d/rbl/main.conf.local.rpmsave"
printf 'DDOS_SYN_LIMIT=100\n' > "$C/conf.d/ddos/main.conf"
printf 'DDOS_SYN_LIMIT=500\nDDOS_EXTRA=1\n' > "$C/conf.d/ddos/main.conf.local.dpkg-old"
printf 'a|b\n' > "$C/patterns.d/botscan/scanner.patterns.rpmsave"

dsp() { # $1 = report|heal ; prints the check output then "rc=N"
    (
        export NFTBAN_CONFIG_DIR="$C" NFTBAN_DISPLACED_BACKUP_DIR="$B" NFTBAN_DISPLACED_LOG="$LOG" \
               NFTBAN_DISPLACED_NFTBAN_BIN="$W/bin/nftban"
        set -Eeuo pipefail; IFS=$'\n\t'   # the CLI's strict mode
        # shellcheck disable=SC1090
        . "$DLIB"
        r=0; nftban_displaced_config_check "$1" || r=$?
        echo "rc=$r"
    ) 2>&1
}
# shellcheck disable=SC2030,SC2031,SC2034  # globals read by the sourced health check, per subshell
health() {
    (
        set +e
        HEALTH_OK=0; HEALTH_WARNING=1; HEALTH_ERROR=2
        declare -A NFTBAN_HEALTH_ISSUES=() NFTBAN_HEALTH_RESULTS=()
        NFTBAN_HEALTH_ERRORS=(); NFTBAN_HEALTH_WARNINGS=()
        export NFTBAN_CONFIG_DIR="$C" NFTBAN_DATA_DIR="$W/data" NFTBAN_LIB_DIR="$LIBDIR"
        # shellcheck disable=SC1090
        . "$HCFG"
        set +e
        nftban_health_check_config >/dev/null 2>&1
        for _m in "${NFTBAN_HEALTH_WARNINGS[@]+"${NFTBAN_HEALTH_WARNINGS[@]}"}"; do echo "W:$_m"; done
        for _m in "${NFTBAN_HEALTH_ERRORS[@]+"${NFTBAN_HEALTH_ERRORS[@]}"}"; do echo "E:$_m"; done
    )
}
treesum() { (cd "$C" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum); }

echo "── R1  report: every displaced file is named, nothing changes ──────────"
if [ ! -f "$DLIB" ]; then
    no "lib/displaced_config.sh missing — no shared check exists" ""
    echo; echo "══ RESULT: PASS=$PASS FAIL=$FAIL ══"; exit 1
fi
SUM0=$(treesum)
OUT=$(dsp report)
if has "$OUT" "blacklist.d/99-manual.conf.rpmsave: 3 entries missing from the active blacklist"; then
    ok "blacklist: 3 missing entries counted (the active 203.0.113.0/24 is not)"; else no "blacklist count" "$OUT"; fi
if has "$OUT" "whitelist.d/99-manual.conf.rpmsave: 198.51.100.20 (# office) needs review"; then
    ok "whitelist: missing entry reported as needs review"; else no "whitelist review line" "$OUT"; fi
if has "$OUT" "nftables.conf.rpmsave: older release ruleset"; then ok "nftables.conf.rpmsave named"; else no "nftables line" "$OUT"; fi
if has "$OUT" "conf.d/ddos/main.conf.local.dpkg-old: displaced override, not applied (keys differing from main.conf: DDOS_SYN_LIMIT DDOS_EXTRA)"; then
    ok ".local: differing keys named"; else no ".local keys" "$OUT"; fi
if has "$OUT" "scanner.patterns"; then no "patterns.d reported (BotScan owns it)" "$OUT"; else ok "patterns.d left to BotScan"; fi
if has "$OUT" "rc=1"; then ok "report rc=1 with findings"; else no "report rc" "$OUT"; fi
if [ "$(treesum)" = "$SUM0" ]; then ok "report changed nothing"; else no "report mutated the tree" ""; fi
if [ -s "$CALLS" ]; then no "report called nftban ban" "$(cat "$CALLS")"; else ok "report made no ban call"; fi

echo "── R2  health diagnostics WARNING uses the same check ─────────────────"
HO=$(health)
if has "$HO" "W:Config issues: " && has "$HO" "Displaced file NOT loaded: blacklist.d/99-manual.conf.rpmsave"; then
    ok "health: WARNING lists the displaced blacklist"; else no "health warning" "$HO"; fi

echo "── H1  heal: blacklist restored via nftban ban, refusals logged ────────"
OUT=$(dsp heal)
CL=$(cat "$CALLS")
if has "$CL" "198.51.100.7|brute force 2026-07"; then ok "198.51.100.7 re-banned with its original comment"; else no "restore call/comment" "$CL"; fi
if has "$(cat "$C/blacklist.d/99-manual.conf")" "198.51.100.7  # brute force 2026-07"; then
    ok "entry persisted in the active blacklist with the comment"; else no "not persisted" ""; fi
if has "$CL" "203.0.113.0/24|"; then no "active entry was re-banned (dedup broken)" ""; else ok "entry already active: not re-banned"; fi
if has "$OUT" "REFUSED blacklist entry 192.0.2.66 from blacklist.d/99-manual.conf.rpmsave: Error: refusing to persist non-public"; then
    ok "refused entry logged with the ban path's reason"; else no "refusal line" "$OUT"; fi
if has "$OUT" "REFUSED blacklist entry -rf"; then ok "an option-shaped entry is refused"; else no "invalid entry" "$OUT"; fi
if has "$CL" "-rf|"; then no "-rf reached nftban" ""; else ok "-rf never reached the ban path"; fi
if has "$OUT" "FAILED blacklist entry 203.0.113.99" && has "$OUT" "KEPT blacklist.d/40-extra.conf.rpmorig"; then
    ok "transient failure: entry kept for the next run"; else no "transient handling" "$OUT"; fi
if [ -f "$C/blacklist.d/40-extra.conf.rpmorig" ]; then ok "failed file stays in place"; else no "failed file moved" ""; fi

echo "── H2  heal: archive + whitelist untouched ────────────────────────────"
A=$(find "$B" -mindepth 1 -maxdepth 1 -type d -print -quit 2>/dev/null)
for rel in blacklist.d/99-manual.conf.rpmsave nftables.conf.rpmsave conf.d/rbl/main.conf.local.rpmsave \
           conf.d/ddos/main.conf.local.dpkg-old whitelist.d/10-old.conf.dpkg-old; do
    if [ -n "$A" ] && [ -f "$A/$rel" ] && [ ! -e "$C/$rel" ]; then ok "moved to backups/displaced/<UTC>/$rel"
    else no "not archived: $rel" "$(ls -R "$B" 2>&1)"; fi
done
if [ "$(stat -c '%a' "$A/nftables.conf.rpmsave" 2>/dev/null)" = 600 ]; then ok "archived file mode 0600"; else no "archive mode" ""; fi
if [ -f "$C/whitelist.d/99-manual.conf.rpmsave" ]; then ok "whitelist file with a missing entry stays (review pending)"
else no "whitelist file moved before review" ""; fi
if has "$(cat "$C/whitelist.d/99-manual.conf")" "198.51.100.20"; then no "whitelist entry auto-restored" ""; else ok "whitelist entry NOT restored"; fi
if has "$OUT" "WARNING: ARCHIVED conf.d/ddos/main.conf.local.dpkg-old" && has "$OUT" "DDOS_SYN_LIMIT DDOS_EXTRA"; then
    ok "differing .local: archived + warning names the keys"; else no ".local warning" "$OUT"; fi
if has "$OUT" "ARCHIVED conf.d/rbl/main.conf.local.rpmsave" && has "$OUT" "(same values as main.conf)"; then
    ok ".local equal to the default: archived quietly"; else no ".local same" "$OUT"; fi
LG=$(cat "$LOG")
if has "$LG" "[displaced-config] RESTORED blacklist entry 198.51.100.7" && has "$LG" "REFUSED blacklist entry 192.0.2.66"; then
    ok "actions appended to the installer log"; else no "installer log" "$LG"; fi

echo "── H3  retry after the transient failure, then idempotence ────────────"
touch "$W/ipc-up"
OUT=$(dsp heal)
if has "$OUT" "RESTORED blacklist entry 203.0.113.99" && [ ! -e "$C/blacklist.d/40-extra.conf.rpmorig" ]; then
    ok "next run restores the kept entry and archives its file"; else no "retry" "$OUT"; fi
N1=$(wc -l < "$CALLS"); SUM1=$(treesum)
OUT=$(dsp heal)
N2=$(wc -l < "$CALLS")
if [ "$N1" = "$N2" ]; then ok "second heal: no ban call"; else no "second heal called nftban" "$N1 -> $N2"; fi
if has "$OUT" "RESTORED" || has "$OUT" "ARCHIVED"; then no "second heal acted" "$OUT"; else ok "second heal: nothing restored or archived"; fi
if [ "$(treesum)" = "$SUM1" ]; then ok "second heal: config tree unchanged"; else no "second heal changed the tree" ""; fi

echo "── H4  health after heal: only the whitelist review remains ────────────"
HO=$(health)
if has "$HO" "needs review"; then ok "whitelist review still reported"; else no "review line gone" "$HO"; fi
if has "$HO" "blacklist.d/" || has "$HO" "nftables.conf." || has "$HO" ".local."; then no "healed files still warned" "$HO"
else ok "no WARNING for healed files"; fi

echo "── H5  NEGATIVE CONTROL: a clean tree reports nothing ─────────────────"
C2="$W/clean"; mkdir -p "$C2/whitelist.d"; printf '192.0.2.1\n' > "$C2/whitelist.d/99-manual.conf"
OUT=$(C="$C2"; dsp report)
if [ "$OUT" = "rc=0" ]; then ok "clean tree: no finding, rc=0"; else no "clean tree reported" "$OUT"; fi

echo "── P1  backups/ is root's: no nftban:nftban sweep descends into it ────"
PFN=$(awk '/^perms_enforce_var_files\(\)/{f=1} f{print} f&&/^\}/{exit}' "$LIBDIR/core/nftban_permissions.sh")
NP=$(printf '%s\n' "$PFN" | grep -cF -- '-path "$PERMS_VAR/backups" -prune' || true)
if [ "${NP:-0}" -eq 2 ]; then ok "perms_enforce_var_files prunes backups/ in both sweeps"; else no "backups/ not pruned (count=$NP)" ""; fi
GEN=$(grep -F 'find "/var/lib/nftban" -type f' "$LIBDIR/setup/fhs-permissions.sh" || true)
MISS=$(printf '%s\n' "$GEN" | awk -v s='-not -path "/var/lib/nftban/backups/*"' 'index($0, s) == 0 { n++ } END { print n + 0 }')
if [ -n "$GEN" ] && [ "$MISS" -eq 0 ]; then
    ok "generated fhs-permissions.sh excludes backups/ from the /var/lib/nftban sweep"
else no "generated sweep descends into backups/" "$GEN"; fi
if grep -qF '_nftban_fhs_exact dir root:root 0700 "/var/lib/nftban/backups/displaced"' "$LIBDIR/setup/fhs-state-policy.sh"; then
    ok "fhs-state-policy declares backups/displaced root:root 0700"; else no "state policy lacks backups/displaced" ""; fi

echo "── W1  wiring: every repair path calls the same heal ──────────────────"
HEAL='nftban_displaced_config_check heal'
NB=$(grep -cF "$HEAL" "$REPO_ROOT/packaging/build_nftban.sh" || true)
if [ "${NB:-0}" -eq 2 ]; then ok "RPM post + posttrans run the heal"; else no "RPM scriptlets heal count=$NB (want 2)" ""; fi
if grep -qF "$HEAL" "$REPO_ROOT/packaging/deb/postinst"; then ok "DEB postinst runs the heal"; else no "DEB postinst lacks the heal" ""; fi
if grep -qF "$HEAL" "$LIBDIR/helpers/autoheal.sh"; then ok "maintenance autoheal runs the heal"; else no "autoheal lacks the heal" ""; fi
if grep -qF 'nftban_displaced_config_check "$mode"' "$LIBDIR/cli/cmd_health_core.sh" \
   && grep -qF 'nftban_health_fix_displaced || true' "$LIBDIR/cli/cmd_health_core.sh"; then
    ok "nftban health fix displaced (and fix all) run the heal"; else no "health fix wiring" ""; fi

echo "── S1  support bundle lists displaced files ───────────────────────────"
FN="$W/div.sh"
awk '/^_collect_config_divergence\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$SUPPORT" > "$FN"
SB=$(
    (
        set +e; _support_log(){ :; }; export NFTBAN_CONFIG_DIR="$C"
        # shellcheck disable=SC1090
        . "$FN"; _collect_config_divergence "$W/b1"
    ) >/dev/null 2>&1
    cat "$W/b1/config-divergence/config-divergence.txt" 2>/dev/null
)
SEC=$(printf '%s\n' "$SB" | awk '/^=== Displaced Files/{f=1;next} f&&/^===/{exit} f')
if has "$SEC" "FOUND: $C/whitelist.d/99-manual.conf.rpmsave "; then ok "support lists the remaining displaced file"
else no "support section" "$SEC"; fi

echo
echo "══ RESULT: PASS=$PASS FAIL=$FAIL ══"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
