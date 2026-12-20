#!/usr/bin/env bash
# =============================================================================
# NFTBan - `health conflicts --fix` never flushes iptables under rootful Podman (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="conflicts_fix_podman_runtime_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-13"
# meta:description="BUG-CONFLICTS-FIX-FLUSHES-ROOTFUL-PODMAN-IPTABLES (v1.241, proven on the lab VM: Podman 5.7.0, netavark firewall_driver=iptables, netfilter-persistent active, Docker stopped). _nftban_container_runtime_active checked only systemd units; rootful Podman has no daemon (podman.service/podman.socket inactive while containers run), so nftban_remove_iptables took the no-runtime branch: stop the iptables services and iptables -F/-X, which deleted every NETAVARK filter rule (incl. the network isolation chains). Now a netavark network with firewall state (/run/containers/networks/firewall/networks/<id>) counts as a runtime, and unreadable state counts as present (never flush). Sources the REAL core/nftban_firewall_conflicts.sh under strict IFS and runs nftban_remove_conflicts --yes with systemctl / iptables / iptables-save stubs that only RECORD; the netavark state directory is a sandbox path (NFTBAN_NETAVARK_STATE_DIR). Arms: P1 an active netavark network + iptables service, no unit runtime -> disabled only, nothing stopped or flushed, hint 'podman network reload --all'; P2 hidden entry counts; P3 state path not a directory (unreadable) -> present; P4 (non-root only) directory mode 000 -> present; N1 empty state directory -> no runtime, stop + flush as before; N2 no state directory -> no runtime, stop + flush; N3 docker unit active wins, docker hint unchanged. Negative control: with PODMAN_REF_ROOT=<tree before the fix>, P1 FLUSHES there. In-memory/hermetic: no firewall, service or container is touched."
# meta:input="cli/lib/nftban/core/nftban_firewall_conflicts.sh"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,mktemp,grep,chmod"
# meta:inventory.files="cli/lib/nftban/core/nftban_firewall_conflicts.sh"
# meta:inventory.binaries="bash,mktemp,grep,chmod"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_DATA_DIR,NFTBAN_NETAVARK_STATE_DIR,PODMAN_REF_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="conflicts_fix_podman_runtime_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="firewall-conflicts"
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
IFS=$'\n\t'

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$SCRIPT_DIR/../../../.." && pwd)
[[ -f "$REPO/cli/lib/nftban/core/nftban_firewall_conflicts.sh" ]] || { echo "NOT_EXECUTED: missing conflicts lib" >&2; exit 1; }

PASS=0; FAIL=0
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s (%s)\n' "$1" "$2"; FAIL=$((FAIL+1)); }

W=$(mktemp -d); trap 'chmod -R u+rwx "$W" 2>/dev/null || true; rm -rf "$W"' EXIT
export W
mkdir -p "$W/etc/sysconfig"
printf '*filter\n:INPUT DROP [0:0]\nCOMMIT\n' > "$W/etc/sysconfig/iptables"

# run <repo root> <active units> <netavark state path> : nftban_remove_conflicts --yes, recorded calls in $W/calls
run(){
    : > "$W/calls"; rm -rf "$W/data"; mkdir -p "$W/data/backup"
    ACTIVE="$2" NFTBAN_LIB_DIR="$1/cli/lib/nftban" NFTBAN_DATA_DIR="$W/data" NFTBAN_NETAVARK_STATE_DIR="$3" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        # shellcheck source=/dev/null
        source "$1"
        isact(){ [[ " $ACTIVE " == *" $1 "* ]]; }
        systemctl(){
            case "$1" in
                is-active) isact "${!#}" ;;
                is-enabled) if isact "${!#}"; then echo enabled; else echo disabled; return 1; fi ;;
                *) local IFS=" "; echo "systemctl $*" >> "$W/calls" ;;
            esac
        }
        iptables(){ local IFS=" "; echo "iptables $*" >> "$W/calls"; }
        ip6tables(){ local IFS=" "; echo "ip6tables $*" >> "$W/calls"; }
        iptables-legacy(){ local IFS=" "; echo "iptables-legacy $*" >> "$W/calls"; }
        iptables-save(){ printf "*filter\n-A FORWARD -j NETAVARK_FORWARD\nCOMMIT\n"; }
        ip6tables-save(){ printf "*filter\nCOMMIT\n"; }
        ufw(){ return 1; }
        _nftban_conflict_paths(){ case "$1" in iptables) echo "$W/etc/sysconfig/iptables" ;; esac; }
        nftban_detect_distro(){ echo debian; }
        nftban_remove_fail2ban(){ echo "remove fail2ban" >> "$W/calls"; }
        nftban_remove_firewalld(){ echo "remove firewalld" >> "$W/calls"; }
        nftban_remove_ufw(){ echo "remove ufw" >> "$W/calls"; }
        nftban_remove_csf(){ echo "remove csf" >> "$W/calls"; }
        nftban_delete_ghost_table_if_empty(){ :; }
        nftban_cleanup_ghost_tables(){ :; }
        nftban_validate_hook_authority(){ :; }
        nftban_remove_conflicts --yes --panel none' _ "$1/cli/lib/nftban/core/nftban_firewall_conflicts.sh" 2>&1
}
flushed(){ grep -qE '^ip6?tables(-legacy)? -[FX]' "$W/calls"; }
stopped(){ grep -qE '^systemctl stop ' "$W/calls"; }

