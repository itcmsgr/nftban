#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - one banner, one renderer, one policy
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="banner_one_renderer_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="BUG-CLI-BANNER-CONTRACT-INCONSISTENT-AND-MACHINE-OUTPUT-CONTAMINATED. Runs the real core/nftban_output.sh. A one banner per run, also over child processes; B who gets none (flags, environment, output class, no terminal); C the label is a registered path, never an argument; D the protection state is shown only from the caller or from a result of at most 5 minutes, with its age, else 'not confirmed'; E the box is closed and nothing is cut off at 80 and 120 columns, with and without emoji, in four locales; F no hostname, systemctl, nft, curl or dig call; G mode: one word, both named, or unknown; H capture: values masked, exit code line. Replaces b1b_banner_compact_v1873_test, which demanded the compact line with a green sign from 'the daemon is active' alone. Hermetic."
#
# meta:inventory.files="cli/lib/nftban/core/nftban_output.sh,cli/lib/nftban/data/command_output_classes.tsv"
# meta:inventory.binaries="bash,jq,awk,sed,touch"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_TTY,NFTBAN_BANNER_MODE,NFTBAN_VALIDATE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="banner_one_renderer_v1242_test"
# meta:ta.owner="cli"
# meta:ta.module="banner"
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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
no() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
is() { if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1: got '$2', expected '$3'"; fi; }
has() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1: '$3' not in: ${2:0:600}"; fi; }
hasnt() { if [[ "$2" != *"$3"* ]]; then ok "$1"; else no "$1: '$3' found"; fi; }

# Commands that a banner must not start: each call is recorded.
mkdir -p "$W/bin" "$W/val"
for c in hostname systemctl nft curl wget dig host getent nftban-validate; do
    printf '#!/bin/sh\necho "%s $*" >> "%s/called"\nexit 1\n' "$c" "$W" > "$W/bin/$c"; chmod 755 "$W/bin/$c"
done

# b <script>: a new shell with the real module on a simulated terminal
b() {
    env -u NFTBAN_BANNER_DONE -u NFTBAN_BANNER_MODE -u NFTBAN_NO_BANNER -u NFTBAN_QUIET -u NFTBAN_OUTPUT_JSON \
        PATH="$W/bin:$PATH" NFTBAN_LIB_DIR="$LIB" NFTBAN_TTY="${TTY-true}" NFTBAN_COLOR=false TERM=dumb \
        NFTBAN_WIDTH="${WIDTH:-80}" NFTBAN_VALIDATE_DIR="$W/val" NFTBAN_CONFIG_DIR="$W/etc" \
        NFTBAN_VERSION=9.8.7 bash -c '
        source "$NFTBAN_LIB_DIR/core/nftban_output.sh"
        nftban_module_report_modes() { echo "NFTBAN_REPORT_EFFECTIVE_MODE=classic"; }
        '"$1" 2>&1 || true
}
count() { grep -c '| Open-source Linux Firewall & IPS for nftables' <<< "$1" || true; }

echo "=== A one banner per run ==="
o=$(b 'nftban_banner_dispatch feeds list; nftban_banner; nftban_banner_unified x; nftban_render_banner full
       bash -c "source \$NFTBAN_LIB_DIR/core/nftban_output.sh; nftban_banner_dispatch version"')
is "A1 dispatcher, module calls and a child process" "$(count "$o")" 1
is "A2 a core script without the dispatcher" "$(count "$(b 'nftban_banner; nftban_banner')")" 1
o=$(b 'nftban_banner_dispatch status; echo MID; nftban_banner DEGRADED:D-X; nftban_banner PROTECTED')
is "A3 status: one banner" "$(count "$o")" 1
is "A3 status: it waits for the state" "$(head -n 1 <<< "$o")" "MID"
has "A3 status: with that state" "$o" "Protection: 🟠 DEGRADED (checked now)"

echo "=== B who gets none ==="
for a in "status --json" "status -j" "feeds list --quiet" "feeds list -q" "status --brief" "version --short" \
         "version --numeric" "list --csv" "list --format json" "list --format=csv" "firewall logs show --raw" \
         "status --no-banner" "status --plain" "health summary" "health brief" "stats export" "export" \
         "zabbix discover" "metrics evidence-json" "login logs" "stats monitor" "watchdog trends"; do
    is "B1 $a" "$(count "$(b "nftban_banner_dispatch $a")")" 0
done
for a in "feeds list" "help" "hello x" "nosuchcommand" "zabbix discover --help" "list --format text" \
         "support --quick" "support -q" "logs status"; do
    is "B2 $a" "$(count "$(b "nftban_banner_dispatch $a")")" 1
done
for e in NFTBAN_NO_BANNER=1 NFTBAN_QUIET=1 NFTBAN_OUTPUT_JSON=true NFTBAN_BANNER_MODE=none \
         NFTBAN_BANNER_MODE=minimal "NFTBAN_SUPPRESS_BANNER_FOR='version feeds'"; do
    is "B3 $e" "$(count "$(b "$e; nftban_banner_dispatch feeds list")")" 0
done
is "B4 no terminal" "$(count "$(TTY=false b 'nftban_banner_dispatch feeds list')")" 0
is "B4 no terminal, detected without NFTBAN_TTY" "$(count "$(TTY='' b 'nftban_banner_dispatch feeds list')")" 0
is "B4 no terminal, mode full" "$(count "$(TTY=false b 'NFTBAN_BANNER_MODE=full; nftban_banner_dispatch feeds list')")" 1
is "B4 no terminal, mode full, --json" "$(count "$(TTY=false b 'NFTBAN_BANNER_MODE=full; nftban_banner_dispatch feeds list --json')")" 0
if command -v script >/dev/null 2>&1; then
    printf 'export NFTBAN_LIB_DIR=%q\nsource "$NFTBAN_LIB_DIR/core/nftban_output.sh"\necho "tty=$NFTBAN_TTY"\n' "$LIB" > "$W/t.sh"
    o=$(env -u NFTBAN_TTY TERM=dumb script -qec "bash $W/t.sh" /dev/null < /dev/null)
    has "B5 a real terminal is recognised" "$o" "tty=true"
fi

echo "=== C label ==="
lab() { grep '| Command:' <<< "$(b "nftban_banner_dispatch $1")" | sed -e 's/^| //' -e 's/ *|$//'; }
is "C1 command and subcommand" "$(lab 'feeds list')" "Command: nftban feeds list"
is "C2 an address is not shown" "$(lab 'ban 192.0.2.7 secret-reason')" "Command: nftban ban"
is "C3 an unknown word is not shown" "$(lab 'feeds hunter2')" "Command: nftban feeds"
is "C4 an unknown command is not shown" "$(lab 's3cr3t')" "Command: nftban"
is "C5 an alias shows the registered name" "$(lab 'log status')" "Command: nftban logs status"
is "C6 third level" "$(lab 'zabbix targets list')" "Command: nftban zabbix targets list"

echo "=== D protection ==="
# v1.243: never a bare "not confirmed": reason, meaning and next command are in the box.
box() { sed -e 's/^| //' -e 's/ *|$//' <<< "$(b "nftban_banner_dispatch ${1:-feeds list}")"; }
p() { grep 'Protection:' <<< "$(box "$@")" || true; }
NOT="Protection: ⚪ not checked by this command"
no_result() { # label, reason
    local o; o=$(box)
    is "$1: this command did not check" "$(grep 'Protection:' <<< "$o")" "$NOT"
    has "$1: the reason" "$o" "$2"; has "$1: the next command" "$o" "See: nftban status"
    hasnt "$1: no green light" "$o" "🟢"; hasnt "$1: not the old words" "$o" "not confirmed"
}
no_result "D1 missing" "No check in the last 5 minutes, not a fault"
echo '{"status":"protected"}' > "$W/val/last.json"; touch -d '-100 seconds' "$W/val/last.json"
[[ "$(p)" =~ ^Protection:\ 🟢\ PROTECTED\ \(checked\ 10[0-9]\ s\ ago\)$ ]] && ok "D2 fresh result with its age" || no "D2 $(p)"
hasnt "D2 no second line" "$(box)" "See: nftban status"
touch -d '-301 seconds' "$W/val/last.json"
no_result "D3 expired" "Last result: PROTECTED, 5 minutes ago"
echo '{"status":"down"}' > "$W/val/last.json"; touch -d '-14 hours' "$W/val/last.json"
no_result "D3 expired, down" "Last result: DOWN, 14 hours ago"
echo '{"status":"protected"}' > "$W/val/last.json"; touch -d '+1 hour' "$W/val/last.json"
no_result "D4 from the future" "The last result has a time in the future"
echo '{"status":"down"}' > "$W/val/last.json"
has "D5 down" "$(p)" "🔴 DOWN"
echo '{"status":"something-new"}' > "$W/val/last.json"
no_result "D6 an unknown word" "The last result could not be read"
echo 'broken' > "$W/val/last.json"
no_result "D7 a broken file" "The last result could not be read"
: > "$W/val/last.json"
no_result "D7 an empty file" "The last result could not be read"
if (( EUID != 0 )); then
    echo '{"status":"protected"}' > "$W/val/last.json"; chmod 000 "$W/val/last.json"
    no_result "D7 an unreadable file" "The last result could not be read"
    chmod 644 "$W/val/last.json"; chmod 000 "$W/val"
    no_result "D7 an unreadable directory" "The last result could not be read"
    chmod 755 "$W/val"
fi
rm -f "$W/val/last.json"
o=$(b 'nftban_banner DOWN:D-UNVERIFIED')
has "D8 could not be inspected: said as it is" "$o" "Protection: ⚪ UNKNOWN, the check could not read the firewall"
has "D8 next command" "$o" "With administrator rights: nftban health"; hasnt "D8 never PROTECTED" "$o" "PROTECTED"
# One verdict per screen: a command that prints its own gets no cached one, whatever the cache says.
for s in protected down none; do
    rm -f "$W/val/last.json"; [[ "$s" == none ]] || echo "{\"status\":\"$s\"}" > "$W/val/last.json"
    for a in health "health config" validate "firewall validate" "status --verbose"; do
        is "D9 $a, cache $s: a banner" "$(count "$(b "nftban_banner_dispatch $a")")" 1
        is "D9 $a, cache $s: no second verdict" "$(p "$a")" ""
    done
    is "D9 capture of health, cache $s" "$(grep -c 'Protection:' <<< "$(TTY=false b 'NFTBAN_BANNER_MODE=capture; nftban_banner_capture_begin health')" || true)" 0
done
rm -f "$W/val/last.json"

echo "=== D10 words for the administrator ==="
is "D10 PortScan bans" "$(b "_nftban_portscan_autoban() { echo 'yes block'; }; nftban_module_words portscan observing")" "detecting, bans scanners"
is "D10 PortScan alert only" "$(b "_nftban_portscan_autoban() { echo 'no alert'; }; nftban_module_words portscan observing")" "detecting only, bans are switched off"
is "D10 PortScan, not readable: no claim" "$(b "_nftban_portscan_autoban() { echo unknown; }; nftban_module_words portscan observing")" "detecting (bans: see nftban portscan status)"
is "D10 a word it does not know stays" "$(b 'nftban_module_words ddos new-word')" "new-word"
raw='LoginMon roundcube source present but produced no readable logs (reason=roundcube_present_log_logins_off_or_no_userlogins)'
o=$(b "nftban_plain_findings <<< '    [WARN] VAL-LOGINMON-002: $raw'")
hasnt "D11 no internal reason" "$o" "reason="; has "D11 the code stays for support" "$o" "[WARN] VAL-LOGINMON-002: Roundcube"
has "D11 the effect" "$o" "failed webmail logins are not detected"; has "D11 what to do" "$o" "To do: check log_driver and log_dir"
is "D11 an acknowledged source is not reworded" "$(b "nftban_plain_findings <<< '$raw — operator-acked via X'")" "$raw — operator-acked via X"

echo "=== E the box ==="
longhost="host-$(printf 'x%.0s' {1..90}).example.net"
printf '#!/bin/sh\necho "%s 6.1.0-test"\n' "$longhost" > "$W/bin/uname"; chmod 755 "$W/bin/uname"
for loc in C en_US.UTF-8 el_GR.UTF-8 zh_CN.UTF-8; do for wd in 80 120; do for em in yes no; do
    o=$(LANG=$loc LC_ALL=$loc WIDTH=$wd b "NFTBAN_BANNER_EMOJI=$em; nftban_banner_dispatch feeds list" | sed -e '/^$/d' -e '/setlocale/d')   # a host without that locale warns
    # Text columns: the emoji lines are longer in cells than in characters, so they are checked by count.
    bad=$(LC_ALL=C.UTF-8 awk -v em="$em" 'NR == 1 {n = length($0)} /🐧|⚪/ {next} length($0) != n || $0 !~ /^[+|].*[+|]$/' <<< "$o")
    joined=$(sed -n '/Host:/,/Uptime:/p' <<< "$o" | sed -e 's/^| //' -e 's/ *|$//' | tr -d '\n')
    [[ -z "$bad" && "$joined" == *"$longhost"* ]] && ok "E $loc $wd emoji=$em: closed, host complete" || no "E $loc $wd emoji=$em: $bad"
done; done; done
o=$(b "NFTBAN_BANNER_EMOJI=no; nftban_banner_dispatch feeds list")
hasnt "E no emoji when it is switched off" "$o" "⚪"
rm -f "$W/bin/uname"

echo "=== F nothing expensive ==="
rm -f "$W/called"
b 'nftban_banner_dispatch feeds list' > /dev/null
is "F no hostname, systemctl, nft or network program" "$(cat "$W/called" 2>/dev/null || true)" ""

echo "=== G mode ==="
m() { grep -o 'Mode: [^|]*' <<< "$(b "nftban_module_report_modes() { $1; }; nftban_banner_dispatch feeds list")" | sed 's/ *$//'; }
is "G1 both agree" "$(m 'echo NFTBAN_REPORT_EFFECTIVE_MODE=classic')" "Mode: classic"
is "G2 they differ" "$(m '[[ $1 == ddos ]] && echo NFTBAN_REPORT_EFFECTIVE_MODE=classic || echo NFTBAN_REPORT_EFFECTIVE_MODE=suricata')" "Mode: ddos classic, portscan suricata"
is "G3 not readable" "$(m 'return 1')" "Mode: unknown"

echo "=== H capture ==="
o=$(TTY=false b 'NFTBAN_BANNER_MODE=capture; nftban_banner_capture_begin ban 192.0.2.7 --reason=hunter2 --timeout 1h; nftban_banner_capture_end 3')
is "H1 one banner" "$(count "$o")" 1
has "H2 values are masked" "$o" "Command line: nftban ban <value> --reason=<value> --timeout <value>"
hasnt "H3 no address" "$o" "192.0.2.7"
hasnt "H4 no value" "$o" "hunter2"
[[ "$o" =~ Captured:\ [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\ \|\ OS: ]] && ok "H5 UTC time and OS" || no "H5 $o"
is "H6 last line" "$(tail -n 1 <<< "$o")" "Exit code: 3"
o=$(TTY=false b 'NFTBAN_BANNER_MODE=capture; nftban_banner_capture_begin status --json || echo CLEAN')
is "H7 --json stays clean" "$o" "CLEAN"

echo "RESULT: PASS=$PASS FAIL=$FAIL"
[[ "$FAIL" == 0 ]]
