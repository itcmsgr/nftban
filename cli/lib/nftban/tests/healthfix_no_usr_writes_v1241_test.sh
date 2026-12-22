#!/usr/bin/env bash
# =============================================================================
# NFTBan - health fix never writes under /usr (v1.241, owner D4 + D24)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="healthfix_no_usr_writes_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="Owner D4 + D24 (2026-12-22): health fix stops repairing package files under /usr (DEB polkit rules in /usr/share/polkit-1/rules.d, /usr/sbin + /usr/sbin/nftban*, /usr/lib/nftban, /usr/share/nftban, chmod +x of scripts and doc generators, the timer-unit copy into /usr/lib/systemd/system). Each drift is reported as 'package file modified: <path> — run: apt install --reinstall nftban-core' (DEB) or 'dnf reinstall nftban-core' (RPM). Fixture trees only, as an unprivileged user. H1 _nftban_hf_usr_check: drift lines, the RPM and DEB commands, the 20-line cap, rc 1, tree unchanged. H2 nftban_health_fix_polkit on a /usr-class rules dir: missing / wrong mode / obsolete reported, nothing copied, chmodded or removed (the /usr prefix test is pointed at the fixture root; the real prefix is proven on the VM). H3 doc generators not executable: reported, mode unchanged. H4 static: no write command or cp/chmod hint into /usr in the health code; health fix calls the enforcement module with --no-usr. H5 nftban_permissions_enforce_all --no-usr (PERMS_DRYRUN, 2-entry spec): /usr spec dir and the lib/sbin sweeps skipped, a non-/usr dir still enforced; without the argument (nftban permissions enforce) unchanged. H6 nftban_health_fix_directories: a missing /usr spec dir is reported, not created."
#
# meta:inventory.files="healthfix_no_usr_writes_v1241_test.sh,cli/lib/nftban/core/nftban_health_fixes.sh,cli/lib/nftban/core/nftban_health_checks_services.sh,cli/lib/nftban/core/nftban_health_checks_config.sh,cli/lib/nftban/core/nftban_health_checks_integrations.sh,cli/lib/nftban/core/nftban_permissions.sh"
# meta:inventory.binaries="bash,awk,grep,find,stat,sha256sum,sed"
# meta:inventory.env_vars="NFTBAN_LIB_DIR,NFTBAN_SBIN_DIR,NFTBAN_SHARE_DIR,NFTBAN_DPKG_INFO_DIR,NFTBAN_POLKIT_RULES_DIR,NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="healthfix_no_usr_writes_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="health"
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
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HF="$LIBDIR/core/nftban_health_fixes.sh"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
snap() { (cd "$1" && find . -printf '%p %m %U:%G\n' | sort; find . -type f -exec sha256sum {} + | sort); }
hf() { # hf <code> : run code with the health-fix library loaded
    bash -c 'source "$1" >/dev/null 2>&1 || exit 97; set +e; '"$1" _ "$HF"
}

echo "=== H1. /usr drift is detected and reported, never written ==="
U="$W/u"; mkdir -p "$U/sbin" "$U/lib/bin" "$U/lib/sbin" "$U/lib/sub" "$U/share" "$W/dpkg-none" "$W/dpkg-deb"
touch "$W/dpkg-deb/nftban-core.list"
printf '#!/bin/sh\n' > "$U/sbin/nftban"; chmod 0755 "$U/sbin/nftban"
printf 'x\n' > "$U/lib/sub/a.sh"; chmod 0644 "$U/lib/sub/a.sh"
printf 'x\n' > "$U/lib/bin/nftband"; chmod 0755 "$U/lib/bin/nftband"
printf 'x\n' > "$U/share/f"; chmod 0666 "$U/share/f"
before=$(snap "$U")
o=$(NFTBAN_LIB_DIR="$U/lib" NFTBAN_SBIN_DIR="$U/sbin" NFTBAN_SHARE_DIR="$U/share" NFTBAN_DPKG_INFO_DIR="$W/dpkg-none" \
    hf '_nftban_hf_usr_check; echo "RC=$?"' 2>&1)
