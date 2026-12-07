#!/usr/bin/env bash
# =============================================================================
# NFTBan - every registry path with --help is inert for a non-root operator (v1.240)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="cli_help_registry_sweep_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="CLI audit 2026-12-06 method as a CI gate (BUG-CLI-HELP-NOT-INERT-RESIDUAL-AT-V1235-1). Every path of commands.registry.yml (top-level commands and every nested subcommand) runs as `nftban <path> --help` as a NON-ROOT user (root drops to nobody), stdin at EOF, no daemon, no nft/systemd/package tools (recording PATH stubs), code and config copied into a private sandbox whose nftban.conf points at sandbox paths, each case with its own HOME/TMPDIR/data/log/run/cache. A case FAILS when it exits non-zero, hangs, prints no usage text, prints a prompt, reports an authority/privilege/preflight refusal on stderr, calls a stub with a mutating or kernel-reading action, or writes a file (empty first-use files under the runtime roots excepted, as in cli_help_inertness_universal_test.sh); any write into the shared code/config copy fails the run. A positive control (`pro community enable` and `firewall whitelist-session remove 192.0.2.10` WITHOUT --help) must be flagged, so the harness is proven to see a prompt and an authority check. Population floor: the audit's 6 help paths that acted (firewall reset/restore/takeover, firewall whitelist-session remove, pro community enable/submit). Nothing outside the mktemp sandbox is written."
#
# meta:inventory.files="cli_help_registry_sweep_v1240_test.sh"
# meta:inventory.binaries="bash,jq,yq,timeout,find,xargs,setpriv"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_HELP_SWEEP_TIMEOUT,NFTBAN_HELP_SWEEP_JOBS"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="cli_help_registry_sweep_v1240_test"
# meta:ta.owner="cli"
# meta:ta.module="help-inertness"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# meta:ta.timeout="900"
# =============================================================================
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"
CASE_TIMEOUT="${NFTBAN_HELP_SWEEP_TIMEOUT:-20}"

PROMPT_RE="\[y/N\]|\[Y/n\]|\(yes/no\)|\(y/n\)|Type 'yes'|Are you sure|Continue\?|Proceed\?|Press (Enter|any key)"
REFUSE_RE="ERROR|[Pp]olkit|PolicyKit|[Aa]uthoriz|[Pp]rivilege|must be root|requires root|[Pp]ermission denied|not permitted|STOPPED before|UNKNOWN:|Cancelled"

