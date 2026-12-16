#!/usr/bin/env bash
# =============================================================================
# NFTBan - a rebuild started by a unit (nftband_t) reaches a true verdict (v1.241 row 1281)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="rebuild_unit_domain_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-16"
# meta:description="Row 1281 (v1.241). A unit that runs /usr/sbin/nftban runs it in nftband_t (Rocky 9 Enforcing, ps label of the rebuild started by nftban-rebuild-recovery.service). Two denials there turned a good rebuild into REGRESSION + rollback: (a) mktemp of the post-validation evidence in /tmp (tmp_t create denied) -> empty evidence -> VALIDATOR_SCHEMA_UNUSABLE; (b) systemctl is-active nftband.service (systemd_unit_file_t service status denied) -> 'daemon down'. S1 the evidence file is created in the runtime dir (NFTBAN_RUN_DIR, /run/nftban, nftban_var_run_t) before TMPDIR; F1 functional: with an unwritable TMPDIR the same expression still yields a writable file in the runtime dir; P1 nftban.te grants nftband_t unit STATUS and unit-dir search; P2 nftban.te grants nftband_t no unit start/stop/reload/manage. Hermetic: static reads + a sandbox dir, no SELinux, no systemd."
# meta:inventory.files="cli/lib/nftban/cli/cmd_firewall.sh,install/selinux/nftban.te"
# meta:inventory.binaries="bash,mktemp,grep"
# meta:inventory.env_vars="NFTBAN_RUN_DIR,TMPDIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="rebuild_unit_domain_v1241_test"
# meta:ta.owner="firewall"
# meta:ta.module="rebuild"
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
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
CMD="$ROOT/cli/lib/nftban/cli/cmd_firewall.sh"
TE="$ROOT/install/selinux/nftban.te"
FAILS=0
ok()  { printf '  [PASS] %s\n' "$1"; }
bad() { printf '  [FAIL] %s\n' "$1"; FAILS=$((FAILS+1)); }
echo "=== rebuild in nftband_t: evidence file + unit status (row 1281) ==="

# S1: the assignment of _post_vjson (it may span a continuation line)
assign="$(awk '/local _post_vjson; _post_vjson=/{f=1} f{print} f&&!/\\$/{exit}' "$CMD")"
# offsets by string ops (no pipe): the prefix before the first match; no match -> unset
run_pos=""; tmp_pos=""
pre="${assign%%NFTBAN_RUN_DIR:-/run/nftban\}/nftban-postval*}"; [[ "$pre" != "$assign" ]] && run_pos=${#pre}
pre="${assign%%TMPDIR:-/tmp\}/nftban-postval*}"; [[ "$pre" != "$assign" ]] && tmp_pos=${#pre}
if [[ -n "$run_pos" && ( -z "$tmp_pos" || "$run_pos" -lt "$tmp_pos" ) ]]; then
    ok "S1 post-validation evidence is created in the runtime dir before TMPDIR"
else bad "S1 evidence file not in the runtime dir first: $assign"; fi

# F1: evaluate the same expression with an unwritable TMPDIR
SB=$(mktemp -d) || exit 1; trap 'chmod -R u+w "$SB" 2>/dev/null; rm -rf "$SB"' EXIT
mkdir -p "$SB/run" "$SB/tmp"; chmod 0555 "$SB/tmp"
expr="${assign#*_post_vjson=}"
got="$(NFTBAN_RUN_DIR="$SB/run" TMPDIR="$SB/tmp" bash -c "x=$expr; printf '%s' \"\$x\"" 2>/dev/null)"
if [[ -n "$got" && "$got" == "$SB/run/"* && -w "$got" ]]; then
    ok "F1 TMPDIR unwritable -> evidence file in the runtime dir ($got)"
else bad "F1 got='$got'"; fi

# P1/P2: policy (comments stripped)
code="$(sed 's/#.*//' "$TE")"
grep -qE '^\s*systemd_status_all_unit_files\(nftband_t\)' <<<"$code" && grep -qE '^\s*systemd_search_unit_dirs\(nftband_t\)' <<<"$code" \
    && ok "P1 nftband_t: unit status + unit-dir search granted" || bad "P1 status/search grant missing"
if grep -qE 'systemd_(start|stop|reload|manage|exec|config)[a-z_]*\(nftband_t\)|nftband_t +systemd_unit_file_(t|type):service +\{?[^;]*(start|stop|reload|enable|disable)' <<<"$code"; then
    bad "P2 nftband_t has a unit start/stop/reload/manage grant"
else ok "P2 nftband_t: no unit start/stop/reload/manage grant"; fi

echo "=== rebuild_unit_domain: FAILS=$FAILS ==="
[[ $FAILS -eq 0 ]]
