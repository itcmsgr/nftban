#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.239: /etc/tmpfiles.d/nftban.conf override check (health + auto-heal)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="tmpfiles_override_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="BUG-ETC-TMPFILES-NFTBAN-CONF-MASKS-PACKAGED-FHS-SPEC (owner design 2026-11-30; measured srv2: a byte-identical v1.38.0 /etc/tmpfiles.d/nftban.conf masked the packaged rules, feeds/ lost 2750 and the daemon could not write full-sync.status). Drives the REAL nftban_tmpfiles_override_check (lib/tmpfiles_override.sh) against a temp tree: fake /etc/tmpfiles.d, /usr/lib/tmpfiles.d, rule paths and backup dir, stub systemd-tmpfiles. Arms: A1 no override -> nothing; A2 verified obsolete copy (report) -> named with affected paths, file kept; A3 heal -> backed up (0600, same sha256), removed, packaged rules applied exactly once, recorded in heal.log; A4 heal refused when the backup parent is group-writable (file kept, nothing applied); A5 unknown override with a matching layout -> no output, kept; A6 unknown override, mode differs -> one warning naming path and effect, kept (also in heal mode, nothing applied); A7 unknown override, packaged rule missing -> named; A8 byte-identical copy of the packaged file -> nothing; R1 the shipped sha256 list holds the srv2 v1.38.0 copy and the current packaged file; R2 health check and auto-heal call the one check; R3 the feed-sync operator line exists in the status reader (behaviour: Go tests). On a tree without the lib (origin/main before v1.239) it FAILS. Temp dir only; no firewall, /etc or service change."
# meta:input="None (repo source read-only; temp dir)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,sha256sum,awk,stat"
# meta:inventory.files="cli/lib/nftban/lib/tmpfiles_override.sh,cli/lib/nftban/data/tmpfiles_nftban_conf_shipped.list,install/systemd/tmpfiles.d/nftban.conf"
# meta:inventory.binaries="bash,sha256sum,awk,stat"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="tmpfiles_override_v1239_test"
# meta:ta.owner="core"
# meta:ta.module="fhs"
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
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO="$(cd "$LIBROOT/../../.." && pwd)"
LIB="$LIBROOT/lib/tmpfiles_override.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT

echo "=== tmpfiles_override_v1239_test ==="
if [[ ! -r "$LIB" ]]; then
    no "T0 lib/tmpfiles_override.sh present" "absent: $LIB"
    echo "PASS=$PASS FAIL=$FAIL"; exit 1
fi
ok "T0 lib/tmpfiles_override.sh present"
# shellcheck source=../lib/tmpfiles_override.sh
source "$LIB"

ME=$(id -un); GR=$(id -gn)
sha(){ local s; s=$(sha256sum -- "$1"); printf '%s' "${s%% *}"; }

# Fixture: the packaged rules (feeds 2750, state 2750) and an obsolete copy (feeds 0750, no state).
mkdir -p "$W/etc" "$W/usr" "$W/fs/var/lib/nftban/feeds" "$W/fs/var/lib/nftban/state" "$W/bk"
chmod 0755 "$W/bk"
cat >"$W/usr/nftban.conf" <<EOF
# packaged (test)
d /var/lib/nftban 0750 $ME $GR -
d /var/lib/nftban/feeds 2750 $ME $GR -
d /var/lib/nftban/state 2750 $ME $GR -
z /var/lib/nftban 0750 $ME $GR -
z /var/lib/nftban/feeds 2750 $ME $GR -
z /var/lib/nftban/state 2750 $ME $GR -
EOF
cat >"$W/old.conf" <<EOF
# NFTBan v1.0.0 - tmpfiles.d (test copy of an earlier release)
d /var/lib/nftban 0750 $ME $GR -
d /var/lib/nftban/feeds 0750 $ME $GR -
EOF
printf '# test list\n%s 00000000 2026-03-23\n' "$(sha "$W/old.conf")" >"$W/shipped.sha256"
cat >"$W/stub-tmpfiles" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$W/stub.calls"
EOF
chmod 0755 "$W/stub-tmpfiles"
export NFTBAN_TMPFILES_ETC_DIR="$W/etc" NFTBAN_TMPFILES_USR_DIR="$W/usr" NFTBAN_TMPFILES_FS_ROOT="$W/fs" \
       NFTBAN_TMPFILES_SHIPPED_LIST="$W/shipped.sha256" NFTBAN_TMPFILES_BACKUP_DIR="$W/bk/tmpfiles-override" \
       NFTBAN_TMPFILES_BIN="$W/stub-tmpfiles"
