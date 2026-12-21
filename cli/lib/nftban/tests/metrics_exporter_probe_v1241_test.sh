#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.241 - metrics without the symlink: read-only exporter probe, print-only advice,
# removal of NFTBan's own batch-5 link only
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="metrics_exporter_probe_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="v1.241 row 1327, owner 2026-12-22: the batch-5 nftban.prom symlink into the distro node exporter's directory is revoked. Sources the REAL lib/nftban_metrics.sh; a systemctl stub (is-active, show MainPID/ExecStart/EnvironmentFiles/DropInPaths/Environment), a fake exporter executable whose --help is a fixture, and an argv fixture (the cmdline reader is the only function replaced) stand in for the unit. Asserts every row of the design v2 outcome table: NO_EXPORTER; UNKNOWN (no main process, no textfile default, flag not in --help); TEXTFILE_OFF (--no-collector.textfile, --collector.disable-defaults without --collector.textfile); INTEGRATED; MULTI + printable prints the exact ARGS line keeping every current directory plus NFTBan's and the restart command (also with ARGS already set and with IFS changed); MULTI not printable (drop-in, ExecStart without $ARGS, ARGS file edited but not restarted, ARGS with a $ expansion, two EnvironmentFiles, ARGS in Environment=) prints the flag only; SINGLE prints the owner's text verbatim. The probe, the report and the status line write nothing (env file, distro dir and sandbox unchanged, no systemctl start/stop/restart/enable/disable/daemon-reload call). The old-link removal: NFTBan's link removed (also a dangling one), a regular file, a foreign link and a relative link to the same file kept, a directory that is a symlink or not confirmed by the probe untouched, NFTBan's file never touched, a second run is a no-op. The link-creating functions are gone. Hermetic: mktemp sandbox, stubs only, no network, no firewall change."
#
# meta:input="sandbox dirs, a systemctl stub, a fake exporter --help, argv fixtures"
# meta:output="PASS/FAIL lines; exit 0 on all-pass"
# meta:depends="bash,sha256sum,find,readlink,mktemp,timeout"
# meta:inventory.files="cli/lib/nftban/lib/nftban_metrics.sh"
# meta:inventory.binaries="bash,sha256sum,find,readlink,mktemp,timeout"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_PROMETHEUS_TEXTFILE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="metrics_exporter_probe_v1241_test"
# meta:ta.owner="metrics"
# meta:ta.module="metrics"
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC="$LIB/lib/nftban_metrics.sh"
[[ -r "$SRC" ]] || { echo "PRECONDITION_MISSING: $SRC" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }
has() { [[ "$1" == *"$2"* ]]; }

T="$(mktemp -d "${TMPDIR:-/tmp}/metrics_probe.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/conf" "$T/own" "$T/distro" "$T/m"
OWN="$T/own"; DD="$T/distro"; EXE="$T/bin/fake-node-exporter"; ENVF="$T/default-node-exporter"
printf 'node_apt_upgrades_pending 0\n' > "$DD/apt.prom"
printf 'nvme_x 1\n' > "$DD/nvme.prom"
printf 'nftban_daemon_up 1\n' > "$OWN/nftban.prom"

# fake installed exporter: --help prints the fixture
cat > "$EXE" <<'EOF'
#!/bin/bash
[[ "${1:-}" == --help ]] && { cat "$MT/help"; exit 0; }
exit 2
EOF
chmod +x "$EXE"
# systemctl stub: answers from $MT/m/*, logs every call
cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >> "$MT/calls"
if [[ "$1" == is-active ]]; then u="${*: -1}"; [[ -f "$MT/m/active" && "$(cat "$MT/m/active")" == "$u" ]]; exit; fi
if [[ "$1" == show ]]; then
    case "$3" in
        MainPID) cat "$MT/m/pid" 2>/dev/null || echo 0 ;;
        ExecStart) cat "$MT/m/execstart" 2>/dev/null ;;
        EnvironmentFiles) cat "$MT/m/envfiles" 2>/dev/null ;;
        DropInPaths) cat "$MT/m/dropin" 2>/dev/null ;;
        Environment) cat "$MT/m/environment" 2>/dev/null ;;
    esac
    exit 0
