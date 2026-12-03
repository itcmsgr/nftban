#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.239.1 O4 — `tunnel enable`, `rbl enable` and `nftables check` find
# an existing unit even when systemctl's full listing is large (no SIGPIPE)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="timer_probe_sigpipe_cli_v1239_1_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="v1.239.1 O4 (v1.239.0 RC R5 lab2 1 run in 3, R1/R2: `nftban tunnel enable` / `nftban rbl enable` said 'timer not found' for an installed timer: `systemctl list-unit-files | grep -q` under the CLI's set -Eeuo pipefail — grep -q exits at the match, systemctl gets SIGPIPE, the pipeline returns 141). REAL CLI ENTRYPOINT (cli/sbin/nftban, its own pipefail/IFS), root on a lab host, with a fake systemctl first on PATH whose UNFILTERED listing prints the unit FIRST and then >300 KiB more (so a grep -q reader always closes the pipe early: the intermittent field failure made deterministic), and whose per-unit query prints just that unit. C1 `nftban tunnel enable`, C2 `nftban rbl enable`, C3 `nftban nftables check`: no 'not found', 5 runs each. NFTBAN_CONFIG_DIR / NFTBAN_TUNNEL_STATE_DIR point at a temp tree; systemctl enable/start are the fake (no unit is started). Host /etc and units untouched."
# meta:input="None"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure, 2 precondition missing"
# meta:depends="bash"
# meta:inventory.files="cli/sbin/nftban,cli/lib/nftban/cli/cmd_tunnel.sh,cli/lib/nftban/cli/cmd_rbl.sh,cli/lib/nftban/cli/cmd_nftables.sh"
# meta:inventory.binaries="systemctl"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_CONFIG_DIR,NFTBAN_TUNNEL_STATE_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# meta:ta.id="timer_probe_sigpipe_cli_v1239_1_test"
# meta:ta.owner="cli"
# meta:ta.module="pipefail-epipe"
# meta:ta.execution_class="ROOT_LAB"
# meta:ta.gate="lab-manual"
# meta:ta.hermetic="false"
# meta:ta.requires_root="true"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
PASS=0; FAIL=0
ok(){ printf '  ✓ %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  ✗ %s — %s\n' "$1" "${2:-}"; FAIL=$((FAIL+1)); }

[[ $EUID -eq 0 ]] || { echo "PRECONDITION: needs root (tunnel enable / nftables check refuse non-root)"; exit 2; }
[[ -f "$ROOT/cli/sbin/nftban" ]] || { echo "PRECONDITION: cli/sbin/nftban missing"; exit 2; }

W="$(mktemp -d /tmp/nftban-o4.XXXXXX)"; trap 'rm -rf -- "${W:?}"' EXIT
mkdir -p "$W/bin" "$W/etc" "$W/tunnel"
cat > "$W/bin/systemctl" <<'EOF'
#!/bin/bash
# Fake systemctl. Unfiltered list-unit-files / list-units: the wanted units FIRST, then
# >300 KiB more, so a `| grep -q` reader always closes the pipe before the producer is done.
# A per-unit query prints just that unit. Everything else succeeds, except `status`
# (4 = no such unit), so an old-code fallback cannot hide a failed probe.
units=(nftban-tunnel.timer nftban-rbl-check.timer nftables.service)
case "${1:-}" in
  list-unit-files|list-units)
    shift; want=""
    for a in "$@"; do [[ "$a" == -* ]] || want="$a"; done
    if [[ -n "$want" ]]; then printf '%s loaded active waiting x\n' "$want"; exit 0; fi
    for u in "${units[@]}"; do printf '%s enabled enabled\n' "$u"; done
    for ((i = 0; i < 6000; i++)); do printf 'filler-%05d.service                     static -\n' "$i"; done
    exit 0 ;;
  status) exit 4 ;;
  *) exit 0 ;;
esac
EOF
for b in dig host nslookup; do printf '#!/bin/bash\nexit 0\n' > "$W/bin/$b"; done
chmod 0755 "$W/bin"/*

cli(){ env PATH="$W/bin:$PATH" NFTBAN_LIB_DIR="$ROOT/cli/lib/nftban" NFTBAN_CONFIG_DIR="$W/etc" \
       NFTBAN_TUNNEL_STATE_DIR="$W/tunnel" bash "$ROOT/cli/sbin/nftban" "$@" 2>&1; }

# Non-vacuity of the fake: an unfiltered `| grep -q` against it fails under pipefail.
( set -o pipefail; PATH="$W/bin:$PATH" systemctl list-unit-files | grep -q nftban-tunnel.timer ); prc=$?
[[ $prc -ne 0 ]] && ok "F0 fake listing makes 'systemctl list-unit-files | grep -q' fail under pipefail (rc $prc): the field failure, deterministic" \
    || no "F0 fake listing did not reproduce SIGPIPE" "rc=$prc"

probe(){  # probe <id> <not-found text> <cli args...>
    local id="$1" nf="$2" _ bad=0 out=""; shift 2
    for _ in 1 2 3 4 5; do
        out="$(cli "$@")"
        [[ "$out" == *"$nf"* ]] && bad=$((bad+1))
    done
    [[ $bad -eq 0 ]] && ok "$id nftban $* — unit found in 5/5 runs" \
        || no "$id nftban $*" "'$nf' in $bad/5 runs; last: $(grep -m1 -F "$nf" <<<"$out")"
}
echo "== O4: real CLI entrypoint, large unit listing =="
probe C1 "nftban-tunnel.timer not found"  tunnel enable
probe C2 "nftban-rbl-check.timer not found" rbl enable
probe C3 "nftables service not found"      nftables check

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