ETC="$W/etc/nftban.conf"
# (a 5-digit mode: GNU chmod keeps a directory's setgid bit on a 4-digit numeric mode)
layout(){ chmod "0$1" "$W/fs/var/lib/nftban/feeds"; chmod 02750 "$W/fs/var/lib/nftban/state"; chmod 00750 "$W/fs/var/lib/nftban"; }
run(){ RC=0; nftban_tmpfiles_override_check "$1" >"$W/out" 2>&1 || RC=$?; OUT=$(cat "$W/out"); }
calls(){ if [[ -f "$W/stub.calls" ]]; then wc -l <"$W/stub.calls"; else echo 0; fi; }

# A1 no override
layout 2750; run report
[[ -z "$OUT" && $RC -eq 0 && "$NFTBAN_TMPFILES_OVERRIDE_CLASS" == none ]] && ok "A1 no override: nothing" || no "A1" "rc=$RC class=$NFTBAN_TMPFILES_OVERRIDE_CLASS out=$OUT"

# A2 verified obsolete (report): named, affected paths, file kept
cp "$W/old.conf" "$ETC"; layout 0750; run report
if [[ $RC -eq 1 && "$NFTBAN_TMPFILES_OVERRIDE_CLASS" == obsolete && "$OUT" == *"$ETC is an obsolete NFTBan copy"* \
      && "$OUT" == *"/var/lib/nftban/feeds: current 750 $ME:$GR, packaged 2750 $ME:$GR"* \
      && "$OUT" == *"/var/lib/nftban/feeds: effective rule sets 750 $ME $GR, packaged 2750 $ME:$GR"* \
      && "$OUT" == *"/var/lib/nftban/state: packaged rule (2750 $ME:$GR) missing from the effective file"* && -f "$ETC" ]]; then
    ok "A2 verified obsolete copy named with affected paths and differences; kept in report mode"
else no "A2" "rc=$RC class=$NFTBAN_TMPFILES_OVERRIDE_CLASS out=$OUT"; fi
[[ "$(calls)" -eq 0 ]] && ok "A2 report mode applies nothing" || no "A2 report applied rules"

# A4 heal refused when the backup parent is group-writable
chmod 0775 "$W/bk"; run heal
if [[ $RC -eq 1 && -f "$ETC" && "$(calls)" -eq 0 && "$OUT" == *"NOT removed: backup location $W/bk"* && ! -e "$W/bk/tmpfiles-override" ]]; then
    ok "A4 unsafe backup parent: refused, file kept, nothing applied"
else no "A4" "rc=$RC calls=$(calls) out=$OUT"; fi
chmod 0755 "$W/bk"

# A3 heal: back up, remove, apply once, record
OLDSHA=$(sha "$ETC"); run heal
BK=""; for _f in "$W/bk/tmpfiles-override"/nftban.conf.*; do [[ -f "$_f" ]] && { BK="$_f"; break; }; done
if [[ $RC -eq 0 && ! -e "$ETC" && -n "$BK" && "$(sha "$BK")" == "$OLDSHA" && "$(stat -c %a "$BK")" == 600 \
      && "$(stat -c %a "$W/bk/tmpfiles-override")" == 700 && "$OUT" == *"HEALED: backed up to $BK"* ]]; then
    ok "A3 heal: verified copy backed up (0600, same sha256, 0700 dir) and removed"
else no "A3" "rc=$RC bk=$BK out=$OUT"; fi
if [[ "$(calls)" -eq 1 && "$(cat "$W/stub.calls")" == "--create $W/usr/nftban.conf" ]]; then
    ok "A3 packaged rules applied exactly once (systemd-tmpfiles --create <packaged>)"
else no "A3 apply once" "calls=$(cat "$W/stub.calls" 2>/dev/null)"; fi
grep -q "removed $ETC sha256=$OLDSHA backup=$BK; $W/stub-tmpfiles --create $W/usr/nftban.conf rc=0" "$W/bk/tmpfiles-override/heal.log" 2>/dev/null \
    && ok "A3 result recorded in heal.log" || no "A3 heal.log" "$(cat "$W/bk/tmpfiles-override/heal.log" 2>/dev/null)"
run heal
[[ -z "$OUT" && $RC -eq 0 && "$(calls)" -eq 1 ]] && ok "A3 second run: nothing left to do" || no "A3 rerun" "rc=$RC out=$OUT"

