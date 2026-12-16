#!/usr/bin/env bash
# =============================================================================
# NFTBan - a rebuild started by a unit (nftband_t) reaches a true verdict (v1.241 row 1281)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="rebuild_unit_domain_v1241_test"
# meta:type="test"
# meta:version="1.2.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-16"
# meta:description="Row 1281 (v1.241). A unit that runs /usr/sbin/nftban runs it in nftband_t (Rocky 9 Enforcing, ps label of the rebuild started by nftban-rebuild-recovery.service). Two denials there turned a good rebuild into REGRESSION + rollback: (a) mktemp of the post-validation evidence in /tmp (tmp_t create denied) -> empty evidence -> VALIDATOR_SCHEMA_UNUSABLE; (b) systemctl is-active nftband.service (systemd_unit_file_t service status denied) -> 'daemon down'. S1 the evidence file is created in the runtime dir (NFTBAN_RUN_DIR, /run/nftban, nftban_var_run_t) before TMPDIR; F1 functional: with an unwritable TMPDIR the same expression still yields a writable file in the runtime dir; P1 nftban.te grants nftband_t unit STATUS and unit-dir search; P2 nftban.te grants nftband_t no unit start/stop/reload/manage; D1 (EL10: nft runs in iptables_t, which may not use NFTBan files even through an inherited descriptor) _rebuild_snapshot_full, _fw_atomic_load and _rebuild_rollback give nft no file operand and no file as stdout; D2 the after-rebuild set dump is written from a pipe; F2 _fw_nft_stdin: unreadable or empty file -> non-zero and nft never runs, a 400000-line file reaches nft byte-identical, nft failure returned (stub nft, reserved documentation IPs, no firewall change). Hermetic: static reads + a sandbox dir, no SELinux, no systemd."
# meta:inventory.files="cli/lib/nftban/cli/cmd_firewall.sh,install/selinux/nftban.te"
# meta:inventory.binaries="bash,mktemp,grep,awk,sed,cat,cmp,wc"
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

# D1/D2 (EL10 Enforcing): nft started from a unit runs in iptables_t and may not open, read or write
# NFTBan files, even through a descriptor the shell opened. It may only use pipes.
fbody() { awk -v f="$1" '$0 ~ "^"f"\\(\\) *\\{" {p=1} p { l=$0; sub(/^[[:space:]]*#.*/, "", l); print l } p && /^}/ {exit}' "$CMD"; }
d1bad=""
for fn in _rebuild_snapshot_full _fw_atomic_load _rebuild_rollback; do
    body="$(fbody "$fn")"
    [[ -n "$body" ]] || { d1bad+=" $fn:missing"; continue; }
    # a file operand after -f (anything but '-'), or nft stdout redirected straight into a file
    if grep -qE '(^|[^|] *)\bnft(ban_nft_write)?\b[^|#]*-f +[^- ]' <<<"$body"; then d1bad+=" $fn:-f-file"; fi
    if grep -qE '\bnft\b [^|#]*list [^|#]*> *"' <<<"$body"; then d1bad+=" $fn:redirect"; fi
done
[[ -z "$d1bad" ]] && ok "D1 snapshot, atomic load and rollback: nft reads and writes pipes only" || bad "D1 file I/O by nft:$d1bad"
after="$(grep -m1 -F 'sets/${_set}.after.nft' "$CMD")"
[[ "$after" == *'2>/dev/null | cat > "$snapshot_dir/sets/${_set}.after.nft"'* ]] \
    && ok "D2 after-rebuild set dump is written by the shell from a pipe" || bad "D2 after-sets: $after"

# F2: _fw_nft_stdin (the only feeder of nft -f -): a failed or empty read never runs nft; a large
# file reaches nft byte-identical; nft's failure is returned. Stub nft records what it received.
fn="$(fbody _fw_nft_stdin)"
[[ "$fn" == "_fw_nft_stdin() {"* ]] && ok "F2 _fw_nft_stdin present" || bad "F2 _fw_nft_stdin() not found in cmd_firewall.sh"
F2="$SB/f2"; mkdir -p "$F2"
nftstub() { printf 'called\n' >> "$F2/calls"; cat > "$F2/got"; return "${STUB_RC:-0}"; }
run_feed() { ( eval "$fn"; _fw_nft_stdin "$1" nftstub -f - ) 2>/dev/null; }
: > "$F2/calls"; run_feed "$F2/absent.nft"; rc=$?
[[ $rc -ne 0 && ! -s "$F2/calls" ]] && ok "F2a unreadable file: rc=$rc, nft not run" || bad "F2a rc=$rc calls=$(wc -l < "$F2/calls")"
: > "$F2/empty.nft"; : > "$F2/calls"; run_feed "$F2/empty.nft"; rc=$?
[[ $rc -ne 0 && ! -s "$F2/calls" ]] && ok "F2b empty file: rc=$rc, nft not run" || bad "F2b rc=$rc"
awk 'BEGIN{for(i=0;i<400000;i++) printf "add element ip nftban blacklist_ipv4 { 192.0.2.%d }\n", i%256; printf "\n\n"}' > "$F2/big.nft"
: > "$F2/calls"; run_feed "$F2/big.nft"; rc=$?
if [[ $rc -eq 0 ]] && cmp -s "$F2/big.nft" "$F2/got"; then ok "F2c $(wc -c < "$F2/big.nft")-byte file (400000 lines, trailing blank lines) reaches nft byte-identical"
else bad "F2c rc=$rc sizes $(wc -c < "$F2/big.nft")/$(wc -c < "$F2/got" 2>/dev/null)"; fi
STUB_RC=1 run_feed "$F2/big.nft"; rc=$?
[[ $rc -eq 1 ]] && ok "F2d nft failure is returned (rc=1)" || bad "F2d rc=$rc"

echo "=== rebuild_unit_domain: FAILS=$FAILS ==="
[[ $FAILS -eq 0 ]]