fi
exit 0
EOF
chmod +x "$T/bin/systemctl"

HELP_MULTI="      --collector.textfile.directory=/var/lib/prometheus/node-exporter ...
                                 Directory to read text files with metrics from,
                                 supports glob matching. (repeatable)
      --collector.vmstat.fields=\"^(oom_kill|pgpg|pswp|pg.*fault).*\""
HELP_SINGLE="      --collector.textfile.directory=\"/var/lib/prometheus/node-exporter\"
                                 Directory to read text files with metrics from.
      --collector.vmstat.fields=\"^(oom_kill|pgpg|pswp|pg.*fault).*\""
HELP_NODEFAULT="      --collector.textfile.directory=\"\"
                                 Directory to read text files with metrics from.
      --collector.vmstat.fields=\"x\""

# unit <help> <ARGS line or -> <argv...> : a fresh unit fixture (Debian/EPEL shape)
unit() {
    local help="$1" args="$2"; shift 2
    rm -f "$T/m/"*
    printf '%s\n' "$help" > "$T/help"
    echo prometheus-node-exporter > "$T/m/active"
    echo 4242 > "$T/m/pid"
    printf '%s\0' "$EXE" "$@" > "$T/m/argv"
    echo "{ path=$EXE ; argv[]=$EXE \$ARGS ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }" > "$T/m/execstart"
    echo "$ENVF (ignore_errors=no)" > "$T/m/envfiles"
    : > "$T/m/dropin"; : > "$T/m/environment"
    if [[ "$args" == - ]]; then rm -f "$ENVF"; else printf '# shipped default\n%s\n' "$args" > "$ENVF"; fi
}

run() {   # run <shell code using the lib functions>
    env PATH="$T/bin:$PATH" MT="$T" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$T/conf" \
        NFTBAN_PROMETHEUS_TEXTFILE_DIR="$OWN" bash -c '
        source "$1" >/dev/null 2>&1 || exit 90
        set +e
        _nftban_metrics_read_cmdline() { [[ "$1" == 4242 && -f "$MT/m/argv" ]] && cat "$MT/m/argv"; }
        eval "$2"' _ "$SRC" "$1" 2>&1
}
probe() { run '_nftban_metrics_exporter_probe'; }
report() { run 'p=$(_nftban_metrics_exporter_probe); _nftban_metrics_exporter_report "$p"; echo "ONE: $(_nftban_metrics_exporter_oneline "$p")"'; }
snap() { (cd "$T" && find distro own -exec sh -c 'for f; do if [ -L "$f" ]; then echo "L $f $(readlink "$f")"; elif [ -f "$f" ]; then sha256sum "$f"; else echo "D $f"; fi; done' _ {} +; sha256sum "$ENVF" 2>/dev/null) | sort; }

echo "=== 0. the link-creating code is gone ==="
out=$(run 'declare -F _nftban_metrics_link_distro_textfile _nftban_metrics_unlink_distro_textfile _nftban_metrics_distro_textfile_dir; echo rc=$?')
[[ "$out" == "rc=1" ]] && ok "0a no _link/_unlink/_distro_textfile_dir function" || bad "0a: $out"
grep -qE '\bln[[:space:]]+-s' "$SRC" && bad "0b ln -s still in nftban_metrics.sh" || ok "0b no ln -s in nftban_metrics.sh"

echo "=== 1. outcome table ==="
rm -f "$T/m/"*; out=$(probe)
has "$out" "state=NO_EXPORTER" && ok "1a no active unit -> NO_EXPORTER" || bad "1a: $out"

unit "$HELP_MULTI" 'ARGS=""'; echo 0 > "$T/m/pid"; out=$(report)
has "$out" "ONE: integration with prometheus-node-exporter could not be determined (main process of prometheus-node-exporter not readable)" \
    && ok "1b MainPID 0 -> UNKNOWN, status only" || bad "1b: $out"