[[ "$(snap "$U")" == "$before" ]] && ok "nothing under the fixture /usr changed" || no "the fixture /usr was written"
grep -q '^RC=1$' <<<"$o" && ok "rc 1 when a package file drifted" || no "rc not 1" "[$(tail -2 <<<"$o")]"
grep -qF "package file modified: $U/sbin/nftban — run: dnf reinstall nftban-core" <<<"$o" \
    && ok "RPM: /usr/sbin/nftban reported with dnf reinstall" || no "sbin/nftban line missing" "[$o]"
grep -qF "package file modified: $U/lib/sub/a.sh — run: dnf reinstall nftban-core" <<<"$o" \
    && ok "a non-executable script is reported" || no "a.sh line missing"
grep -qF "package file modified: $U/share/f — run: dnf reinstall nftban-core" <<<"$o" \
    && ok "a group/other-writable /usr/share/nftban file is reported" || no "share/f line missing"
grep -qF "expected root:nftban 750" <<<"$o" && ok "nftband expected root:nftban 750 (the fhs-spec, not 755)" || no "nftband expectation wrong"
o=$(NFTBAN_LIB_DIR="$U/lib" NFTBAN_SBIN_DIR="$U/sbin" NFTBAN_SHARE_DIR="$U/share" NFTBAN_DPKG_INFO_DIR="$W/dpkg-deb" \
    hf '_nftban_hf_usr_check' 2>&1)
grep -qF "package file modified: $U/sbin/nftban — run: apt install --reinstall nftban-core" <<<"$o" \
    && ok "DEB: apt install --reinstall nftban-core" || no "DEB command wrong" "[$o]"
for i in $(seq 1 25); do printf 'x\n' > "$U/lib/sub/m$i.sh"; done
o=$(NFTBAN_LIB_DIR="$U/lib" NFTBAN_SBIN_DIR="$U/sbin" NFTBAN_SHARE_DIR="$U/share" NFTBAN_DPKG_INFO_DIR="$W/dpkg-none" \
    hf '_nftban_hf_usr_check' 2>&1)
n=$(grep -c 'package file modified:' <<<"$o")
[[ $n -eq 20 ]] && grep -q '… and [0-9]* more package file(s) modified' <<<"$o" \
    && ok "at most 20 path lines, then a count" || no "cap wrong ($n lines)"

