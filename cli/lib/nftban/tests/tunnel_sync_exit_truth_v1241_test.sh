#!/usr/bin/env bash
# =============================================================================
# NFTBan - v1.241: tunnel exit codes, sync status without nft access
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="tunnel_sync_exit_truth_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="BUG-TUNNEL-SUBCOMMANDS-ALWAYS-RC0-AND-STDOUT-MARKER: every nftban tunnel subcommand returned 0 and printed a test marker on stdout. The REAL nftban_cmd_tunnel, enable and disable functions run with stubbed helpers: the subcommand exit code is returned, --json output is valid JSON, a timer that cannot be started or stays active is an error. BUG-SYNC-STATUS-OPERATOR-EPERM-REPORTED-AS-TABLE-MISSING: the REAL nftban_sync_status with a stub nft says UNKNOWN when the kernel cannot be read, not found only when it was read. Sandbox only; no network, no firewall change."
# meta:input="cli/lib/nftban/cli/cmd_tunnel.sh, core/nftban_sync.sh, lib/nft_probe.sh, install/systemd/nftban-tunnel.service (repo, read-only); temp dirs"
# meta:output="Pass/fail assertions; exit 0 on all-pass, 1 on any failure"
# meta:depends="bash,awk,sed,mktemp,grep,jq"
# meta:inventory.files="cli/lib/nftban/cli/cmd_tunnel.sh,cli/lib/nftban/core/nftban_sync.sh"
# meta:inventory.binaries="bash,awk,sed,mktemp,grep,jq"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_LIB_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="tunnel_sync_exit_truth_v1241_test"
# meta:ta.owner="cli"
# meta:ta.module="tunnel"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "$LIB/../../.." && pwd)"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  PASS $1"; }
no(){ FAIL=$((FAIL+1)); echo "  FAIL $1${2:+ - $2}"; }
is(){ if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "expected '$2', got '$3'"; fi; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }
W=$(mktemp -d); trap 'rm -rf -- "${W:?}"' EXIT

# Cut a function at the next section marker (JSON heredocs carry a column-0 brace).
cut_fn(){ awk -v n="$1" 'index($0, n "()")==1{f=1} f&&/^# =+$/{exit} f{print}' "$2"; }
TUN="$LIB/cli/cmd_tunnel.sh"
cut_fn nftban_cmd_tunnel "$TUN" > "$W/main.sh"
# The root check is not the subject here: the arms run without root.
cut_fn _tunnel_cmd_enable "$TUN" | sed 's/\$EUID -ne 0/0 -ne 0/' > "$W/enable.sh"
cut_fn _tunnel_cmd_disable "$TUN" | sed 's/\$EUID -ne 0/0 -ne 0/' > "$W/disable.sh"
for f in main enable disable; do [[ -s "$W/$f.sh" ]] || { echo "FATAL: $f not extracted"; exit 1; }; done

echo "[1] nftban tunnel returns the exit code of the subcommand"
tun(){ RC=0; OUT=$(bash -c '
        source "$1"; shift
        nftban_tunnel_load_config(){ :; }
        _tunnel_cmd_scan(){ echo "ERROR: DNS log unavailable" >&2; return 1; }
        _tunnel_cmd_top(){ echo "{\"suspects\": []}"; }
        _tunnel_cmd_usage(){ echo usage; }
        nftban_cmd_tunnel "$@"' _ "$W/main.sh" "$@" 2>/dev/null) || RC=$?; }
tun scan;        is "failed scan returns 1" 1 "$RC"
tun top --json;  is "successful subcommand returns 0" 0 "$RC"
if jq -e . >/dev/null 2>&1 <<<"$OUT"; then ok "--json output is valid JSON"; else no "--json output is not JSON" "$OUT"; fi
tun help;        is "help returns 0" 0 "$RC"
tun nosuch;      is "unknown subcommand returns 1" 1 "$RC"

echo "[2] enable and disable report what systemd did"
# timer <enable|disable> <start rc> <still active: 0 yes, 3 no> [config dir]
timer(){ RC=0; OUT=$(NFTBAN_CONFIG_DIR="${4:-$W/etc}" NFTBAN_LIB_DIR="$W/nolib" START_RC="$2" ACTIVE_RC="$3" ST="$W/state" bash -c '
        source "$1"
        systemctl(){ case "$1" in
            list-unit-files) echo "nftban-tunnel.timer disabled";;
            start) return "$START_RC";;
            is-active|is-enabled) return "$ACTIVE_RC";;
            *) return 0;; esac; }
        chown(){ :; }
        nftban_tunnel_state_dir(){ echo "$ST"; }
        "$2"' _ "$W/$1.sh" "_tunnel_cmd_$1" 2>&1) || RC=$?; }
timer enable 0 0;  is "enable: timer started, exit 0" 0 "$RC"
if grep -q '^NFTBAN_TUNNEL_ENABLED="YES"' "$W/etc/conf.d/tunnel/main.conf.local"; then ok "enable: setting saved"; else no "enable: setting not saved"; fi
timer enable 1 3;  is "enable: timer did not start, exit 1" 1 "$RC"
if [[ "$OUT" != *"monitoring enabled"* ]]; then ok "enable: no success text after a failed start"; else no "enable: success text after a failed start"; fi
timer disable 0 3; is "disable: timer gone, exit 0" 0 "$RC"
timer disable 0 0; is "disable: timer still active, exit 1" 1 "$RC"
if [[ "$OUT" != *"monitoring disabled"* ]]; then ok "disable: no success text while the timer runs"; else no "disable: success text while the timer runs"; fi
: > "$W/afile"
timer enable 0 0 "$W/afile"; is "enable: setting cannot be saved, exit 1" 1 "$RC"

