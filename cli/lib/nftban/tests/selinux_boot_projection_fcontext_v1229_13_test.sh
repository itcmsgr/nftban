#!/usr/bin/env bash
# =============================================================================
# NFTBan - Lane 3D.5A: the boot projection must carry an nftables-readable label
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="selinux_boot_projection_fcontext_v1229_13_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-09-06"
# meta:description="v1.229.13 Lane 3D.5A. After Lane 3D.4 moved boot authority to the generated projection, that file became the SECOND artifact the distro nftables.service (iptables_t) must read. Without an fcontext rule it falls to the /etc/nftban(/.*)? catch-all (nftban_conf_t), publication verification fails, render-boot exits 1, bootProjectionReady stays false and the include transition is refused — measured on an EL host. Asserts the rule exists, resolves to nftban_nftables_conf_t, is NARROW (names the file, not the directory), and that the policy actually grants iptables_t read on that type."
# meta:input="install/selinux/nftban.fc, install/selinux/nftban.te"
# meta:output="PASS/FAIL per assertion; exit 1 on any failure"
# meta:depends="bash,grep"
# meta:inventory.files="install/selinux/nftban.fc,install/selinux/nftban.te"
# meta:inventory.privileges="none"
# meta:ta.id="selinux_boot_projection_fcontext_v1229_13_test"
# meta:ta.owner="firewall"
# meta:ta.module="selinux-policy"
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
FC="$ROOT/install/selinux/nftban.fc"
TE="$ROOT/install/selinux/nftban.te"
pass=0; fail=0
ok(){ pass=$((pass+1)); printf '  PASS  %s\n' "$1"; }
no(){ fail=$((fail+1)); printf '  FAIL  %s\n' "$1"; }

# Strip comments: a documented path is not a policy rule.
rules(){ grep -vE '^\s*#' "$FC"; }

if rules | grep -qE '^/etc/nftban/generated/nftban-boot\\\.nft\s'; then
    ok "an fcontext rule exists for the generated boot projection"
else
    no "NO fcontext rule for /etc/nftban/generated/nftban-boot.nft — the FPA include transition is UNREACHABLE on EL"
fi

if rules | grep -E '^/etc/nftban/generated/nftban-boot\\\.nft\s' | grep -q 'nftban_nftables_conf_t'; then
    ok "it resolves to nftban_nftables_conf_t (readable by the distro nftables.service)"
else
    no "the rule does not resolve to nftban_nftables_conf_t"
fi

# NARROWNESS: the directory must NOT be blanket-relabelled — type separation.
if rules | grep -E '^/etc/nftban/generated\(' | grep -q 'nftban_nftables_conf_t'; then
    no "the whole generated/ directory is labelled nftban_nftables_conf_t — too broad; \
only the boot projection is consumed by iptables_t"
else
    ok "narrow: only the boot projection file carries the nftables-readable type"
fi

# The type is only useful if the policy grants the consumer read on it.
if grep -vE '^\s*#' "$TE" | grep -qE 'allow\s+iptables_t\s+nftban_nftables_conf_t:file.*read'; then
    ok "policy grants iptables_t read on nftban_nftables_conf_t"
else
    no "no allow rule grants iptables_t read on nftban_nftables_conf_t — the label alone would not help"
fi

# Row 1307 (v1.241): the publisher in nftband_t must be able to restorecon its
# temp (nftban_conf_t) to nftban_nftables_conf_t — and nothing broader.
te_code="$(grep -vE '^\s*#' "$TE")"
if grep -qE '^\s*allow\s+nftband_t\s+nftban_conf_t:file\s+relabelfrom\s*;' <<<"$te_code" \
   && grep -qE '^\s*allow\s+nftband_t\s+nftban_nftables_conf_t:file\s+relabelto\s*;' <<<"$te_code" \
   && grep -qE '^\s*seutil_read_file_contexts\(nftband_t\)' <<<"$te_code" \
   && grep -qE '^\s*seutil_exec_setfiles\(nftband_t\)\s*$' <<<"$te_code"; then
    ok "row 1307: nftband_t may relabel nftban_conf_t -> nftban_nftables_conf_t (files), read file_contexts, and exec restorecon"
else
    no "row 1307: nftband_t relabel/file_contexts grant missing — restorecon in the unit domain leaves nftban_conf_t"
fi
if [[ "$(grep -cE 'nftband_t.*relabel' <<<"$te_code")" -ne 2 ]] \
   || grep -qE 'nftband_t[^;]*:(dir|lnk_file|sock_file)[^;]*relabel' <<<"$te_code" \
   || grep -qE 'seutil_(domtrans|run)_setfiles\(nftband_t' <<<"$te_code"; then
    no "row 1307: nftband_t relabel grant is broader than the two file rules (or transitions to setfiles_t)"
else
    ok "row 1307: nftband_t relabel grant is exactly the two file rules, no setfiles_t transition"
fi

# Row 1308 (v1.241): systemd (init_t) must be able to add the PathChanged watch on the
# recovery marker: exactly file read on nftban_var_lib_t, nothing broader.
if grep -qE '^\s*allow\s+init_t\s+nftban_var_lib_t:file\s+read\s*;' <<<"$te_code" \
   && [[ "$(grep -cE '^\s*allow\s+init_t\s+nftban_var_lib_t:' <<<"$te_code")" -eq 1 ]]; then
    ok "row 1308: init_t has exactly file read on nftban_var_lib_t (PathChanged watch on the marker)"
else
    no "row 1308: init_t grant on nftban_var_lib_t missing or broader than file read"
fi

# Row 1310 (v1.241): nft in nftband_t must be able to autoload nft expression modules
# (the recovery rebuild after an E1 boot), through the refpolicy interface.
if grep -qE '^\s*kernel_request_load_module\(nftband_t\)\s*$' <<<"$te_code"; then
    ok "row 1310: nftband_t may request kernel module loads (nft expression autoload)"
else
    no "row 1310: kernel_request_load_module(nftband_t) missing — the recovery rebuild after E1 cannot load the full ruleset"
fi

# ⛔ NON-VACUITY: the assertions above must be capable of failing. Prove the
# matcher does not simply match anything.
if rules | grep -qE '^/etc/nftban/generated/NOT-A-REAL-FILE\\\.nft\s'; then
    no "NEGATIVE CONTROL FAILED — the matcher matches a path that is not in the policy"
else
    ok "NEGATIVE CONTROL: a non-existent path is NOT matched (assertions are real)"
fi

printf '\n  passed=%d failed=%d\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
