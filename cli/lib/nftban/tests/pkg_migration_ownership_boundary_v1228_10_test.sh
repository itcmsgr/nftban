#!/usr/bin/env bash
# =============================================================================
# NFTBan - package migration ownership boundary (v1.228.10)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="pkg_migration_ownership_boundary_v1228_10_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-08-09"
# meta:description="Behavioural proof for OPEN_PACKAGE_MIGRATION_RECURSIVE_OWNERSHIP_BOUNDARY. Extracts the REAL _nftban_migrate_reports_to_log() from packaging/deb/postinst and runs it against a sandbox with a recording chown and a runuser stand-in, so the assertion is WHICH PATHS the privileged maintainer script claims ownership of. Proves INV-PKG-OWN-01..06: only artifacts the migration created or moved are chowned; a foreign file already in the destination keeps its ownership; a symlink is never a chown target; a host without the legacy source performs no ownership mutation; repeated execution is idempotent. Also asserts DEB/RPM parity by comparing the emitted RPM scriptlet body in packaging/build_nftban.sh. Unprivileged and hermetic — real ownership change needs package-native lab validation."
# meta:input="None (sandbox fixtures)"
# meta:output="Pass/fail assertions; exit 0 on all-pass"
# meta:depends="bash,awk,grep,mktemp"
# meta:inventory.files="packaging/deb/postinst,packaging/build_nftban.sh"
# meta:inventory.binaries="bash,awk,grep,mktemp"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="pkg_migration_ownership_boundary_v1228_10_test"
# meta:ta.owner="packaging"
# meta:ta.module="package-migration-ownership"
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

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TEST_DIR/../../../.." && pwd)"
POSTINST="$ROOT/packaging/deb/postinst"
BUILDER="$ROOT/packaging/build_nftban.sh"

PASS=0; FAIL=0
ok()  { printf '  [PASS] %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  [FAIL] %s\n' "$1"; FAIL=$((FAIL+1)); }

echo "=== pkg_migration_ownership_boundary_v1228_10 ==="