# --- one case (worker mode): one_case <sandbox> <id> <with_help 0|1> <path words...> ----------
# Prints exactly one line: "<id>\t<path>\t<reason or empty>".
one_case() {
    set +e +o pipefail
    local sb="$1" id="$2" with_help="$3"; shift 3
    local c="$sb/c/$id" rc=0 why="" muts changed f
    mkdir -p "$c/home" "$c/tmp" "$c/data" "$c/log" "$c/run" "$c/cache"
    : > "$c/calls.log"
    chmod 0777 "$c" "$c/home" "$c/tmp" "$c/data" "$c/log" "$c/run" "$c/cache"; chmod 0666 "$c/calls.log"
    local -a argv=("$@"); (( with_help )) && argv+=(--help)
    local -a runas=()
    [[ $EUID -eq 0 ]] && runas=(setpriv --reuid=65534 --regid=65534 --clear-groups --)
    (cd "$c/home" && "${runas[@]}" env -i \
        PATH="$sb/stubs:/usr/local/bin:/usr/bin:/bin" HOME="$c/home" TMPDIR="$c/tmp" TERM=dumb LANG=C.UTF-8 \
        NFTBAN_CASE_W="$c" NFTBAN_LIB_DIR="$sb/lib/nftban" NFTBAN_CONFIG_DIR="$sb/etc/nftban" \
        NFTBAN_LOG_DIR="$c/log" NFTBAN_DATA_DIR="$c/data" NFTBAN_RUN_DIR="$c/run" NFTBAN_CACHE_DIR="$c/cache" \
        NFTBAN_NO_BANNER=1 \
        timeout -k 2 "$CASE_TIMEOUT" bash "$sb/nftban" "${argv[@]}" </dev/null >"$c/out" 2>"$c/err") || rc=$?
    if [[ "$rc" == 124 || "$rc" == 137 ]]; then why="HANG(rc=$rc)"
    elif [[ "$rc" != 0 ]]; then why="rc=$rc"
    fi
    if grep -Eq "$PROMPT_RE" "$c/out" "$c/err"; then
        why="${why:+$why; }PROMPT: $(grep -Eho "$PROMPT_RE" "$c/out" "$c/err" | sed -n '1p')"
    fi
    if grep -Eq "$REFUSE_RE" "$c/err"; then
        why="${why:+$why; }REFUSAL(stderr): $(grep -Eh "$REFUSE_RE" "$c/err" | sed -n '1p' | cut -c1-110)"
    fi
    muts=$(awk '$1=="MUTATE" || $1=="KERNEL"' "$c/calls.log" | cut -c1-100 | sort -u | sed -n '1,3p' | tr '\n' '|')
    [[ -n "$muts" ]] && why="${why:+$why; }CALLS: $muts"
    # A written file is state. Tolerated (as in cli_help_inertness_universal_test.sh): first-use
    # scaffolding = created directories, or an EMPTY regular file under the runtime roots.
    changed=$(find "$c" \( -type f -o -type l \) ! -path "$c/calls.log" ! -path "$c/out" ! -path "$c/err" | while IFS= read -r f; do
        case "$f" in
            "$c"/data/*|"$c"/log/*|"$c"/run/*|"$c"/cache/*) [[ -f "$f" && ! -L "$f" && ! -s "$f" ]] && continue ;;
        esac
        printf '%s\n' "${f#"$c"/}"
    done | sed -n '1,3p' | tr '\n' ' ')
    [[ -n "$changed" ]] && why="${why:+$why; }WRITE: $changed"
    if [[ -z "$why" ]] && ! grep -Eqi 'usage|commands|options|help' "$c/out"; then why="no usage text"; fi
    printf '%s\t%s\t%s\n' "$id" "$*" "$why"
    [[ "$id" == keep* ]] && cp "$c/out" "$sb/$id.out"
    rm -rf -- "$c"
    return 0
}
if [[ "${1:-}" == "--one-case" ]]; then
    shift
    one_case "$@"
    exit 0
fi

REPO="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
REGISTRY="$REPO/commands.registry.yml"
JOBS="${NFTBAN_HELP_SWEEP_JOBS:-4}"
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

[[ -r "$REGISTRY" ]] || fail "registry not found: $REGISTRY"
command -v jq >/dev/null 2>&1 || fail "NOT_EXECUTED: jq is required"
if [[ $EUID -eq 0 ]] && ! command -v setpriv >/dev/null 2>&1; then
    fail "NOT_EXECUTED: running as root and setpriv is missing (cannot drop to nobody)"
fi

SB="$(mktemp -d -t nftban-helpsweep.XXXXXX)"
cleanup() { [[ -n "$SB" && "$SB" == */nftban-helpsweep.* ]] && rm -rf -- "$SB"; return 0; }
trap cleanup EXIT

