#!/usr/bin/env bash
# =============================================================================
# NFTBan - health fix --dry-run changes nothing: refused where it is not supported (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="health_fix_dry_run_refused_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="health fix printed 'MODE: DRY-RUN (no changes will be made)' and then repaired for real for every target except displaced; it also skipped the firewall-authority check and the confirmation. The REAL nftban_health_cmd_fix and nftban_health_fix_displaced are cut from cli/cmd_health_core.sh (NFTBAN_TEST_SUBJECT_LIB can name another tree for the BEFORE run). Every repair step and every host command is a stub that records its call. R1..R12: each target with --dry-run, in either order, bare --dry-run and two targets: rc 1, 'not supported', 'No changes were made', no recorded call. U1 a mistyped --dryrun is refused with no call. D1 displaced --dry-run runs the real lib/displaced_config.sh on a temp tree: findings are reported, rc 0, the tree is byte-identical, no recorded call. D2 displaced with a second target is refused. N1 a normal fix still checks the authority and runs its step. N2 a normal fix without authority is refused with no call. Temp dirs only; nothing on the host is called."
# meta:input="cli/lib/nftban/cli/cmd_health_core.sh, cli/lib/nftban/lib/displaced_config.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,mktemp,mkdir,chmod,grep,rm,find,sort,sha256sum"
# meta:inventory.files="cli/lib/nftban/cli/cmd_health_core.sh,cli/lib/nftban/lib/displaced_config.sh"
# meta:inventory.binaries="bash,awk,mktemp,mkdir,chmod,grep,rm,find,sort,sha256sum"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_TEST_SUBJECT_LIB,PATH"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="health_fix_dry_run_refused_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="health-fix"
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

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUBJ="${NFTBAN_TEST_SUBJECT_LIB:-$(cd "$HERE/.." && pwd)}"
PASS=0; FAIL=0
ok() { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
no() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }
cut_fn() { awk -v n="$1" 'index($0, n "() {")==1 {p=1} p {print} p && /^}/ {exit}' "$2"; }  # name file

T=$(mktemp -d) || exit 1
trap 'rm -rf "${T:?}"' EXIT
mkdir -p "$T/bin" "$T/etc/blacklist.d" "$T/etc/whitelist.d" "$T/etc/conf.d" "$T/bk"
for fn in _nftban_hf_step nftban_health_fix_displaced nftban_health_cmd_fix; do cut_fn "$fn" "$SUBJ/cli/cmd_health_core.sh"; done > "$T/cmd.sh"
grep -q '^nftban_health_cmd_fix' "$T/cmd.sh" && [[ -r "$SUBJ/lib/displaced_config.sh" ]] \
    || { echo "PRECONDITION_MISSING: health fix or displaced_config.sh not found in $SUBJ" >&2; exit 1; }
for c in systemctl nftban nft apt-get dnf logger; do
    printf '#!/bin/sh\necho "%s $*" >> "$CALLS"\nexit 0\n' "$c" > "$T/bin/$c"; chmod +x "$T/bin/$c"
done
# displaced files of three classes: a missing blacklist entry, a missing whitelist entry, a module file
echo '192.0.2.10 # kept'   > "$T/etc/blacklist.d/99-manual.conf"
echo '192.0.2.77 # lost'   > "$T/etc/blacklist.d/99-manual.conf.rpmsave"
echo '198.51.100.7 # lost' > "$T/etc/whitelist.d/10-admin.conf.dpkg-old"
echo 'A=1' > "$T/etc/conf.d/main.conf.rpmsave"
tree() { (cd "$T" && find etc bk -type f -exec sha256sum {} + | sort; find etc bk | sort); }

# run_fix <authority rc> [args]: the real command function; prints its output and RC=<n>.
run_fix() {
    local auth="$1"; shift
    : > "$T/calls"
    PATH="$T/bin:$PATH" CALLS="$T/calls" AUTH="$auth" NFTBAN_LIB_DIR="$SUBJ" NFTBAN_CONFIG_DIR="$T/etc" \
    NFTBAN_DISPLACED_BACKUP_DIR="$T/bk/displaced" NFTBAN_DISPLACED_LOG="$T/bk/log" NFTBAN_DISPLACED_NFTBAN_BIN="$T/bin/nftban" bash -c '
        for s in permissions directories services system_config polkit nftables daemon_memory whitelist; do
            eval "nftban_health_fix_$s() { echo step_$s >> \"\$CALLS\"; }"
        done
        nftban_refuse_without_authority() { return "$AUTH"; }
        nftban_detect_panel() { echo none; }
        _nftban_csf_activity() { echo not-active; }
        nftban_cleanup_ghost_tables() { echo ghost >> "$CALLS"; }
        nftban_health_check_ssh_port() { echo sshport >> "$CALLS"; }
        nftban_health_check_queue_processor() { echo queue >> "$CALLS"; }
        nftban_health_check_maintenance_lock() { echo lock >> "$CALLS"; }
        source "$1"; shift; nftban_health_cmd_fix "$@"; echo "RC=$?"' _ "$T/cmd.sh" "$@" </dev/null 2>&1
}
refused() {  # label args...
    local l="$1" o; shift
    o=$(run_fix 0 "$@")
    if grep -qx 'RC=1' <<<"$o" && grep -q 'Dry-run is not supported' <<<"$o" && grep -q 'No changes were made' <<<"$o" \
       && ! grep -q 'MODE: DRY-RUN' <<<"$o" && [[ ! -s "$T/calls" ]]; then ok "$l refused, no call: health fix $*"
    else no "$l health fix $*: rc/text '$(tail -n 1 <<<"$o")', calls: $(tr '\n' ';' < "$T/calls")"; fi
}
n=0
for t in all permissions directories services config polkit nftables daemon whitelist; do n=$((n + 1)); refused "R$n" "$t" --dry-run; done
refused R10 --dry-run all
refused R11 --dry-run
refused R12 all --dry-run --yes

o=$(run_fix 0 all --dryrun)
if grep -qx 'RC=1' <<<"$o" && grep -q 'Unknown option' <<<"$o" && [[ ! -s "$T/calls" ]]; then ok "U1 a mistyped option is refused, no call"
else no "U1 $(tail -n 1 <<<"$o"), calls: $(tr '\n' ';' < "$T/calls")"; fi

before=$(tree)
o=$(run_fix 1 displaced --dry-run)
if grep -qx 'RC=0' <<<"$o" && grep -q '99-manual.conf.rpmsave: 1 entries missing' <<<"$o" && grep -q 'needs review' <<<"$o" \
   && grep -q 'Dry run finished. No changes were made.' <<<"$o" && [[ "$(tree)" == "$before" && ! -s "$T/calls" ]]; then
    ok "D1 displaced: findings reported, tree byte-identical, no call"
else no "D1 $(tail -n 4 <<<"$o"), calls: $(tr '\n' ';' < "$T/calls")"; fi
refused D2 displaced all --dry-run

o=$(run_fix 0 services)
if grep -qx 'RC=0' <<<"$o" && grep -qx step_services "$T/calls"; then ok "N1 a normal fix runs its step"; else no "N1 $(tail -n 2 <<<"$o")"; fi
o=$(run_fix 1 services)
if grep -qx 'RC=1' <<<"$o" && [[ ! -s "$T/calls" ]]; then ok "N2 without firewall authority: refused, no call"; else no "N2 $(tail -n 2 <<<"$o")"; fi

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