echo "[3] an advisory scan leaves no failed unit"
if grep -q '^SuccessExitStatus=1$' "$ROOT/install/systemd/nftban-tunnel.service"; then ok "unit accepts exit 1"; else no "unit does not accept exit 1"; fi

echo "[4] nftban sync status: UNKNOWN is not absent"
awk '/^nftban_sync_status\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$LIB/core/nftban_sync.sh" > "$W/sync.sh"
mkdir -p "$W/bin"
cat > "$W/bin/nft" <<'STUB'
#!/usr/bin/env bash
case "$MODE" in
    eperm)  echo "Error: Could not process rule: Operation not permitted" >&2; exit 1;;
    absent) if [[ "$*" == "list tables" ]]; then echo "table ip other"; exit 0; fi; echo "Error: No such file or directory" >&2; exit 1;;
    empty)  if [[ "$*" == "list tables" ]]; then exit 0; fi; exit 1;;
    present) if [[ "$*" == "list tables" ]]; then printf 'table ip nftban\ntable ip6 nftban\n'; exit 0; fi; [[ "$2" == table ]] && { echo "table $3 nftban {"; echo "}"; exit 0; }; exit 1;;
esac
STUB
chmod +x "$W/bin/nft"
syn(){ RC=0; OUT=$(PATH="$W/bin:$PATH" MODE="$1" NFTBAN_LIB_DIR="$LIB" NFTBAN_DATA_DIR="$W/data" bash -c '
        IFS=$'"'"'\n\t'"'"'
        source "$NFTBAN_LIB_DIR/lib/nft_schema.sh" >/dev/null 2>&1
        nftban_output(){ echo "$2"; }
        source "$1"; nftban_sync_status' _ "$W/sync.sh" 2>&1) || RC=$?; }
syn eperm;  is "no nft access: exit 1" 1 "$RC"
if [[ "$OUT" == *UNKNOWN* && "$OUT" != *"not found"* ]]; then ok "no nft access: UNKNOWN, not 'not found'"; else no "no nft access" "$OUT"; fi
if [[ "$OUT" != *"Run: nftban sync"* ]]; then ok "no nft access: no sync advice"; else no "no nft access: sync advised"; fi
syn absent; is "table absent: exit 1" 1 "$RC"
if [[ "$OUT" == *"not found"* && "$OUT" == *"Run: nftban sync"* ]]; then ok "table absent: not found, with the command"; else no "table absent" "$OUT"; fi
syn empty
if [[ "$OUT" == *"not found"* ]]; then ok "empty table list: not found, as before"; else no "empty table list" "$OUT"; fi
syn present
if [[ "$OUT" == *exists* && "$OUT" != *UNKNOWN* ]]; then ok "tables present: exists"; else no "tables present" "$OUT"; fi

echo "[5] a warning about the SSH port reaches the caller"
FRAG="$LIB/lib/nft_fragment.sh"
awk '/^_nft_fragment_warn\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$FRAG" > "$W/warn.sh"
OUT=$(bash -c 'source "$1"; _nft_fragment_warn "SSH port 22 stripped"' _ "$W/warn.sh" 2>&1 >/dev/null)
is "no log function: warning on stderr" "WARNING: SSH port 22 stripped" "$OUT"
OUT=$(bash -c 'log(){ echo "[$1] $2"; }; source "$1"; _nft_fragment_warn "x"' _ "$W/warn.sh" 2>/dev/null)
is "maintenance log function is used when it exists" "[WARN] x" "$OUT"
if grep -qE '^[[:space:]]+log "WARN"' <<<"$(grep -v '_nft_fragment_warn' "$FRAG" | grep 'SYNPROXY')"; then no "a direct log call is left"; else ok "no direct log call left"; fi

echo "[5b] timers: a refused enable names the root shell and the command"
awk '/^_timer_unit_file_change_hint\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$LIB/cli/cmd_timers.sh" | sed 's/[$]{EUID:-[$](id -u)}/$FAKE_UID/' > "$W/hint.sh"
OUT=$(FAKE_UID=1000 bash -c 'source "$1"; _timer_unit_file_change_hint enable nftban-health.timer' _ "$W/hint.sh" 2>&1)
if [[ "$OUT" == *"From a root shell: nftban timers enable nftban-health.timer"* ]]; then ok "operator: root shell named, with the command"; else no "operator hint" "$OUT"; fi
OUT=$(FAKE_UID=0 bash -c 'source "$1"; _timer_unit_file_change_hint disable nftban-health.timer' _ "$W/hint.sh" 2>&1)
if [[ "$OUT" != *"root shell"* && "$OUT" == *"systemctl status nftban-health.timer"* ]]; then ok "root: not blamed on permission"; else no "root hint" "$OUT"; fi

echo "[6] the config alias helper is loaded from its real place"
ALIAS=$(grep -oE 'NFTBAN_LIB_DIR:-/usr/lib/nftban\}/lib/nftban_config_alias\.sh' "$LIB/helpers/suricata_effective_config.sh" || true)
if [[ -n "$ALIAS" && -f "$LIB/lib/nftban_config_alias.sh" ]]; then ok "path exists"; else no "path does not exist"; fi

echo "RESULT: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