unit "$HELP_MULTI" 'ARGS=""'; rm -f "$T/m/argv"; out=$(probe)
has "$out" "state=UNKNOWN" && ok "1c argv unreadable -> UNKNOWN" || bad "1c: $out"
unit "$HELP_NODEFAULT" 'ARGS=""'; out=$(probe)
has "$out" "state=UNKNOWN" && has "$out" "textfile directory of prometheus-node-exporter could not be determined" && ok "1d no argv dir + empty help default -> UNKNOWN" || bad "1d: $out"
unit "nothing about textfile here" "ARGS=\"--collector.textfile.directory=$DD\"" "--collector.textfile.directory=$DD"; out=$(probe)
has "$out" "state=UNKNOWN" && has "$out" "does not describe --collector.textfile.directory" && ok "1e flag not in --help -> UNKNOWN" || bad "1e: $out"

unit "$HELP_MULTI" 'ARGS="--no-collector.textfile"' --no-collector.textfile; out=$(probe)
has "$out" "state=TEXTFILE_OFF" && ok "1f --no-collector.textfile -> TEXTFILE_OFF" || bad "1f: $out"
unit "$HELP_MULTI" 'ARGS="--collector.disable-defaults --collector.cpu"' --collector.disable-defaults --collector.cpu; out=$(probe)
has "$out" "state=TEXTFILE_OFF" && ok "1g --collector.disable-defaults without --collector.textfile -> TEXTFILE_OFF" || bad "1g: $out"
unit "$HELP_MULTI" 'ARGS="--collector.disable-defaults --collector.textfile"' --collector.disable-defaults --collector.textfile; out=$(probe)
has "$out" "state=MULTI" && ok "1h --collector.disable-defaults WITH --collector.textfile is not OFF" || bad "1h: $out"

unit "$HELP_MULTI" "ARGS=\"--collector.textfile.directory=$OWN\"" "--collector.textfile.directory=$OWN"; out=$(report)
has "$out" "state=" || true
has "$out" "✓ prometheus-node-exporter reads $OWN" && [[ "$out" == *"ONE: "$'\n'* || "$out" == *"ONE: " ]] && ok "1i reads NFTBan's dir -> INTEGRATED, no status line" || bad "1i: $out"
unit "$HELP_SINGLE" "ARGS=\"--collector.textfile.directory $OWN/\"" --collector.textfile.directory "$OWN/"; out=$(probe)
has "$out" "state=INTEGRATED" && ok "1j 'flag value' form + trailing slash -> INTEGRATED" || bad "1j: $out"

unit "$HELP_MULTI" 'ARGS=""'; out=$(report)
want="ARGS=\"--collector.textfile.directory=/var/lib/prometheus/node-exporter --collector.textfile.directory=$OWN\""
has "$out" "To add NFTBan's directory, as root, set in $ENVF:" && has "$out" "       $want" && has "$out" "then: systemctl restart prometheus-node-exporter" \
    && has "$out" "Nothing was changed." && ok "1k MULTI + printable, shipped ARGS=\"\": exact line keeps the built-in dir + adds NFTBan's + restart" || bad "1k: $out"
has "$out" "ONE: nftban metrics not scraped by the distro exporter: set in $ENVF: $want, then: systemctl restart prometheus-node-exporter" \
    && ok "1l status line = 'nftban metrics not scraped by the distro exporter: <line>'" || bad "1l: $out"
unit "$HELP_MULTI" "ARGS='--web.listen-address=127.0.0.1:9100 --collector.textfile.directory=$DD --collector.textfile.directory /srv/x'" \
    --web.listen-address=127.0.0.1:9100 "--collector.textfile.directory=$DD" --collector.textfile.directory /srv/x; out=$(probe)
has "$out" "newargs=--web.listen-address=127.0.0.1:9100 --collector.textfile.directory=$DD --collector.textfile.directory=/srv/x --collector.textfile.directory=$OWN" \
    && ok "1m ARGS already set ('...'): other flags kept, every current dir kept in order, NFTBan's added" || bad "1m: $out"