# A5 unknown override, matching layout -> silent, kept
{ cat "$W/usr/nftban.conf"; echo "# local note"; } >"$ETC"; layout 2750; run report
[[ -z "$OUT" && $RC -eq 0 && "$NFTBAN_TMPFILES_OVERRIDE_CLASS" == custom && -f "$ETC" ]] \
    && ok "A5 unknown override with a matching layout: no warning, kept" || no "A5" "rc=$RC class=$NFTBAN_TMPFILES_OVERRIDE_CLASS out=$OUT"

# A6 unknown override, mode differs (rule and disk) -> one warning naming path and effect, kept
sed 's#^\([dz] /var/lib/nftban/feeds\) 2750#\1 0750#' "$W/usr/nftban.conf" >"$ETC"; echo "# custom" >>"$ETC"; layout 0750
for m in report heal; do
    run "$m"
    if [[ $RC -eq 1 && "$NFTBAN_TMPFILES_OVERRIDE_CLASS" == custom_conflict && "$(grep -c '\[WARN\]' <<<"$OUT")" -eq 1 \
          && "$OUT" == *"$ETC (not an NFTBan release copy; preserved)"* && "$OUT" == *"/var/lib/nftban/feeds: current 750"* \
          && "$OUT" == *"Effect: systemd-tmpfiles applies this file instead of the packaged rules"* && -f "$ETC" && "$(calls)" -eq 1 ]]; then
        ok "A6 ($m) unknown override, mode differs: one warning with path and effect; file kept, nothing applied"
    else no "A6 ($m)" "rc=$RC calls=$(calls) out=$OUT"; fi
done

# A7 unknown override, packaged rule missing
grep -v 'nftban/state ' "$W/usr/nftban.conf" >"$ETC"; layout 2750; run report
[[ $RC -eq 1 && "$OUT" == *"/var/lib/nftban/state: packaged rule (2750 $ME:$GR) missing from the effective file"* && -f "$ETC" ]] \
    && ok "A7 unknown override, packaged rule missing: named, kept" || no "A7" "rc=$RC out=$OUT"

# A8 byte-identical copy of the packaged file
cp "$W/usr/nftban.conf" "$ETC"; layout 0750; run report
[[ -z "$OUT" && $RC -eq 0 && "$NFTBAN_TMPFILES_OVERRIDE_CLASS" == identical ]] && ok "A8 identical copy: nothing" || no "A8" "rc=$RC out=$OUT"

# R1 the shipped list (real data file)
LIST="$LIBROOT/data/tmpfiles_nftban_conf_shipped.list"
grep -q '^bb1d2565c64630d686e334c5a839672d4311ea2afc72b4075fdf68dddce9324c v1\.38\.0 ' "$LIST" \
    && ok "R1 shipped list holds the srv2 v1.38.0 copy" || no "R1 srv2 sha"
CUR="$REPO/install/systemd/tmpfiles.d/nftban.conf"
if [[ -r "$CUR" ]]; then
    grep -q "^$(sha "$CUR") " "$LIST" && ok "R1 shipped list holds the current packaged file (append on change)" \
        || no "R1 current packaged sha256 missing from $LIST"
else
    no "R1 packaged file not found: $CUR"
fi
[[ "$(grep -cvE '^(#|[0-9a-f]{64} v[0-9]+\.[0-9]+\.[0-9]+ [0-9]{4}-[0-9]{2}-[0-9]{2}$)' "$LIST")" -eq 0 ]] \
    && ok "R1 every list line is a comment or '<sha256> <release tag> <date>'" || no "R1 list format"

# R2 one check, two callers
grep -q 'nftban_tmpfiles_override_check report' "$LIBROOT/cli/cmd_health.sh" && ok "R2 health check calls the check (report)" || no "R2 health"
grep -q 'nftban_tmpfiles_override_check heal' "$LIBROOT/helpers/autoheal.sh" && ok "R2 auto-heal calls the check (heal)" || no "R2 autoheal"

# R3 the feed-sync operator line (behaviour: cmd/nftban-core cmd_feeds_unsaved_v1239_test.go)
grep -qF '"Feed sync completed. NFTBan could not save its status record."' "$REPO/cmd/nftban-core/cmd_feeds_status.go" 2>/dev/null \
    && ok "R3 feeds status carries the operator line" || no "R3 operator line"

echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
