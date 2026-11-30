#!/usr/bin/env bash
# =============================================================================
# NFTBan - SELinux: unified exporter NNP transitions (v1.239)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="selinux_exporter_nnp_transition_v1239_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="v1.239 control for BUG-SELINUX-UNIFIED-EXPORTER-NFT-NNP-TRANSITION-DENIED-EL10. nftban-unified-exporter.service keeps NoNewPrivileges=yes and runs its shell scripts in initrc_t; they exec nft (iptables_t), hostname (hostname_t) and ip (ifconfig_t). Without process2:nnp_transition from initrc_t into those domains the kernel refuses each exec (Rocky 9 Enforcing 2026-11-29: ~14,400 initrc_t->iptables_t nnp_transition denials/day). This control asserts the three grants are POLICY STATEMENTS, the targets are declared in gen_require, the module version moved, the unit keeps NoNewPrivileges=yes with no SELinuxContext override, and nothing is broadened (no nosuid_transition, no attribute or extra target from initrc_t, no typebounds, no permissive). Injection controls prove each assertion can fail. Static - reads policy and unit source only, no SELinux operations, no privileges."
# meta:input="install/selinux/nftban.te,install/systemd/nftban-unified-exporter.service"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,grep,sed"
# meta:ta.id="selinux_exporter_nnp_transition_v1239_test"
# meta:ta.owner="security"
# meta:ta.module="selinux-exporter-nnp"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="policy-gates"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
PASS=0; FAIL=0
ok(){ printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  [FAIL] %s\n' "$1"; FAIL=$((FAIL+1)); }

ROOT="$(dirname "${BASH_SOURCE[0]}")/../../../.."
TE="$ROOT/install/selinux/nftban.te"
UNIT="$ROOT/install/systemd/nftban-unified-exporter.service"
[[ -r "$TE" ]] || { echo "cannot read $TE"; exit 1; }
[[ -r "$UNIT" ]] || { echo "cannot read $UNIT"; exit 1; }

TARGETS=(iptables_t hostname_t ifconfig_t)
# Domains initrc_t may enter under NNP in this module: the daemon + the three exec targets.
ALLOWED_NNP_TARGETS=" nftband_t iptables_t hostname_t ifconfig_t "

# Policy statements only: comments and blank lines removed.
stmts(){ sed -e 's/#.*$//' -e '/^[[:space:]]*$/d' "$1"; }

# has_nnp FILE TARGET: an `allow initrc_t ...:process2 ...nnp_transition...;` statement names TARGET.
has_nnp(){
  local code; code="$(stmts "$1")"
  grep -qE "^[[:space:]]*allow[[:space:]]+initrc_t[[:space:]]+(\{[^}]*[[:space:]]$2[[:space:]][^}]*\}|$2):process2[[:space:]]+(nnp_transition|\{[^}]*nnp_transition[^}]*\})[[:space:]]*;" <<<"$code"
}

# gen_require block declares `type T;` (statement, not comment).
requires_type(){
  local code; code="$(stmts "$1")"
  grep -qE "^[[:space:]]*type[[:space:]]+$2;" <<<"$code"
}

# broad_scan FILE: 0 when nothing broader than the intended grant exists.
broad_scan(){
  local f=$1 hit=0 code line tgts t
  code="$(stmts "$f")"
  grep -qE '^[[:space:]]*allow[[:space:]]+initrc_t[[:space:]]+[^;]*:process2[[:space:]]+[^;]*nosuid_transition' <<<"$code" \
    && { echo "      forbidden: nosuid_transition from initrc_t"; hit=1; }
  grep -qE '^[[:space:]]*typebounds[[:space:]]' <<<"$code" && { echo "      forbidden: typebounds"; hit=1; }
  grep -qE '^[[:space:]]*permissive[[:space:]]+(initrc_t|iptables_t|hostname_t|ifconfig_t)' <<<"$code" \
    && { echo "      forbidden: permissive domain"; hit=1; }
  grep -qE '^[[:space:]]*(init_nnp_daemon_domain|sysnet_nnp_domtrans_ifconfig)\(initrc_t' <<<"$code" \
    && { echo "      forbidden: interface grant from initrc_t (adds nosuid_transition / domtrans)"; hit=1; }
  # Every initrc_t process2 target must be in the allowed set (catches `domain`, attributes, extra types).
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    tgts="$(sed -E 's/^[[:space:]]*allow[[:space:]]+initrc_t[[:space:]]+//; s/:process2.*$//; s/[{}]/ /g' <<<"$line")"
    for t in $tgts; do
      [[ "$ALLOWED_NNP_TARGETS" == *" $t "* ]] || { echo "      forbidden: initrc_t process2 target $t"; hit=1; }
    done
  done < <(grep -E '^[[:space:]]*allow[[:space:]]+initrc_t[[:space:]]+[^;]*:process2' <<<"$code")
  return $hit
}

# ── P1: the three NNP transitions are granted as policy statements ──
for t in "${TARGETS[@]}"; do
  has_nnp "$TE" "$t" && ok "P1 allow initrc_t $t:process2 nnp_transition present" \
    || no "P1 initrc_t -> $t nnp_transition MISSING - exporter exec of its binary is refused under Enforcing"
done

# ── P2: the targets are declared in gen_require (compile coupling is loud) ──
for t in "${TARGETS[@]}"; do
  requires_type "$TE" "$t" && ok "P2 gen_require declares type $t" || no "P2 type $t not required"
done

# ── P3: handle + measured denial documented; module version raised ──
grep -qE 'BUG-SELINUX-UNIFIED-EXPORTER-NFT-NNP-TRANSITION-DENIED-EL10' "$TE" \
  && ok "P3 defect handle documented at the grant" || no "P3 handle not documented"
grep -qE 'scontext=system_u:system_r:initrc_t:s0' "$TE" && grep -qE 'tcontext=system_u:system_r:iptables_t:s0 tclass=process2' "$TE" \
  && ok "P3 measured denial recorded in policy source" || no "P3 measured denial not recorded"
grep -qE '^policy_module\(nftban, 1\.2\.([7-9]|[1-9][0-9])\)' "$TE" \
  && ok "P3 module version raised (>= 1.2.7)" || no "P3 module version not raised"

# ── P4: the unit hardening is NOT weakened ──
grep -qxE 'NoNewPrivileges=yes' "$UNIT" && ok "P4 unit keeps NoNewPrivileges=yes" || no "P4 NoNewPrivileges=yes missing"
grep -qE '^[[:space:]]*NoNewPrivileges=(no|false|0|off)' "$UNIT" && no "P4 NoNewPrivileges disabled" || ok "P4 NoNewPrivileges not disabled"
grep -qE '^[[:space:]]*SELinuxContext=' "$UNIT" && no "P4 SELinuxContext override present" || ok "P4 no SELinuxContext override"
for k in 'ProtectSystem=strict' 'RestrictSUIDSGID=true' 'CapabilityBoundingSet=CAP_NET_ADMIN'; do
  grep -qxF "$k" "$UNIT" && ok "P4 unit keeps $k" || no "P4 $k missing"
done

# ── P5: not broadened ──
broad_scan "$TE" && ok "P5 no broader grant (nosuid_transition, extra target/attribute, typebounds, permissive)" \
  || no "P5 broader grant present - the fix must stay initrc_t -> {iptables_t hostname_t ifconfig_t} nnp_transition"

# ── CONTROLS (throwaway copies; the shipped files are never written) ──
_g="$(mktemp -d)"; trap 'rm -rf "$_g"' EXIT

# C1: grant removed -> P1 fails for every target
grep -vE '^[[:space:]]*allow[[:space:]]+initrc_t[[:space:]]+\{[^}]*iptables_t' "$TE" > "$_g/a.te"
for t in "${TARGETS[@]}"; do
  has_nnp "$_g/a.te" "$t" && no "C1 P1 still passes for $t with the grant REMOVED" || ok "C1 P1 correctly FAILS for $t when removed"
done

# C2: grant only in a comment -> P1 must not be satisfied
{ cat "$_g/a.te"; echo '# allow initrc_t { iptables_t hostname_t ifconfig_t }:process2 nnp_transition;'; } > "$_g/b.te"
has_nnp "$_g/b.te" iptables_t && no "C2 commented grant satisfies P1 (VACUOUS PASS)" || ok "C2 commented grant correctly does NOT satisfy P1"

# C3: the separate-line spelling also satisfies P1 (parser is not brace-only)
{ cat "$_g/a.te"; echo 'allow initrc_t iptables_t:process2 nnp_transition;'; } > "$_g/c.te"
has_nnp "$_g/c.te" iptables_t && ok "C3 single-target statement accepted" || no "C3 single-target statement rejected"

# C4: a type requirement only in a comment does not satisfy P2
sed -E 's/^([[:space:]]*)type hostname_t;/\1# type hostname_t;/' "$TE" > "$_g/d.te"
requires_type "$_g/d.te" hostname_t && no "C4 commented require satisfies P2" || ok "C4 commented require correctly does NOT satisfy P2"

# C5: each broadening injection is detected
for inj in 'allow initrc_t domain:process2 nnp_transition;' \
           'allow initrc_t { iptables_t hostname_t ifconfig_t }:process2 { nnp_transition nosuid_transition };' \
           'allow initrc_t unconfined_service_t:process2 nnp_transition;' \
           'typebounds initrc_t iptables_t;' 'permissive iptables_t;' \
           'sysnet_nnp_domtrans_ifconfig(initrc_t)' 'init_nnp_daemon_domain(initrc_t)'; do
  { cat "$TE"; echo "$inj"; } > "$_g/e.te"
  broad_scan "$_g/e.te" >/dev/null && no "C5 P5 blind to injected: $inj" || ok "C5 P5 detects injected: $inj"
done

# C6: a comment naming refused grants does not trip P5
{ cat "$TE"; echo '# refused: allow initrc_t domain:process2 { nnp_transition nosuid_transition }; typebounds initrc_t iptables_t;'; } > "$_g/f.te"
broad_scan "$_g/f.te" >/dev/null && ok "C6 comment naming refused grants does not trip P5" || no "C6 P5 trips on a COMMENT"

# C7: a weakened unit is detected
sed -E 's/^NoNewPrivileges=yes$/NoNewPrivileges=no/' "$UNIT" > "$_g/u.service"
grep -qxE 'NoNewPrivileges=yes' "$_g/u.service" && no "C7 P4 blind to NoNewPrivileges=no" || ok "C7 P4 detects NoNewPrivileges=no"

echo
echo "=== RESULT: $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]] || exit 1