[[ -f "$POSTINST" ]] || { echo "  [FATAL] missing $POSTINST"; exit 2; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# Extract the REAL migration function verbatim from the shipped postinst.
FN="$WORK/migrate.sh"
awk '/^_nftban_migrate_reports_to_log\(\) \{/{f=1} f{print} f&&/^[[:space:]]*\}[[:space:]]*$/{exit}' \
    "$POSTINST" > "$FN"
if grep -q '_nftban_migrate_reports_to_log()' "$FN"; then
    ok "extracted _nftban_migrate_reports_to_log() from packaging/deb/postinst"
else
    bad "could not extract the migration function"; echo "FAIL=$FAIL"; exit 1
fi

# The function hardcodes absolute paths. Rebase them onto the sandbox so the test
# never touches real system directories.
run_migration() { # $1 = sandbox root
    local sb="$1"
    # PATH shims: find -execdir and runuser start the BINARY, so a shell function would never run.
    # chown is recorded with the full path (-execdir passes ./name); real chown needs root.
    # runuser runs the command as the test user, or fails like a refused switch.
    mkdir -p "$sb/bin"
    cat > "$sb/bin/chown" <<'SHIM'
#!/bin/bash
for a in "$@"; do case "$a" in -*|*:*) echo "$a" ;; ./*) echo "$PWD/${a#./}" ;; *) echo "$a" ;; esac; done >> "$CHOWN_LOG"
SHIM
    cat > "$sb/bin/runuser" <<'SHIM'
#!/bin/bash
[ "$1 $2 $3" = "-u nftban --" ] || exit 99
[ -z "${SWITCH_FAILS:-}" ] || exit 125
shift 3; exec "$@"
SHIM
    printf '#!/bin/bash\nexit 0\n' > "$sb/bin/restorecon"
    chmod +x "$sb/bin/"*
    sed -e "s#/var/lib/nftban#$sb/var/lib/nftban#g" \
        -e "s#/var/log/nftban#$sb/var/log/nftban#g" \
        -e "s#PATH=/usr/sbin:#PATH=$sb/bin:/usr/sbin:#" "$FN" > "$sb/fn.sh"
    (
        cd "$sb" || exit 1
        export CHOWN_LOG="$sb/chown.log" PATH="$sb/bin:$PATH"
        : > "$CHOWN_LOG"
        # shellcheck source=/dev/null
        . "$sb/fn.sh"
        _nftban_migrate_reports_to_log
    ) > "$sb/out.log" 2>&1
}

mk_sandbox() { # -> echoes sandbox root; legacy report present by default
    local sb; sb="$(mktemp -d "$WORK/sb.XXXXXX")"
    mkdir -p "$sb/var/lib/nftban/reports" "$sb/var/log/nftban/reports"
    printf 'legacy\n' > "$sb/var/lib/nftban/reports/report.json"
    echo "$sb"
}

chowned() { grep -qF -- "$2" "$1/chown.log"; }

# ---------------------------------------------------------------------------
echo "=== A. the migrated artifact IS claimed ==="
SB="$(mk_sandbox)"; run_migration "$SB"
if chowned "$SB" "$SB/var/lib/nftban/reports/report.json"; then
    ok "migrated file is chowned at its exact source path, before the move"
else
    bad "migrated file was never chowned — migration output would keep the wrong owner"
fi
if grep -q 'nftban:nftban' "$SB/chown.log"; then
    ok "ownership claimed is nftban:nftban"
else
    bad "unexpected ownership target: $(head -1 "$SB/chown.log")"
fi
[[ -f "$SB/var/log/nftban/reports/report.json" ]] && ok "the file actually moved to the new path" \
    || bad "migration did not move the file — fixture did not exercise the path"

# ---------------------------------------------------------------------------
echo "=== B. INV-PKG-OWN-02 — a foreign file in the destination is NOT claimed ==="
SB="$(mk_sandbox)"
printf 'not ours\n' > "$SB/var/log/nftban/reports/foreign.txt"
run_migration "$SB"
if chowned "$SB" "$SB/var/log/nftban/reports/foreign.txt"; then
    bad "FOREIGN FILE WAS CHOWNED — the package claimed ownership of content it did not create"
else
    ok "foreign file in the destination is never a chown target"
fi
# Negative control: the run must genuinely have chowned SOMETHING, or the assertion
# above would pass simply because ownership was never applied at all.
if [[ -s "$SB/chown.log" ]]; then
    ok "negative control: the migration did claim its own artifacts in the same run"
else
    bad "no ownership was claimed at all — the foreign-file assertion is vacuous"
fi

# ---------------------------------------------------------------------------
echo "=== C. INV-PKG-OWN-03 — a symlink in the destination is NOT a chown target ==="
SB="$(mk_sandbox)"
printf 'external\n' > "$SB/external-owned-file"
ln -s "$SB/external-owned-file" "$SB/var/log/nftban/reports/link.txt" 2>/dev/null || true
run_migration "$SB"
if chowned "$SB" "$SB/var/log/nftban/reports/link.txt"; then
    bad "symlink was a chown target — referent ownership could be mutated"
else
    ok "symlink in the destination is never a chown target"
fi
if chowned "$SB" "$SB/external-owned-file"; then
    bad "the symlink REFERENT was chowned — ownership escaped the destination tree"
else
    ok "symlink referent outside the tree is untouched"
fi

# ---------------------------------------------------------------------------
echo "=== D. INV-PKG-OWN-05 — no legacy source means no ownership mutation ==="
SB="$(mktemp -d "$WORK/sb.XXXXXX")"
mkdir -p "$SB/var/log/nftban/reports"
printf 'pre-existing\n' > "$SB/var/log/nftban/reports/already.json"
run_migration "$SB"
if [[ -s "$SB/chown.log" ]]; then
    bad "ownership was mutated with no legacy source present: $(head -1 "$SB/chown.log")"
else
    ok "absent legacy source -> the migration performs no ownership mutation at all"
fi

# ---------------------------------------------------------------------------
echo "=== E. INV-PKG-OWN-06 — idempotence ==="
SB="$(mk_sandbox)"
printf 'not ours\n' > "$SB/var/log/nftban/reports/foreign.txt"
run_migration "$SB"
run_migration "$SB"   # second execution: legacy dir now empty but still present
if chowned "$SB" "$SB/var/log/nftban/reports/foreign.txt"; then
    bad "second run claimed the foreign file"
else
    ok "second execution still never claims foreign content"
fi
[[ -f "$SB/var/log/nftban/reports/report.json" ]] && ok "second execution preserves migrated content" \
    || bad "second execution lost the migrated file"

# ---------------------------------------------------------------------------
echo "=== F. no recursive ownership/mode verb survives in either family ==="
for f in "$POSTINST" "$BUILDER"; do
    if grep -qE '(chmod[[:space:]]+-R|chmod[[:space:]]+--recursive|chown[[:space:]]+-R|chown[[:space:]]+--recursive)' "$f"; then
        bad "$(basename "$f"): a recursive ownership/mode command is still present"
    else
        ok "$(basename "$f"): no recursive ownership/mode command"
    fi
done

# ---------------------------------------------------------------------------
echo "=== G. DEB/RPM parity — the emitted RPM scriptlet carries the same model ==="
if [[ -f "$BUILDER" ]]; then
    # Same text once the spec heredoc's escapes are removed.
    twin() { sed -n '/# v1.241: both report directories belong/,/the rest stay in/p' "$1" | sed "$2"; }
    d="$(twin "$POSTINST" '')"; r="$(twin "$BUILDER" 's/\\\([\\$`]\)/\1/g')"
    if [[ -n "$d" && "$d" == "$r" ]]; then
        ok "RPM and DEB move the reports with the same commands"
    else
        bad "RPM and DEB report migration differ"
    fi
else
    bad "packaging/build_nftban.sh not found — cannot assert parity"
fi

# ---------------------------------------------------------------------------
echo "=== H. links in the report directories and in the destination ==="
SB="$(mk_sandbox)"; mkdir "$SB/other"; printf 'x\n' > "$SB/other/file"
ln -s "$SB/other/file" "$SB/var/lib/nftban/reports/linked.json"
ln -s "$SB/other" "$SB/var/log/nftban/reports/report.json"
printf 'audit\n' > "$SB/var/lib/nftban/permissions_audit.log"
ln -s "$SB/other" "$SB/var/log/nftban/permissions_audit.log"
run_migration "$SB"
chowned "$SB" "$SB/other" && bad "a path behind a link was claimed" || ok "nothing behind a link is claimed"
chowned "$SB" "$SB/var/lib/nftban/reports/linked.json" && bad "a link was claimed" || ok "a link in the source is not claimed"
[[ "$(ls "$SB/other")" == file ]] && ok "no file was moved through a link" || bad "moved through a link: $(ls "$SB/other" | tr '\n' ' ')"
[[ -f "$SB/var/log/nftban/permissions_audit.log" && ! -L "$SB/var/log/nftban/permissions_audit.log" ]] \
    && ok "the audit log replaces a link at its destination" || bad "audit log destination is still a link"

echo "=== I. the account switch is refused: nothing moves, and it is reported ==="
SB="$(mk_sandbox)"; SWITCH_FAILS=1 run_migration "$SB"
[[ -f "$SB/var/lib/nftban/reports/report.json" ]] && ok "the report stays at its source" || bad "report lost or moved"
grep -q 'WARNING: not all reports were moved' "$SB/out.log" && ok "the failure is reported" || bad "silent failure: $(cat "$SB/out.log")"

echo
echo "=== pkg_migration_ownership_boundary_v1228_10: PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
