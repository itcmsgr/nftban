#!/usr/bin/env bash
# =============================================================================
# NFTBan - SELinux: nftband_t reads Dovecot's settings (doveconf) and its own log (v1.240 mail2)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="selinux_loginmon_dovecot_config_v1240_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-06"
# meta:description="v1.240 mail2 control for BUG-LOGINMON-DOVECOT-DEDICATED-LOG-FILE-NEVER-READ under EL Enforcing. LoginMon runs doveconf inline in nftband_t; denied search on dovecot_etc_t it exited 89, nftband could not learn Dovecot's log settings and a passwd-file user's failures scored 0. This control asserts the read-only grant measured denial by denial (dovecot_etc_t dir getattr search open read, file getattr open read; dovecot_var_lib_t dir search; dovecot_var_log_t file open read watch for the dedicated-file watcher) is a POLICY STATEMENT inside an optional_policy block whose gen_require names the dovecot types, the dovecot types are NOT in the top-level gen_require, the module version moved past 1.2.8, and nothing broader is granted (no write/append/create/add_name/ioctl/lock, no dovecot_var_lib_t files, no dovecot_cert_t, no execute, no dovecot_* interface, no logfile attribute). Injection controls prove each assertion can fail. Static - reads policy source only, no SELinux operations, no privileges."
# meta:input="install/selinux/nftban.te"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,grep,sed,awk"
# meta:ta.id="selinux_loginmon_dovecot_config_v1240_test"
# meta:ta.owner="security"
# meta:ta.module="selinux-loginmon-dovecot"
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
[[ -r "$TE" ]] || { echo "cannot read $TE"; exit 1; }

# Policy statements only: comments and blank lines removed.
stmts(){ sed -e 's/#.*$//' -e '/^[[:space:]]*$/d' "$1"; }

# optional_blocks FILE: statements inside top-level optional_policy(` ... ') blocks.
optional_blocks(){ stmts "$1" | awk '/^optional_policy\(`/{inb=1; next} inb && /^'"'"'\)/{inb=0; next} inb{print}'; }

# outside_optional FILE: statements outside every optional_policy block.
outside_optional(){ stmts "$1" | awk '/^optional_policy\(`/{inb=1; next} inb && /^'"'"'\)/{inb=0; next} !inb{print}'; }

# has_allow TEXT TYPE CLASS PERM: an allow nftband_t TYPE:CLASS statement grants PERM.
has_allow(){
  grep -qE "^[[:space:]]*allow[[:space:]]+nftband_t[[:space:]]+$2:$3[[:space:]]+(\{[^}]*[[:space:]]$4[[:space:]][^}]*\}|$4)[[:space:]]*;" <<<"$1"
}

# grant_present FILE: every measured permission, inside optional_policy, types required there.
grant_present(){
  local blk; blk="$(optional_blocks "$1")"
  local p t
  for p in getattr search open read; do has_allow "$blk" dovecot_etc_t dir "$p" || return 1; done
  for p in getattr open read; do has_allow "$blk" dovecot_etc_t file "$p" || return 1; done
  has_allow "$blk" dovecot_var_lib_t dir search || return 1
  for p in open read watch; do has_allow "$blk" dovecot_var_log_t file "$p" || return 1; done
  for t in dovecot_etc_t dovecot_var_lib_t dovecot_var_log_t; do
    grep -qE "^[[:space:]]*type[[:space:]]+$t;" <<<"$blk" || return 1
  done
}

# top_level_requires_dovecot FILE: 0 when a dovecot type is required OUTSIDE optional_policy
# (the whole module would then fail to build where the dovecot policy is absent).
top_level_requires_dovecot(){
  grep -qE '^[[:space:]]*type[[:space:]]+dovecot_[a-z_]+_t;' <<<"$(outside_optional "$1")"
}