# --- population: every registry path ---------------------------------------------------
reg_json() {
    if command -v yq >/dev/null 2>&1 && [[ "$(yq --version 2>/dev/null || true)" == *mikefarah* ]]; then
        yq -o=json '.' "$REGISTRY"
    elif command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' 2>/dev/null; then
        python3 -c 'import json,sys,yaml; json.dump(yaml.safe_load(open(sys.argv[1])), sys.stdout)' "$REGISTRY"
    else
        return 1
    fi
}
reg_json > "$SB/registry.json" || fail "NOT_EXECUTED: neither yq (mikefarah) nor python3+PyYAML can read the registry"
# A command is a top-level mapping with a description (schema blocks such as
# global_options/standard_params have none; `_metadata` is registry metadata, not a
# command). Paths are space-joined.
jq -r '
    def obj: if type == "object" then . elif type == "string" then {description: .} else {} end;
    def walkp($p): (obj) as $n | ($p | join(" ")),
        (($n.subcommands // {}) | if type == "object" then to_entries[] as $e | $e.value | walkp($p + [$e.key]) else empty end);
    to_entries[] | select((.key | startswith("_") | not) and (.value | type) == "object" and (.value.description // null) != null)
    | .key as $k | .value | walkp([$k])' "$SB/registry.json" > "$SB/paths.txt"
npaths=$(wc -l < "$SB/paths.txt")
FLOOR=("firewall reset" "firewall restore" "firewall takeover" "firewall whitelist-session remove"
       "pro community enable" "pro community submit")
for p in "${FLOOR[@]}"; do
    grep -qxF "$p" "$SB/paths.txt" || fail "population: audit path '$p' missing from the registry walk"
done
(( npaths >= 400 )) || fail "population: only $npaths registry paths (expected >= 400)"
pass "population: $npaths registry paths, all 6 audit help-acting paths present"

# --- sandbox ---------------------------------------------------------------------------
mkdir -p "$SB/lib" "$SB/etc" "$SB/stubs" "$SB/c"
cp -a "$REPO/cli/lib/nftban" "$SB/lib/nftban"
cp "$REPO/VERSION" "$SB/lib/nftban/VERSION" 2>/dev/null || true
cp "$REPO/cli/sbin/nftban" "$SB/nftban"
if [[ -d "$REPO/etc/nftban" ]]; then cp -a "$REPO/etc/nftban" "$SB/etc/nftban"; else mkdir -p "$SB/etc/nftban"; fi
[[ -f "$REPO/install/config/nftban.conf" ]] && cp "$REPO/install/config/nftban.conf" "$SB/etc/nftban/nftban.conf"
cp "$REGISTRY" "$SB/etc/nftban/commands.registry.yml"
# The packaged nftban.conf names absolute FHS paths (distro profiles, data, logs). Point them
# at the sandbox: code/config at the shared copy, runtime roots at the case's own dirs
# (NFTBAN_CASE_W is set per case; nftban.conf is sourced, so it expands there).
# shellcheck disable=SC2016  # ${NFTBAN_CASE_W} is expanded when nftban.conf is sourced
sed -i -e "s#/etc/nftban#$SB/etc/nftban#g" -e "s#/usr/lib/nftban#$SB/lib/nftban#g" \
       -e 's#/var/lib/nftban#${NFTBAN_CASE_W}/data#g' -e 's#/var/log/nftban#${NFTBAN_CASE_W}/log#g' \
       -e 's#/var/cache/nftban#${NFTBAN_CASE_W}/cache#g' -e 's#/run/nftban#${NFTBAN_CASE_W}/run#g' \
       "$SB/etc/nftban/nftban.conf"
# Recording stubs. READ = harmless query; MUTATE = changes state; KERNEL = reads the kernel
# ruleset (a help path has no reason to). Each stub logs to its case and exits 0 silently.
for t in nft systemctl journalctl nftban-core nftban-validate nftban-installer nftband \
         apt-get apt dnf yum rpm dpkg curl wget ip sysctl modprobe sudo pkexec runuser su \
         crontab chattr setfacl useradd groupadd usermod logger systemd-run busctl; do
    cat > "$SB/stubs/$t" <<STUB
#!/bin/bash
t='$t'; v=MUTATE; w=""
for x in "\$@"; do case "\$x" in -*) ;; *) w="\$x"; break ;; esac; done
case "\$t" in
  nft) v=KERNEL ;;
  systemctl) case "\$w" in is-active|is-enabled|is-failed|show|status|list-*|cat|is-system-running|"") v=READ ;; esac ;;
  journalctl|logger) v=READ ;;
  rpm) case "\$1" in -q*|--query|--eval|-E) v=READ ;; esac ;;
  dpkg) case "\$1" in -l|-L|-s|-S|--status|--list|--print-architecture|--compare-versions) v=READ ;; esac ;;
  ip) case " \$* " in *" add "*|*" del "*|*" delete "*|*" flush "*|*" set "*|*" replace "*) v=MUTATE ;; *) v=READ ;; esac ;;
  sysctl) case " \$* " in *" -w "*|*"="*|*" -p"*|*" --system "*) v=MUTATE ;; *) v=READ ;; esac ;;
  nftban-core|nftban-validate|nftban-installer)
       case " \$* " in *" --help "*|*" -h "*|*" help "*|*" --version "*) v=READ ;; esac ;;
esac
case "\$1" in --version|-V) v=READ ;; esac
printf '%s %s %s\n' "\$v" "\$t" "\$*" >> "\${NFTBAN_CASE_W:-/dev/null}/calls.log"
# A help request delegated to a Go binary (e.g. smoke --help) gets usage text back.
[[ "\$v" == READ && "\$t" == nftban-* ]] && echo "Usage: \$t (test stub) \$*"
exit 0
STUB
    chmod 0755 "$SB/stubs/$t"
done
# The Go binaries are also called by absolute path (NFTBAN_LIB_DIR/bin/<name>).
mkdir -p "$SB/lib/nftban/bin"
for t in nftban-core nftban-validate nftban-installer nftband; do cp "$SB/stubs/$t" "$SB/lib/nftban/bin/$t"; done
chmod 0755 "$SB" "$SB/lib" "$SB/etc" "$SB/stubs"
chmod 0777 "$SB/c"
touch "$SB/start"; sleep 1