out=$(run 'IFS=$'"'"'\n\t'"'"'; _nftban_metrics_exporter_probe')
has "$out" "printable=1" && has "$out" "newargs=--web.listen-address=127.0.0.1:9100 --collector.textfile.directory=$DD" && ok "1n same result with the CLI's IFS" || bad "1n: $out"

unit "$HELP_MULTI" 'ARGS=""'; echo /etc/systemd/system/prometheus-node-exporter.service.d/override.conf > "$T/m/dropin"; out=$(report)
has "$out" "printable=0" || true
has "$out" "Its start command is customised: add --collector.textfile.directory=$OWN" && ! has "$out" "ARGS=\"" && ok "1o drop-in -> not printable: the flag only, no file line" || bad "1o: $out"
unit "$HELP_MULTI" 'ARGS=""'; echo "{ path=$EXE ; argv[]=$EXE --web.listen-address=:9100 ; ignore_errors=no }" > "$T/m/execstart"; out=$(probe)
has "$out" "printable=0" && ok "1p ExecStart without \$ARGS -> not printable" || bad "1p: $out"
unit "$HELP_MULTI" "ARGS=\"--collector.textfile.directory=/srv/new\""; out=$(probe)
has "$out" "printable=0" && has "$out" "dir=/var/lib/prometheus/node-exporter" && ok "1q ARGS edited but not restarted (file != running argv) -> not printable; dirs from what RUNS" || bad "1q: $out"
unit "$HELP_MULTI" 'ARGS="$EXTRA"'; out=$(probe)
has "$out" "printable=0" && ok "1r ARGS with a \$ expansion -> not printable" || bad "1r: $out"
unit "$HELP_MULTI" 'ARGS=""'; printf '%s\n%s\n' "$ENVF (ignore_errors=no)" "/etc/default/other (ignore_errors=yes)" > "$T/m/envfiles"; out=$(probe)
has "$out" "printable=0" && ok "1s two EnvironmentFiles -> not printable" || bad "1s: $out"
unit "$HELP_MULTI" 'ARGS=""'; echo 'ARGS=--collector.cpu' > "$T/m/environment"; out=$(probe)
has "$out" "printable=0" && ok "1t ARGS in Environment= -> not printable" || bad "1t: $out"
unit "$HELP_MULTI" -; out=$(probe)
has "$out" "printable=0" && ok "1u EnvironmentFile missing -> not printable" || bad "1u: $out"

unit "$HELP_SINGLE" 'ARGS=""'; out=$(report)
OWNER="NFTBan metrics produced; integration with this node_exporter not completed; other applications' metrics unaffected"
has "$out" "  ℹ️  $OWNER" && has "$out" "ONE: $OWNER" && ! has "$out" "ARGS=" && ! has "$out" "INSTEAD" && ok "1v SINGLE -> the owner's text verbatim, no config line offered" || bad "1v: $out"

echo "=== 2. the probe, report and status line write nothing ==="
unit "$HELP_MULTI" 'ARGS=""'; before=$(snap); : > "$T/calls"
run 'p=$(_nftban_metrics_exporter_probe); _nftban_metrics_exporter_report "$p"; _nftban_metrics_exporter_oneline "$p"' >/dev/null
after=$(snap)
[[ "$before" == "$after" ]] && ok "2a env file, distro dir, NFTBan dir byte-identical" || bad "2a: $(diff <(echo "$before") <(echo "$after"))"
grep -qE 'systemctl (start|stop|restart|reload|enable|disable|daemon-reload|mask|edit|set-property)' "$T/calls" && bad "2b mutating systemctl call: $(cat "$T/calls")" || ok "2b only is-active/show calls ($(wc -l < "$T/calls"))"

