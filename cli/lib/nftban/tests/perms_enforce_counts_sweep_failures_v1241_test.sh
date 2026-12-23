#!/usr/bin/env bash
# =============================================================================
# NFTBan - permissions enforce counts every failed command in the legacy sweeps (v1.241)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="perms_enforce_counts_sweep_failures_v1241_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="BUG-PERMS-ENFORCE-SWALLOWS-MIDSTEP-FAILURES (EL9, measured): with /etc/nftban/conf.d/banner.conf 0666 + chattr +i, `nftban permissions enforce` logged 'Command failed: find', kept the mode and exited 0, because the legacy sweeps call perms_run as plain statements and only the last status reached nftban_permissions_enforce_all. Runs the REAL perms_run, perms_enforce_etc_files and nftban_permissions_enforce_all (extracted from the library) in a sandbox, with a fake find on PATH that fails chosen calls. T1 one mid-function failure: rc 1, the sweep named with '1 command(s) failed', 'completed with 1 error(s)'. T2 two failures: '2 error(s)'. T3 no failure: rc 0. T4 a failure in the last statement is counted once. T5 a sweep that returns non-zero without a perms_run failure still counts 1. T6 dry-run runs no command and returns 0. What the sweeps repair is not changed (D27)."
#
# meta:inventory.files="perms_enforce_counts_sweep_failures_v1241_test.sh,cli/lib/nftban/core/nftban_permissions.sh"
# meta:inventory.binaries="bash,awk,grep"
# meta:inventory.env_vars="PATH"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges=""
# meta:ta.id="perms_enforce_counts_sweep_failures_v1241_test"
# meta:ta.owner="health"
# meta:ta.module="permissions"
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
P="$LIBDIR/core/nftban_permissions.sh"
PASS=0; FAIL=0; ok(){ PASS=$((PASS+1)); echo "  ✓ $1"; }; no(){ FAIL=$((FAIL+1)); echo "  ✗ $1${2:+ — $2}"; }
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT

fn() { awk -v n="$1" '$0 ~ ("^" n "\\(\\) \\{") {f=1} f {print} f && /^\}/ {exit}' "$P"; }
FUNCS=""
for f in perms_say perms_err perms_run perms_enforce_etc_files nftban_permissions_enforce_all; do
    body=$(fn "$f")
    if [[ -z "$body" ]]; then no "function $f not found in nftban_permissions.sh"; else FUNCS+="$body"$'\n'; fi
done
printf '%s' "$FUNCS" > "$W/funcs.sh"

mkdir -p "$W/bin" "$W/etc/conf.d" "$W/etc/whitelist.d"
# Fake find: fails when its argument string contains FAIL_ON or FAIL_ON2 (literal), else succeeds.
cat > "$W/bin/find" <<'EOF'
#!/usr/bin/env bash
s=" $*"
for p in "${FAIL_ON:-}" "${FAIL_ON2:-}"; do
    [[ -n "$p" && "$s" == *"$p"* ]] && { echo "chmod: changing permissions: Operation not permitted" >&2; exit 1; }
done
exit 0
EOF
printf '#!/usr/bin/env bash\necho "$*" >> "%s"\n' "$W/groupadd.log" > "$W/bin/groupadd"
chmod 755 "$W/bin/find" "$W/bin/groupadd"

run() { # run <dryrun> <cache-sweep-rc>   (FAIL_ON/FAIL_ON2 from the environment)
    PATH="$W/bin:$PATH" PERMS_DRYRUN="$1" CACHE_RC="$2" PERMS_ETC="$W/etc" bash -c '
        set -Eeuo pipefail
        IFS=$'"'"'\n\t'"'"'
        perms_log_audit() { :; }; perms_warn() { :; }; getent() { return "${NO_GROUP:-0}"; }
        perms_enforce_from_fhs_spec() { return 0; }
        perms_enforce_lib_files() { return 0; }; perms_enforce_sbin() { return 0; }
        perms_enforce_var_files() { return 0; }; perms_enforce_log_files() { return 0; }
        perms_enforce_cache_files() { return "$CACHE_RC"; }
        perms_enforce_suricata_identity() { return 0; }
        source "$1"
        rc=0; nftban_permissions_enforce_all || rc=$?
        echo "RC=$rc"' _ "$W/funcs.sh" 2>&1
}

CONF_CHMOD="conf.d -type f -name *.conf ! -perm 0640 -exec chmod"
WL_CHOWN="whitelist.d -type f ! -name *.conf.lock ( ! -user root"
LOCAL_CHMOD="-name *.local ! -perm 0640 -exec chmod"

echo "=== T1. one failure in the middle of perms_enforce_etc_files ==="
o=$(FAIL_ON="$CONF_CHMOD" run 0 0)
grep -q '^RC=1$' <<<"$o" && ok "enforce returns 1" || no "enforce did not fail" "[$(tail -3 <<<"$o")]"
grep -q 'perms_enforce_etc_files: 1 command(s) failed' <<<"$o" && ok "the sweep and its count are named" || no "no per-sweep count"
grep -q 'completed with 1 error(s)' <<<"$o" && ok "total: 1 error(s)" || no "total wrong" "[$(grep completed <<<"$o")]"

echo "=== T2. two failures in the same sweep ==="
o=$(FAIL_ON="$CONF_CHMOD" FAIL_ON2="$WL_CHOWN" run 0 0)
grep -q '^RC=1$' <<<"$o" && ok "enforce returns 1" || no "enforce did not fail"
grep -q 'completed with 2 error(s)' <<<"$o" && ok "total: 2 error(s)" || no "total wrong" "[$(grep completed <<<"$o")]"

echo "=== T3. no failure ==="
o=$(run 0 0)
grep -q '^RC=0$' <<<"$o" && ok "enforce returns 0" || no "enforce failed without a failure" "[$(tail -3 <<<"$o")]"
grep -q 'completed successfully' <<<"$o" && ok "success line" || no "no success line"

echo "=== T4. a failure in the last statement is counted once ==="
o=$(FAIL_ON="$LOCAL_CHMOD" run 0 0)
grep -q '^RC=1$' <<<"$o" && grep -q 'completed with 1 error(s)' <<<"$o" && ok "rc 1, 1 error(s)" || no "last-statement failure miscounted" "[$(grep -E 'RC=|completed' <<<"$o")]"

echo "=== T5. a sweep returning non-zero without a perms_run failure ==="
o=$(run 0 3)
grep -q 'perms_enforce_cache_files: 1 command(s) failed' <<<"$o" && grep -q '^RC=1$' <<<"$o" && ok "counted as 1" || no "non-zero sweep not counted" "[$(grep -E 'RC=|cache|completed' <<<"$o")]"

echo "=== T6. dry-run runs no command ==="
o=$(FAIL_ON="$CONF_CHMOD" run 1 0)
grep -q '^RC=0$' <<<"$o" && ok "dry-run returns 0" || no "dry-run failed" "[$(tail -3 <<<"$o")]"
o=$(NO_GROUP=2 run 1 0)
[[ ! -e "$W/groupadd.log" ]] && grep -q 'DRYRUN: groupadd nftban' <<<"$o" && ok "dry-run names the missing group and does not create it" || no "dry-run called groupadd"
o=$(NO_GROUP=2 run 0 0)
[[ -e "$W/groupadd.log" ]] && ok "the real run creates the group" || no "the real run did not create the group"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
