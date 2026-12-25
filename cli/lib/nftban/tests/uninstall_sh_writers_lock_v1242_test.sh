#!/usr/bin/env bash
# =============================================================================
# NFTBan - uninstall.sh deletes the firewall tables only under the write lock
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="uninstall_sh_writers_lock_v1242_test"
# meta:type="test"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-25"
# meta:description="v1.242 GAP-GO-INSTALLER-NFT-WRITES-OUTSIDE-WRITERS-LOCK, uninstall.sh part. Runs the real main flow of uninstall.sh: lock busy = exit 75 after 30 s and not one step ran; lock released in time or free = every step runs, the tables are deleted under the lock, the lock is free while dpkg runs; lock lost during dpkg = the text does not say that nothing was changed."
# meta:input="none"
# meta:output="PASS/FAIL lines; exit 1 on any FAIL"
# meta:depends="bash,flock,awk,sed"
# meta:inventory.files=""
# meta:inventory.binaries="flock"
# meta:inventory.env_vars="NFTBAN_WRITERS_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="uninstall_sh_writers_lock_v1242_test"
# meta:ta.owner="core"
# meta:ta.module="packaging"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
# SAFE ON ANY HOST: the copy under test has stubs for every step that removes files or stops
# services. Only uninstall_package_manager and uninstall_nftables are the real functions, and
# rpm, dpkg and nft are mocks. Each mock writes down whether the lock was held at that moment.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
SRC="$REPO_ROOT/uninstall.sh"
PASS=0; FAIL=0
ok(){ echo "  PASS $1"; PASS=$((PASS+1)); }
no(){ echo "  FAIL $1"; echo "       $2"; FAIL=$((FAIL+1)); }
has(){ case "$2" in *"$3"*) ok "$1";; *) no "$1" "missing: $3 | got: ${2:0:240}";; esac; }
hasnt(){ case "$2" in *"$3"*) no "$1" "found: $3";; *) ok "$1";; esac; }

SBX=$(mktemp -d); HOLDER=""
cleanup(){ [ -n "$HOLDER" ] && kill "$HOLDER" 2>/dev/null; rm -rf "$SBX"; }
trap cleanup EXIT
mkdir -p "$SBX/bin" "$SBX/w" "$SBX/repo"
ln -s "$REPO_ROOT/cli" "$SBX/repo/cli"; ln -s "$REPO_ROOT/etc" "$SBX/repo/etc"
export NFTBAN_WRITERS_DIR="$SBX/w" SBX
LOCK="$SBX/w/nft_writers.lock"; : > "$LOCK"

# step NAME: record the step and the state of the lock.
cat > "$SBX/bin/step" <<'M'
#!/usr/bin/env bash
if flock -n "$SBX/w/nft_writers.lock" true; then s=FREE; else s=HELD; fi
printf '%s %s\n' "$1" "$s" >> "$SBX/steps"
M
cat > "$SBX/bin/dpkg" <<'M'
#!/usr/bin/env bash
case "$1" in
    -l) echo "ii  nftban-core 1.0 all mock";;
    --remove) step dpkg
        # case D: another operation gets the lock while dpkg runs
        if [ -e "$SBX/steal" ]; then
            ( exec 9>>"$SBX/w/nft_writers.lock"; flock 9; exec sleep 60 ) >/dev/null 2>&1 &
            echo $! > "$SBX/thief"; sleep 1
        fi;;