# broad_scan FILE: 0 when nothing broader than the measured grant exists.
# Read indirectly by broad_scan (key="ALLOWED_PERMS_${tc//:/_}"), which shellcheck cannot see.
# shellcheck disable=SC2034
ALLOWED_PERMS_dovecot_etc_t_dir=" getattr search open read "
# shellcheck disable=SC2034
ALLOWED_PERMS_dovecot_etc_t_file=" getattr open read "
# shellcheck disable=SC2034
ALLOWED_PERMS_dovecot_var_lib_t_dir=" search "
# shellcheck disable=SC2034
ALLOWED_PERMS_dovecot_var_log_t_file=" open read watch "
broad_scan(){
  local f=$1 hit=0 code line tc perms p key allowed
  code="$(stmts "$f")"
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    tc="$(sed -E 's/^[[:space:]]*allow[[:space:]]+nftband_t[[:space:]]+([^[:space:]]+)[[:space:]].*$/\1/' <<<"$line")"
    perms="$(sed -E 's/^[^:]*:[a-z_]+[[:space:]]+//; s/[{};]/ /g' <<<"$line")"
    key="ALLOWED_PERMS_${tc//:/_}"
    allowed="${!key:-}"
    [[ -z "$allowed" ]] && { echo "      forbidden: dovecot target/class $tc"; hit=1; continue; }
    for p in $perms; do
      [[ "$allowed" == *" $p "* ]] || { echo "      forbidden: $tc $p"; hit=1; }
    done
  done < <(grep -E '^[[:space:]]*allow[[:space:]]+nftband_t[[:space:]]+(\{[^}]*)?dovecot_' <<<"$code")
  grep -qE '^[[:space:]]*dovecot_[a-z_]+\([[:space:]]*nftband_t' <<<"$code" \
    && { echo "      forbidden: dovecot_* interface call (broader than the grant)"; hit=1; }
  grep -qE '^[[:space:]]*allow[[:space:]]+nftband_t[[:space:]]+logfile:' <<<"$code" \
    && { echo "      forbidden: logfile attribute grant"; hit=1; }
  grep -qE '^[[:space:]]*logging_(read_all_logs|manage_all_logs|rw_all_logs)\([[:space:]]*nftband_t' <<<"$code" \
    && { echo "      forbidden: all-logs interface"; hit=1; }
  grep -qE '^[[:space:]]*permissive[[:space:]]+nftband_t' <<<"$code" && { echo "      forbidden: permissive nftband_t"; hit=1; }
  return $hit
}

version_raised(){ grep -qE '^policy_module\(nftban, 1\.2\.(9|[1-9][0-9])\)' "$1"; }

# ── P1: the read-only grant is present inside optional_policy ──
grant_present "$TE" && ok "P1 dovecot_etc_t dir/file read + dovecot_var_lib_t dir search + dovecot_var_log_t file {open read watch} inside optional_policy with its gen_require" \
  || no "P1 Dovecot grant MISSING (or outside optional_policy / types not required there)"

# ── P2: dovecot types are not required at top level (portable build) ──
top_level_requires_dovecot "$TE" && no "P2 a dovecot type is required OUTSIDE optional_policy - module fails to build without dovecot policy" \
  || ok "P2 dovecot types required only inside optional_policy"

# ── P3: handle + measured denials documented; module version raised ──
grep -qE 'BUG-LOGINMON-DOVECOT-DEDICATED-LOG-FILE-NEVER-READ' "$TE" \
  && ok "P3 defect handle documented at the grant" || no "P3 handle not documented"
grep -qE 'avc denied \{ search \} +comm="doveconf" .*tcontext=dovecot_etc_t tclass=dir' "$TE" \
  && ok "P3 measured doveconf denial recorded in policy source" || no "P3 measured doveconf denial not recorded"
grep -qE 'avc denied \{ watch \} +comm="tail" .*dovecot\.log' "$TE" \
  && ok "P3 measured log watch denial recorded in policy source" || no "P3 measured log watch denial not recorded"
version_raised "$TE" && ok "P3 module version raised (>= 1.2.9)" || no "P3 module version not raised past 1.2.8"

# ── P4: not broadened ──
broad_scan "$TE" && ok "P4 no broader grant (write/append/create/add_name/ioctl/lock/execute, var_lib files, certs, dovecot_* interface, logfile, all-logs, permissive)" \
  || no "P4 broader grant present - the fix must stay read-only on the measured types"

# ── CONTROLS (throwaway copies; the shipped file is never written) ──
_g="$(mktemp -d)"; trap 'rm -rf "$_g"' EXIT

# C1: each grant line removed -> P1 fails
for pat in 'dovecot_etc_t:dir' 'dovecot_etc_t:file' 'dovecot_var_lib_t:dir' 'dovecot_var_log_t:file'; do
  grep -vE "^[[:space:]]*allow[[:space:]]+nftband_t[[:space:]]+$pat" "$TE" > "$_g/a.te"
  grant_present "$_g/a.te" && no "C1 P1 still passes with $pat REMOVED" || ok "C1 P1 correctly FAILS when $pat is removed"
