#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.238 feed snapshot ownership boundary + single-feed update dispatch
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="feed_snapshot_boundary_v1238_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-20"
# meta:description="v1.238 prerequisites (owner 2026-11-20). SEC-FEED-STAGING-SNAPSHOTS-OWNED-BY-NFTBAN-ACCOUNT: enforced feed snapshots /var/lib/nftban/feeds/*.txt are root:nftban 0640 in the canonical FHS spec (glob entry; the broad nftban:nftban file rule excludes feeds/); the ONE generated policy restores them in place (never through a symlink, only under a root-owned closed parent); both repair sweeps prune feeds/; both writers create root:nftban. BUG-FEEDS-UPDATE-SINGLE-FEED-REFRESHES-ALL: the CLI passes a named feed to nftban-core feeds update, and the bash fallback refuses an unknown or disabled named feed with a non-zero exit (one contract; behavioural, stubbed). Static parity runs unprivileged; the policy's in-place repair runs as root (planted nftban-owned snapshot re-owned, planted link removed, target untouched)."
# meta:input="None (repo source read-only; temp dirs)"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,grep,awk,stat,find"
# meta:inventory.files="build/fhs-spec.yaml,build/generate-fhs-outputs.sh,cli/lib/nftban/setup/fhs-state-policy.sh,cli/lib/nftban/setup/fhs-permissions.sh,cli/lib/nftban/core/nftban_permissions.sh,cli/lib/nftban/helpers/autoheal.sh,cli/lib/nftban/core/nftban_feeds.sh,cli/lib/nftban/cli/cmd_feeds.sh,cmd/nftban-core/cmd_feeds.go"
# meta:inventory.binaries="bash,grep,awk,stat,find"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="feed_snapshot_boundary_v1238_test"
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
IFS=$'\n\t'
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }
no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }

SPEC="$REPO_ROOT/build/fhs-spec.yaml"
POL="$REPO_ROOT/cli/lib/nftban/setup/fhs-state-policy.sh"
PERMS_SH="$REPO_ROOT/cli/lib/nftban/setup/fhs-permissions.sh"
PERMS="$REPO_ROOT/cli/lib/nftban/core/nftban_permissions.sh"
HEAL="$REPO_ROOT/cli/lib/nftban/helpers/autoheal.sh"
FEEDS_SH="$REPO_ROOT/cli/lib/nftban/core/nftban_feeds.sh"
CMD_FEEDS="$REPO_ROOT/cli/lib/nftban/cli/cmd_feeds.sh"
GO_FEEDS="$REPO_ROOT/cmd/nftban-core/cmd_feeds.go"
GO_WRITER="$REPO_ROOT/internal/feeds/refresh.go"
for f in "$SPEC" "$POL" "$PERMS_SH" "$PERMS" "$HEAL" "$FEEDS_SH" "$CMD_FEEDS" "$GO_FEEDS" "$GO_WRITER"; do
    [[ -f "$f" ]] || { echo "missing: $f"; exit 1; }
done
F=/var/lib/nftban/feeds

echo "=== spec: feeds/*.txt root:nftban 0640; broad rule excludes feeds/ ==="
sweep=$(awk '/^  - path: \/var\/lib\/nftban$/ {f=1; next} f && /^  - path:/ {exit} f {print}' "$SPEC")
grep -qF "\"$F\"" <<<"$sweep" && ok "broad nftban:nftban file rule excludes feeds/" || no "broad rule does not exclude feeds/"
gblock=$(awk -v p="  - path: $F" '$0 == p {f=1; next} f && /^  - path:/ {exit} f {print}' "$SPEC" | grep -v '^ *#')
for kv in 'pattern: "\*\.txt"' 'mode: "0640"' 'owner: root' 'group: nftban' 'glob: true' 'type: file'; do
    grep -qE "^    $kv$" <<<"$gblock" && ok "spec feeds/ glob entry: ${kv//\\/}" || no "spec feeds/ glob entry lacks ${kv//\\/}"
done
grep -qE '^    (recursive: true|exact: true)$' <<<"$gblock" && no "glob entry must be neither recursive nor exact" || ok "glob entry is non-recursive, not exact"

echo "=== generated outputs ==="
n_ex=$(grep -cF -- "-not -path \"$F\" -not -path \"$F/*\"" "$PERMS_SH" || true)
[[ "$n_ex" -eq 2 ]] && ok "fhs-permissions.sh sweeps exclude feeds/ (generated)" || no "generated sweep exclusion for feeds/ ($n_ex)"
grep -qF "\"$F\"/*.txt" "$PERMS_SH" && no "install sweep also emits the glob entry (must be policy-only)" || ok "glob entry is not in the install find/chown sweep"
gl=$(grep -E '^    for _nftban_fhs_p in ' "$POL" || true)
# v1.238 part B adds the refresh records (*.status) beside the snapshots: same owner, mode, helper.
for pat in txt status; do
    grep -qxF "    for _nftban_fhs_p in \"$F\"/*.$pat; do _nftban_fhs_exact file root:nftban 0640 \"\$_nftban_fhs_p\"; done" <<<"$gl" \
        && ok "generated policy restores feeds/*.$pat root:nftban 0640 with the exact-entry helper" || no "policy glob line for *.$pat" "$gl"