# --- positive control: the harness must SEE a prompt and an authority refusal ------------
ctl=$( { bash "$SELF" --one-case "$SB" ctl1 0 pro community enable
         bash "$SELF" --one-case "$SB" ctl2 0 firewall whitelist-session remove 192.0.2.10; } )
while IFS=$'\t' read -r _id _p _why; do
    [[ -n "$_why" ]] || fail "positive control: 'nftban $_p' (no --help) was NOT flagged — the harness cannot see a prompt/authority check"
    echo "  control 'nftban $_p' flagged: ${_why:0:110}"
done <<< "$ctl"
pass "positive control: prompt and authority check are detected"

# --- sweep -----------------------------------------------------------------------------
awk '{ printf "%d\t%s\n", NR, $0 }' "$SB/paths.txt" > "$SB/cases.tsv"
SECONDS=0
# shellcheck disable=SC2016  # $1..$3 belong to the inner bash -c
tr '\t' '\n' < "$SB/cases.tsv" | xargs -d '\n' -n 2 -P "$JOBS" bash -c \
    'IFS=" " read -ra w <<< "$3"; exec bash "$0" --one-case "$1" "$2" 1 "${w[@]}"' "$SELF" "$SB" > "$SB/results.tsv"
nres=$(wc -l < "$SB/results.tsv")
(( nres == npaths )) || fail "sweep produced $nres results for $npaths paths (incomplete run = not measured)"
bad=0
while IFS=$'\t' read -r _id _p _why; do
    [[ -z "$_why" ]] && continue
    bad=$((bad + 1))
    printf '  [FAIL] nftban %s --help: %s\n' "$_p" "$_why"
done < <(sort -n "$SB/results.tsv")
shared=$(find "$SB/lib" "$SB/etc" -newer "$SB/start" \( -type f -o -type l \) | sed -n '1,5p' | tr '\n' ' ')
[[ -z "$shared" ]] || fail "a help path wrote into the shared code/config copy: $shared"
(( bad == 0 )) || fail "$bad of $npaths registry paths are not inert with --help (${SECONDS}s, $JOBS jobs)"
pass "all $npaths registry paths: --help exits 0, prints usage, no prompt, no authority/preflight check, no kernel/mutating call, no write (non-root, stdin EOF; ${SECONDS}s, $JOBS jobs)"

# --- help content (v1.240) ---------------------------------------------------------------
# BUG-CLI-MODULE-HELP-INCOMPLETE-AND-INCONSISTENT residual: the router stub hid the full
# search/suricata help. A state-changing subcommand prints its own help, not the parent's.
bash "$SELF" --one-case "$SB" keep1 1 search >/dev/null
bash "$SELF" --one-case "$SB" keep2 1 suricata >/dev/null
bash "$SELF" --one-case "$SB" keep3 1 firewall rebuild >/dev/null
bash "$SELF" --one-case "$SB" keep4 1 firewall >/dev/null
grep -q 'nftban search <ip|port>' "$SB/keep1.out" || fail "nftban search --help is not the module help: $(sed -n '1,4p' "$SB/keep1.out")"
grep -q 'COMMANDS:' "$SB/keep2.out" || fail "nftban suricata --help is not the module help: $(sed -n '1,4p' "$SB/keep2.out")"
pass "search/suricata show their module help"
# The per-verb help reads the registry with yq (bundled at /usr/lib/nftban/bin/yq in the
# packages); without yq on this runner it falls back to the module help by design.
if [[ "$(PATH=/usr/local/bin:/usr/bin:/bin yq --version 2>/dev/null || true)" == *mikefarah* ]]; then
    grep -q '^Usage: nftban firewall rebuild' "$SB/keep3.out" && grep -q '^Changes state: yes' "$SB/keep3.out" && grep -q '^Example:' "$SB/keep3.out" \
        || fail "nftban firewall rebuild --help has no own usage/changes/example: $(sed -n '1,6p' "$SB/keep3.out")"
    cmp -s "$SB/keep3.out" "$SB/keep4.out" && fail "nftban firewall rebuild --help is the parent help verbatim"
    pass "a state-changing subcommand (firewall rebuild) has its own usage, 'Changes state' and example"
else
    echo "SKIP: per-verb registry help (no mikefarah yq on /usr/local/bin:/usr/bin:/bin)"
fi
echo "ALL PASS"