done

# C1b: one measured permission dropped from a set -> P1 fails
sed -E 's/(allow nftband_t dovecot_etc_t:dir \{ getattr search) open read \};/\1 read };/' "$TE" > "$_g/a2.te"
grant_present "$_g/a2.te" && no "C1b P1 passes without dovecot_etc_t dir open" || ok "C1b P1 correctly FAILS without dovecot_etc_t dir open"

# C2: grant only in comments -> P1 not satisfied
grep -vE '^[[:space:]]*allow[[:space:]]+nftband_t[[:space:]]+dovecot_' "$TE" > "$_g/b.te"
{ cat "$_g/b.te"
  echo '# allow nftband_t dovecot_etc_t:dir { getattr search open read };'
  echo '# allow nftband_t dovecot_etc_t:file { getattr open read };'
  echo '# allow nftband_t dovecot_var_lib_t:dir search;'
  echo '# allow nftband_t dovecot_var_log_t:file { open read watch };'; } > "$_g/b2.te"
grant_present "$_g/b2.te" && no "C2 commented grant satisfies P1 (VACUOUS PASS)" || ok "C2 commented grant correctly does NOT satisfy P1"

# C3: grant moved OUT of optional_policy (top level) -> P1 fails
{ cat "$_g/b.te"
  echo 'allow nftband_t dovecot_etc_t:dir { getattr search open read };'
  echo 'allow nftband_t dovecot_etc_t:file { getattr open read };'
  echo 'allow nftband_t dovecot_var_lib_t:dir search;'
  echo 'allow nftband_t dovecot_var_log_t:file { open read watch };'; } > "$_g/c.te"
grant_present "$_g/c.te" && no "C3 top-level grant satisfies P1 (optional_policy not enforced)" || ok "C3 grant outside optional_policy correctly does NOT satisfy P1"

# C4: dovecot type added to the top-level gen_require -> P2 detects
sed -E '0,/^[[:space:]]*type init_t;/s//\ttype init_t;\n\ttype dovecot_etc_t;/' "$TE" > "$_g/d.te"
top_level_requires_dovecot "$_g/d.te" && ok "C4 P2 detects dovecot_etc_t in the top-level gen_require" || no "C4 P2 blind to top-level dovecot require"

# C5: each broadening injection is detected
for inj in 'allow nftband_t dovecot_etc_t:file { getattr open read write };' \
           'allow nftband_t dovecot_etc_t:dir { search add_name };' \
           'allow nftband_t dovecot_var_log_t:file { open read watch append };' \
           'allow nftband_t dovecot_var_log_t:file ioctl;' \
           'allow nftband_t dovecot_var_log_t:file lock;' \
           'allow nftband_t dovecot_var_log_t:dir remove_name;' \
           'allow nftband_t dovecot_var_lib_t:file read;' \
           'allow nftband_t dovecot_var_lib_t:dir { search write };' \
           'allow nftband_t dovecot_cert_t:file read;' \
           'allow nftband_t dovecot_exec_t:file { getattr execute };' \
           'dovecot_read_config(nftband_t)' 'dovecot_domtrans(nftband_t)' \
           'allow nftband_t logfile:file read;' 'logging_read_all_logs(nftband_t)' 'permissive nftband_t;'; do
  { cat "$TE"; echo "$inj"; } > "$_g/e.te"
  broad_scan "$_g/e.te" >/dev/null && no "C5 P4 blind to injected: $inj" || ok "C5 P4 detects injected: $inj"
done

# C6: a comment naming refused grants does not trip P4
{ cat "$TE"; echo '# refused: allow nftband_t dovecot_cert_t:file read; dovecot_read_config(nftband_t)'; } > "$_g/f.te"
broad_scan "$_g/f.te" >/dev/null && ok "C6 comment naming refused grants does not trip P4" || no "C6 P4 trips on a COMMENT"

# C7: version back at 1.2.8 -> P3 fails
sed -E 's/^policy_module\(nftban, [0-9.]+\)/policy_module(nftban, 1.2.8)/' "$TE" > "$_g/g.te"
version_raised "$_g/g.te" && no "C7 P3 passes at 1.2.8" || ok "C7 P3 correctly FAILS at 1.2.8"

echo
echo "=== RESULT: $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]] || exit 1