done
polfn=$(awk '/^nftban_fhs_enforce_exact_entries\(\) \{/ {f=1} f {print} f && /^\}/ {exit}' "$POL")
grep -qF 'for _nftban_fhs_p in' <<<"$polfn" \
    && ok "glob line is inside nftban_fhs_enforce_exact_entries (every consumer runs it)" || no "glob line outside the policy function"

echo "=== repair consumers prune feeds/; writers create root:nftban ==="
fn=$(awk '/^perms_enforce_var_files\(\) \{/ {f=1} f {print} f && /^\}/ {exit}' "$PERMS")
[[ $(grep -cE -- 'find "\$PERMS_VAR" .*-prune -o -path "\$PERMS_VAR/feeds" -prune -o (-path "[^"]+" -prune -o )*-type f' <<<"$fn" || true) -eq 2 ]] && ok "perms_enforce_var_files prunes feeds/ in both sweeps" || no "perms_enforce_var_files does not prune feeds/"
# v1.240: autoheal has no sweep of its own; it runs `nftban permissions enforce` (perms_enforce_var_files).
grep -qF -- 'find "${NFTBAN_DATA_DIR}"' "$HEAL" && no "autoheal sweeps /var/lib/nftban itself (feeds/ unpruned risk)" || ok "autoheal has no /var/lib/nftban sweep of its own (enforce prunes feeds/)"
grep -qF 'chown root:nftban "${staging_file}.tmp"' "$FEEDS_SH" && ok "bash writer: staging file root:nftban" || no "bash writer owner"
grep -qE 'chown nftban:nftban "\$\{staging_file\}' "$FEEDS_SH" && no "bash writer still chowns nftban:nftban" || ok "bash writer no longer hands the snapshot to the service account"
# v1.238 part B: the snapshot writer is the one feed-directory writer (internal/feeds/refresh.go
# WriteFeedDirFile, also used for the refresh records); writeFeedFile delegates to it.
wd=$(awk '/^func writeFeedFile\(/ {f=1} f {print} f && /^\}/ {exit}' "$GO_FEEDS")
grep -qF 'feeds.WriteFeedDirFile(dir, name, ' <<<"$wd" && grep -qF 'feedFileOwner)' <<<"$wd" \
    && ok "writeFeedFile delegates to the one feed-directory writer with the snapshot owner" || no "writeFeedFile does not use feeds.WriteFeedDirFile"
wf=$(awk '/^func WriteFeedDirFile\(/ {f=1} f {print} f && /^\}/ {exit}' "$GO_WRITER")
lno(){ local n; n=$(grep -nF -- "$1" <<<"$wf" || true); printf '%s' "${n%%:*}"; }
# v1.241 OPEN-FSETID: the empty temp file is created exclusively at its final mode (feedFileMode
# 0640) and chmod runs only when fstat shows another mode (an unconditional chmod in the setgid
# root:nftban dir triggered a CAP_FSETID denial per file). The invariant kept: no content is written
# before the owner and the mode are final, and the rename comes last.
l_root=$(lno 'os.OpenRoot(dir)'); l_open=$(lno 'root.OpenFile(tmpName, os.O_WRONLY|os.O_CREATE|os.O_EXCL, feedFileMode)')
l_own=$(lno 'out.Chown(uid, gid)'); l_mod=$(lno 'chmodFile(out, feedFileMode)'); l_wr=$(lno 'out.Write(data)'); l_ren=$(lno 'root.Rename(tmpName, name)')
[[ -n "$l_root" && -n "$l_open" && -n "$l_own" && -n "$l_mod" && -n "$l_wr" && -n "$l_ren" ]] && (( l_root < l_open && l_open < l_own && l_own < l_mod && l_mod < l_wr && l_wr < l_ren )) \
    && ok "Go writer: confined to the feed dir (os.Root), exclusive create, owner, then mode, then content, then rename" || no "Go writer creation order" "root=$l_root open=$l_open own=$l_own mode=$l_mod write=$l_wr rename=$l_ren"
grep -qxF 'const feedFileMode os.FileMode = 0o640' "$GO_WRITER" \
    && ok "Go writer: feed files are 0640 (feedFileMode)" || no "feedFileMode is not 0o640"
grep -qE 'user\.Lookup\("nftban"\)' "$GO_FEEDS" "$GO_WRITER" && no "Go writer still looks up the nftban USER as owner" || ok "Go writer does not make the service account the owner"

echo "=== single-feed update dispatch ==="
blk=$(awk '/^        update\)$/ {f=1} f {print} f && /^            ;;$/ {exit}' "$CMD_FEEDS")
grep -qF 'feeds update "$_feed_arg"' <<<"$blk" && ok "CLI passes a named feed to nftban-core feeds update" || no "CLI drops the feed name"
grep -qF 'feedName = os.Args[3]' "$GO_FEEDS" && grep -qF 'selectFeedsForUpdate(feedConfigs, feedName)' "$GO_FEEDS" \
    && ok "nftban-core feeds update [FEED] selects only the named feed" || no "Go update ignores the feed name"