echo "=== H2. DEB polkit rules (/usr/share/polkit-1/rules.d): reported, never copied/chmodded/removed ==="
P="$W/usr/share/polkit-1/rules.d"; S="$W/lib/packaging/polkit-1/rules.d"; mkdir -p "$P" "$S" "$W/bin"
printf 'r\n' > "$S/10-nftban-systemd.rules"; printf 'r\n' > "$S/20-nftban-auditor.rules"
printf 'r\n' > "$P/20-nftban-auditor.rules"; chmod 0600 "$P/20-nftban-auditor.rules"
printf 'old\n' > "$P/50-nftban-auth.rules"
printf '#!/bin/sh\nexit 0\n' > "$W/bin/pkaction"; printf '#!/bin/sh\nexit 0\n' > "$W/bin/systemctl"; chmod 755 "$W/bin/"*
before=$(snap "$P")
fn=$(awk '/^nftban_health_fix_polkit\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$HF")
[[ -n "$fn" ]] || no "nftban_health_fix_polkit not found"
# The /usr test is pointed at the fixture root (an unprivileged test cannot create /usr).
fn="${fn//\"\$polkit_rules_dir\" == \/usr\/\*/\"\$polkit_rules_dir\" == $W/usr/*}"
printf '%s\n' "$fn" > "$W/polkit_fn.sh"
o=$(PATH="$W/bin:$PATH" NFTBAN_POLKIT_RULES_DIR="$P" NFTBAN_LIB_DIR="$W/lib" NFTBAN_DPKG_INFO_DIR="$W/dpkg-deb" \
    hf 'source "'"$W/polkit_fn.sh"'"; nftban_health_fix_polkit; echo "RC=$?"' 2>&1)
[[ "$(snap "$P")" == "$before" ]] && ok "the rules dir is unchanged (no copy, chmod or remove)" || no "the rules dir was written" "[$(ls -l "$P")]"
grep -qF "package file modified: $P/10-nftban-systemd.rules — run: apt install --reinstall nftban-core" <<<"$o" \
    && ok "missing rule reported with apt install --reinstall" || no "missing rule not reported" "[$o]"
grep -qF "package file modified: $P/20-nftban-auditor.rules — run: apt install --reinstall nftban-core" <<<"$o" \
    && grep -q 'mode 600, expected 644' <<<"$o" && ok "wrong mode reported" || no "mode drift not reported"
grep -qF "obsolete polkit rule (not shipped by nftban-core): $P/50-nftban-auth.rules" <<<"$o" \
    && ok "obsolete rule reported, left in place" || no "obsolete rule not reported"
grep -q '^RC=1$' <<<"$o" && ok "rc 1 (drift reported, not fixed)" || no "rc wrong" "[$(tail -1 <<<"$o")]"
grep -q 'Restarted polkit' <<<"$o" && no "polkit restarted for a report-only pass" || ok "polkit not restarted"

echo "=== H3. doc generators: reported, never chmodded ==="
L="$W/glib"; mkdir -p "$L/scripts" "$W/etc"
for g in generate-help.sh generate-wiki-operator.sh generate-wiki-auditor.sh; do printf '#!/bin/sh\n' > "$L/scripts/$g"; chmod 0644 "$L/scripts/$g"; done
printf '_metadata:\n  version: 1\n' > "$W/etc/commands.registry.yml"; chmod 0644 "$W/etc/commands.registry.yml"
before=$(snap "$L")
o=$(NFTBAN_LIB_DIR="$L" NFTBAN_CONFIG_DIR="$W/etc" NFTBAN_DPKG_INFO_DIR="$W/dpkg-none" hf 'nftban_health_fix_registry; echo "RC=$?"' 2>&1)
[[ "$(snap "$L")" == "$before" ]] && ok "generator modes unchanged" || no "a generator was chmodded"
grep -qF "package file modified: $L/scripts/generate-help.sh — run: dnf reinstall nftban-core" <<<"$o" \
    && ok "a non-executable generator is reported" || no "generator not reported" "[$o]"

echo "=== H4. static: no write command in the health code targets /usr or the lib dir ==="
HC=("$HF" "$LIBDIR/core/nftban_health_checks_services.sh" "$LIBDIR/core/nftban_health_checks_config.sh" "$LIBDIR/core/nftban_health_checks_integrations.sh")
hits=$(grep -nE '^[[:space:]]*(if[[:space:]]+!?[[:space:]]*)?(chmod|chown|chgrp|cp|install|rm|mv|ln|touch|setfacl|setcap)[[:space:]][^#]*(/usr/|NFTBAN_LIB_DIR|NFTBAN_SBIN_DIR|NFTBAN_SHARE_DIR|nftban_bin|"\$gen"|nftban_completion)' \
    "${HC[@]}" 2>/dev/null)
hits+=$(grep -nE 'find[[:space:]][^#]*(/usr/|NFTBAN_LIB_DIR)[^#]*-exec[[:space:]]+(chmod|chown)' "${HC[@]}" 2>/dev/null)
[[ -z "$hits" ]] && ok "no /usr write command in health fix / health checks" || no "write command into /usr" "[$hits]"
hits=$(grep -nE '"FIX: (sudo )?(cp|chmod)[^"]*/usr/' "${HC[@]}" 2>/dev/null)
[[ -z "$hits" ]] && ok "no cp/chmod-into-/usr hint left in the health checks" || no "a /usr cp/chmod hint is left" "[$hits]"
grep -q 'nftban_permissions_enforce_all --no-usr' "$HF" && ok "health fix calls the enforcement module with --no-usr" || no "health fix calls enforce_all without --no-usr"

echo "=== H5. nftban_permissions_enforce_all --no-usr: /usr skipped; without it (permissions enforce) unchanged ==="
E="$W/etree"; mkdir -p "$E/d"; chmod 0777 "$E/d"
pe() { # pe <args> : the real module, PERMS_DRYRUN=1 (prints, writes nothing), a 2-entry spec, legacy steps stubbed
    # NFTBAN_LIB_DIR: the module sources its FHS spec from there; unset, it reads the INSTALLED
    # /usr/lib/nftban, which a CI runner does not have (the module then refuses to load).
    NFTBAN_LIB_DIR="$LIBDIR" bash -c 'source "$1/core/nftban_permissions.sh" >/dev/null 2>&1 || exit 97; set +e
        NFTBAN_FHS_DIRECTORIES=(); NFTBAN_FHS_DIRECTORIES["/usr/share/nftban-f2a3c-absent"]="0755|root|root|t"
        NFTBAN_FHS_DIRECTORIES["$2/d"]="0750|'"$(id -un)"'|'"$(id -gn)"'|t"
        for f in etc_files var_files log_files cache_files suricata_identity; do eval "perms_enforce_$f() { :; }"; done
        perms_enforce_lib_files() { echo CALLED_LIB_FILES; }; perms_enforce_sbin() { echo CALLED_SBIN; }
        PERMS_DRYRUN=1 nftban_permissions_enforce_all $3' _ "$LIBDIR" "$E" "${1:-}" 2>&1
}
o=$(pe --no-usr)
grep -qF 'Starting permission enforcement (dry-run: 1)' <<<"$o" && ok "the permissions module loaded and ran in dry-run" || no "the permissions module did not run" "[$o]"
grep -q '/usr/share/nftban-f2a3c-absent' <<<"$o" && no "--no-usr still acts on a /usr spec dir" "[$o]" || ok "--no-usr: the /usr spec dir is skipped"
grep -qE "Would fix directory: $E/d \(DRYRUN: .* 777 → .* 750\)" <<<"$o" && ok "--no-usr: a non-/usr spec dir is still enforced" || no "non-/usr dir not enforced" "[$o]"
grep -qE 'CALLED_LIB_FILES|CALLED_SBIN' <<<"$o" && no "--no-usr ran the /usr lib/sbin sweeps" || ok "--no-usr: perms_enforce_lib_files / perms_enforce_sbin not run"
o=$(pe)
grep -qF 'Would fix directory: /usr/share/nftban-f2a3c-absent (DRYRUN: create ' <<<"$o" && grep -q CALLED_LIB_FILES <<<"$o" && grep -q CALLED_SBIN <<<"$o" \
    && ok "no argument (nftban permissions enforce): /usr dirs + lib/sbin sweeps as before" || no "default enforce changed" "[$o]"
[[ "$(stat -c %a "$E/d")" == "777" ]] && ok "dry-run wrote nothing" || no "dry-run wrote"

echo "=== H6. a missing /usr spec directory: reported, never created ==="
o=$(NFTBAN_DPKG_INFO_DIR="$W/dpkg-none" hf 'source "$(dirname "'"$HF"'")/nftban_fhs_spec.sh" >/dev/null 2>&1
    NFTBAN_FHS_DIRECTORIES=(); NFTBAN_FHS_DIRECTORIES["/usr/share/nftban-f2a3c-absent"]="0755|root|root|t"
    nftban_health_fix_directories' 2>&1)
grep -qF "package file modified: /usr/share/nftban-f2a3c-absent — run: dnf reinstall nftban-core" <<<"$o" \
    && ok "missing /usr dir reported with the reinstall command" || no "missing /usr dir not reported" "[$o]"
[[ ! -e /usr/share/nftban-f2a3c-absent ]] && ok "not created" || no "created under /usr"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