esac
exit 0
M
printf '#!/usr/bin/env bash\nexit 1\n' > "$SBX/bin/rpm"
cat > "$SBX/bin/nft" <<'M'
#!/usr/bin/env bash
# uninstall.sh passes family and table as one argument ("ip nftban")
[ "$1" = delete ] && { t="$3"; step "delete-${t%% *}"; }
exit 0
M
chmod +x "$SBX"/bin/*

# The copy: stubs go in front of the main part, and the root check is answered (it is not the subject).
{
    sed '/^# MAIN UNINSTALL LOGIC/,$d' "$SRC"
    for f in uninstall_services uninstall_systemd_units uninstall_binaries uninstall_bash_completion \
             uninstall_polkit uninstall_tmpfiles uninstall_configs uninstall_data; do
        printf '%s() { step %s; }\n' "$f" "$f"
    done
    sed -n '/^# MAIN UNINSTALL LOGIC/,$p' "$SRC" | sed 's/^if \[\[ \$EUID -ne 0 \]\]; then/if false; then/'
} > "$SBX/repo/uninstall.sh"
# Without this check a changed script layout could run a real step.
n=$(awk '/^uninstall_[a-z_]*\(\) \{ step /{n++} /^uninstall_package_manager$/{print n+0; exit}' "$SBX/repo/uninstall.sh")
if [ "$n" != 8 ] || ! grep -q '^if false; then' "$SBX/repo/uninstall.sh"; then
    echo "  FAIL the sandbox copy could not be prepared (stubs before the main part: ${n:-none})"; exit 1
fi

run(){ # sets RC, OUT, STEPS, SECS
    : > "$SBX/steps"; local t0=$SECONDS
    OUT=$(PATH="$SBX/bin:$PATH" bash "$SBX/repo/uninstall.sh" 2>&1 </dev/null); RC=$?
    SECS=$((SECONDS-t0)); STEPS=$(cat "$SBX/steps")
}
# One process holds the lock (exec), so a kill releases it at once.
hold(){ ( exec 9>>"$LOCK"; flock 9; exec sleep "$1" ) & HOLDER=$!; sleep 1; }
drop(){ kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null; HOLDER=""; }

echo "== A. lock busy: nothing runs, clear text"
hold 90; run
drop
[ "$RC" = 75 ] && ok "exit 75" || no "exit 75" "rc=$RC"
[ -z "$STEPS" ] && ok "no step ran" || no "no step ran" "$STEPS"
{ [ "$SECS" -ge 28 ] && [ "$SECS" -le 45 ]; } && ok "waited about 30 s ($SECS)" || no "waited about 30 s" "$SECS s"
has "says that it did not start" "$OUT" "Uninstall did NOT start"
has "says that nothing was changed" "$OUT" "Nothing was changed"
has "gives the next step" "$OUT" "Run the same command again"
hasnt "no success text" "$OUT" "NFTBan uninstalled"

echo "== B. lock released after 4 s: the uninstall runs"
hold 5; run; drop
[ "$RC" = 0 ] && ok "exit 0" || no "exit 0" "rc=$RC $OUT"
{ [ "$SECS" -ge 2 ] && [ "$SECS" -lt 28 ]; } && ok "waited only for the holder ($SECS s)" || no "waited only for the holder" "$SECS s"
has "tables deleted under the lock" "$STEPS" "delete-ip HELD"

echo "== C. lock free: the state of the lock at each step"
run
[ "$RC" = 0 ] && ok "exit 0" || no "exit 0" "rc=$RC $OUT"
has "free while dpkg runs (its removal script takes it)" "$STEPS" "dpkg FREE"
has "held when the services stop" "$STEPS" "uninstall_services HELD"
has "held when the files go" "$STEPS" "uninstall_binaries HELD"
has "held for table ip" "$STEPS" "delete-ip HELD"
has "held for table ip6" "$STEPS" "delete-ip6 HELD"
has "released after the tables" "$STEPS" "uninstall_polkit FREE"
[ ! -e "$SBX/w/nft_writers.intent" ] && ok "no intent file left" || no "no intent file left" "$(cat "$SBX/w/nft_writers.intent")"

echo "== D. lock taken by another operation during dpkg: truthful text"
: > "$SBX/steal"; run; rm -f "$SBX/steal"
[ -s "$SBX/thief" ] && kill "$(cat "$SBX/thief")" 2>/dev/null
[ "$RC" = 75 ] && ok "exit 75" || no "exit 75" "rc=$RC"
hasnt "no table deleted" "$STEPS" "delete-"
has "says that it is not complete" "$OUT" "Uninstall is NOT complete"
has "says what was done" "$OUT" "The removal of the nftban-core package has already run"
hasnt "does not say that nothing was changed" "$OUT" "Nothing was changed"

echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