echo "=== bash fallback: one contract for 'feeds update <FEED>' (unknown/disabled refused, non-zero) ==="
fb=$(awk '/^_nftban_feeds_update_target\(\) \{/ {f=1} /^nftban_feeds_update_json\(\) \{/ {f=1} f {print} f && /^\}/ {f=0}' "$CMD_FEEDS")
run_fb(){  # json_mode feed -> "rc|updated-with|stderr"
    bash -c '
        IFS=$'"'"'\n\t'"'"'
        nftban_feeds_get_property(){ case "$1_$2" in
            SPAMHAUS_DROP_URL|BLOCKLIST_DE_URL) echo "https://example.invalid/x" ;;
            SPAMHAUS_DROP_ENABLED) echo true ;; BLOCKLIST_DE_ENABLED) echo false ;; esac; }
        nftban_feeds_update_single(){ echo "UPDATED:$1" >> "$UPD"; return 0; }
        nftban_feeds_update_all(){ echo "UPDATED:ALL" >> "$UPD"; }
        json_output(){ echo "JSON ok=$1 msg=${3:-}"; }
        eval "$1"; nftban_feeds_update_json "$2" "$3"' _ "$fb" "$1" "$2" 2>&1
}
UPD=$(mktemp); export UPD
rc=0; out=$(run_fb false NO_SUCH_FEED) || rc=$?
[[ $rc -ne 0 && "$out" == *"unknown feed: NO_SUCH_FEED"* && ! -s "$UPD" ]] && ok "fallback: unknown feed refused (rc $rc), nothing updated" || no "fallback unknown feed" "rc=$rc out=$out"
rc=0; out=$(run_fb false blocklist_de) || rc=$?
[[ $rc -ne 0 && "$out" == *"BLOCKLIST_DE is disabled"* && "$out" != *"successfully"* && ! -s "$UPD" ]] && ok "fallback: disabled feed refused (rc $rc), never reported updated" || no "fallback disabled feed" "rc=$rc out=$out"
rc=0; out=$(run_fb false spamhaus_drop) || rc=$?
[[ $rc -eq 0 && "$(cat "$UPD")" == "UPDATED:SPAMHAUS_DROP" ]] && ok "fallback: enabled feed (any case) updated as its canonical name only" || no "fallback enabled feed" "rc=$rc upd=$(cat "$UPD")"
: > "$UPD"; rc=0; out=$(run_fb true blocklist_de) || rc=$?
[[ $rc -ne 0 && "$out" == *"JSON ok=false"*"disabled"* && ! -s "$UPD" ]] && ok "fallback --json: disabled feed refused (rc $rc)" || no "fallback json disabled" "rc=$rc out=$out"
rm -f "$UPD"

echo "=== policy in place (root only: needs a root-owned parent) ==="
if [[ $EUID -eq 0 ]]; then
    T=$(mktemp -d); chmod 0755 "$T"; trap 'rm -rf "$T"' EXIT
    D="$T/feeds"; mkdir -m 0750 "$D"; chown root:root "$D"
    grp=nobody; getent group nftban >/dev/null 2>&1 && grp=nftban
    echo "victim" > "$T/victim"; chmod 0600 "$T/victim"
    printf '192.0.2.0/24\n' > "$D/a.txt"; chown nobody:"$(id -gn nobody 2>/dev/null || echo nobody)" "$D/a.txt"; chmod 0664 "$D/a.txt"
    ln -s "$T/victim" "$D/b.txt"
    # run the generated glob line against the sandbox dir (same helper, same checks)
    line=${gl//\"$F\"/\"$D\"}; line=${line//root:nftban/root:$grp}
    bash -c 'IFS=$'"'"'\n\t'"'"'; source "$1"; eval "$2"' _ "$POL" "$line" 2>/dev/null
    [[ "$(stat -c '%u:%G %a' "$D/a.txt")" == "0:$grp 640" ]] && ok "planted service-account snapshot re-owned in place to root:$grp 0640" || no "re-own" "$(stat -c '%U:%G %a' "$D/a.txt")"
    [[ ! -e "$D/b.txt" && ! -L "$D/b.txt" ]] && ok "link at a snapshot name removed" || no "link kept"
    [[ "$(cat "$T/victim")" == victim && "$(stat -c '%u %a' "$T/victim")" == "0 600" ]] && ok "link target untouched" || no "link target changed"
    chmod 0770 "$D"; printf 'x\n' > "$D/c.txt"; chown nobody "$D/c.txt"
    bash -c 'IFS=$'"'"'\n\t'"'"'; source "$1"; eval "$2"' _ "$POL" "$line" 2>/dev/null
    [[ "$(stat -c '%U' "$D/c.txt")" == nobody ]] && ok "parent writable by group: nothing touched (boundary first)" || no "repair ran under an open parent"
else
    echo "  - not root: in-place repair is exercised in the root run (static parity above is complete)"
fi

echo ""
echo "TOTAL: pass=$PASS fail=$FAIL"
[[ $FAIL -eq 0 ]]