echo "=== 3. old link removal ==="
L="$DD/nftban.prom"
rmlink() { run 'p=$(_nftban_metrics_exporter_probe); _nftban_metrics_remove_old_link "$p" true; echo rc=$?'; }
unit "$HELP_MULTI" "ARGS=\"--collector.textfile.directory=$DD\"" "--collector.textfile.directory=$DD"
ln -s "$OWN/nftban.prom" "$L"; before=$(cd "$DD" && sha256sum apt.prom nvme.prom); out=$(rmlink)
[[ ! -e "$L" && ! -L "$L" ]] && has "$out" "✓ Removed the old NFTBan link $L" && [[ -f "$OWN/nftban.prom" && ! -L "$OWN/nftban.prom" ]] \
    && [[ "$(cd "$DD" && sha256sum apt.prom nvme.prom)" == "$before" ]] && ok "3a NFTBan's link removed; its target and the other files untouched" || bad "3a: $out"
out=$(rmlink); [[ "$out" == "rc=0" ]] && ok "3b second run: no-op, no output" || bad "3b: $out"
printf 'other_app 1\n' > "$L"; h=$(sha256sum < "$L"); out=$(rmlink)
[[ -f "$L" && ! -L "$L" && "$(sha256sum < "$L")" == "$h" && "$out" == "rc=0" ]] && ok "3c a regular file nftban.prom is kept" || bad "3c: $out"
rm -f "$L"; ln -s /srv/other/nftban.prom "$L"; out=$(rmlink)
[[ -L "$L" && "$(readlink "$L")" == /srv/other/nftban.prom ]] && ok "3d a link with another target is kept" || bad "3d: $out"
rm -f "$L"; ln -s "../own/nftban.prom" "$L"; out=$(rmlink)
[[ -L "$L" ]] && ok "3e a relative link to the same file is kept (target not byte-equal)" || bad "3e: $out"
rm -f "$L"; mv "$OWN/nftban.prom" "$T/held"; ln -s "$OWN/nftban.prom" "$L"; out=$(rmlink); mv "$T/held" "$OWN/nftban.prom"
[[ ! -L "$L" ]] && ok "3f a dangling link to NFTBan's target is removed (never followed)" || bad "3f: $out"
mkdir -p "$T/real"; ln -s "$OWN/nftban.prom" "$T/real/nftban.prom"; ln -s "$T/real" "$T/viadir"
unit "$HELP_MULTI" "ARGS=\"--collector.textfile.directory=$T/viadir\"" "--collector.textfile.directory=$T/viadir"; out=$(rmlink)
[[ -L "$T/real/nftban.prom" ]] && ok "3g a directory that is a symlink: nothing removed" || bad "3g: $out"
ln -s "$OWN/nftban.prom" "$T/real/nftban.prom.keep" 2>/dev/null; mkdir -p "$T/unconfirmed"; ln -s "$OWN/nftban.prom" "$T/unconfirmed/nftban.prom"
unit "$HELP_MULTI" "ARGS=\"--collector.textfile.directory=$DD\"" "--collector.textfile.directory=$DD"; out=$(rmlink)
[[ -L "$T/unconfirmed/nftban.prom" ]] && ok "3h a directory the running exporter does not read: untouched" || bad "3h: $out"
rm -f "$T/m/"*; ln -sf "$OWN/nftban.prom" "$L" 2>/dev/null || { rm -f "$L"; ln -s "$OWN/nftban.prom" "$L"; }; out=$(rmlink)
[[ -L "$L" && "$out" == "rc=0" ]] && ok "3i exporter not running (directory not confirmed): nothing removed, rc 0" || bad "3i: $out"
unit "$HELP_MULTI" "ARGS=\"--collector.textfile.directory=$OWN\"" "--collector.textfile.directory=$OWN"; out=$(rmlink)
[[ -f "$OWN/nftban.prom" && ! -L "$OWN/nftban.prom" ]] && ok "3j NFTBan's own directory is never a removal target" || bad "3j: $out"

echo ""
echo "TOTAL: pass=$PASS fail=$FAIL"
[[ $FAIL -eq 0 ]]