NA="$W/run/containers/networks/firewall/networks"
mkdir -p "$NA"; : > "$NA/99c09a9de4436d3ecd2b9b5c2bc5d69e78ac8408f8ce12173d22109d738c82ad"

echo "=== P1: active netavark network + netfilter-persistent, no runtime unit -> disable only ==="
out=$(run "$REPO" "netfilter-persistent" "$NA") || true
grep -qx 'systemctl disable netfilter-persistent' "$W/calls" && ok "P1 service disabled (no boot load)" || no "P1 disable" "$(cat "$W/calls")"
if stopped; then no "P1 stopped live under Podman" "$(cat "$W/calls")"; else ok "P1 nothing stopped live"; fi
if flushed; then no "P1 iptables flushed under Podman" "$(cat "$W/calls")"; else ok "P1 no iptables -F/-X"; fi
[[ "$out" == *"container runtime 'podman' is active"* && "$out" == *"podman network reload --all"* && "$out" != *"systemctl restart podman"* ]] \
    && ok "P1 names podman and the netavark reload (no daemon restart)" || no "P1 message" "$out"

echo "=== P2: only a hidden entry -> still present ==="
H="$W/hidden"; mkdir -p "$H"; : > "$H/.netavark-net"
out=$(run "$REPO" "netfilter-persistent" "$H") || true
if flushed || stopped; then no "P2 hidden entry ignored" "$(cat "$W/calls")"; else ok "P2 hidden entry counts: no stop, no flush"; fi

echo "=== P3: state path is not a directory (unreadable as a directory) -> present ==="
: > "$W/notadir"
out=$(run "$REPO" "netfilter-persistent" "$W/notadir") || true
if flushed || stopped; then no "P3 unreadable state flushed" "$(cat "$W/calls")"; else ok "P3 unreadable state = runtime may be present: no stop, no flush"; fi

echo "=== P4: state directory mode 000 (non-root only) -> present ==="
if [[ $(id -u) -ne 0 ]]; then
    U="$W/unreadable"; mkdir -p "$U"; : > "$U/net"; chmod 000 "$U"
    out=$(run "$REPO" "netfilter-persistent" "$U") || true
    chmod 700 "$U"
    if flushed || stopped; then no "P4 unreadable dir flushed" "$(cat "$W/calls")"; else ok "P4 unreadable directory: no stop, no flush"; fi
else
    echo "  [SKIP] P4 runs as root (a mode-000 directory is readable to root)"
fi

echo "=== N1: empty state directory -> no runtime, stop + flush as before ==="
E="$W/empty"; mkdir -p "$E"
out=$(run "$REPO" "netfilter-persistent" "$E") || true
stopped && flushed && ok "N1 no active netavark network: unchanged v1.240 behaviour (stop + flush filter)" || no "N1" "$(cat "$W/calls")"

echo "=== N2: no state directory -> no runtime, stop + flush as before ==="
out=$(run "$REPO" "netfilter-persistent" "$W/absent") || true
stopped && flushed && ok "N2 no Podman: unchanged v1.240 behaviour" || no "N2" "$(cat "$W/calls")"

echo "=== N3: docker unit active + netavark state -> docker reported, docker hint ==="
out=$(run "$REPO" "netfilter-persistent docker" "$NA") || true
if flushed || stopped; then no "N3 flushed" "$(cat "$W/calls")"; else ok "N3 no stop, no flush"; fi
[[ "$out" == *"container runtime 'docker' is active"* && "$out" == *"systemctl restart docker"* ]] && ok "N3 docker first, hint unchanged" || no "N3 message" "$out"

if [[ -n "${PODMAN_REF_ROOT:-}" ]]; then
    echo "=== Negative control: P1 on the tree before the fix ($PODMAN_REF_ROOT) ==="
    out=$(run "$PODMAN_REF_ROOT" "netfilter-persistent" "$NA") || true
    flushed && ok "NC before the fix, P1 flushes iptables (the defect is reproduced)" || no "NC reference did not flush" "$(cat "$W/calls")"
fi

echo
echo "Results: PASS=$PASS  FAIL=$FAIL"
if [[ $FAIL -eq 0 ]]; then echo "RESULT: PASS"; exit 0; fi
echo "RESULT: FAIL"; exit 1
