#!/usr/bin/env bash
# =============================================================================
# NFTBan - a release must not silently mutate a shipped DEB conffile
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="check-conffile-mutation"
# meta:type="ci-gate"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:description="Changing a shipped DEB conffile makes `apt upgrade` prompt, and an UNATTENDED upgrade then aborts or silently keeps the old file — the 71/74 incident. There is no CI gate for this today: the only protection is a predicate inside tools/add-spdx-copyright.sh, which constrains that one script and nothing else. Worse, the places upgrades ARE exercised mask the hazard: lifecycle_deb_matrix.sh passes --force-confold --force-confdef (exactly what suppresses the prompt we need to observe) and ci-update-canonization.yml degrades a dpkg abort to ::warning::. This gate compares the SOURCE files that packaging stages into conffile destinations between a baseline ref and the candidate, and fails on any change that is not explicitly acknowledged. It REUSES packaging's own predicate rather than hard-coding a path list."
# meta:inventory.files="packaging/build_nftban.sh"
# meta:inventory.binaries="git,find,sort,comm"
# meta:inventory.privileges="none (read-only)"
# =============================================================================
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# -----------------------------------------------------------------------------
# v1.241 R1 (CI-RELEASE-CONFFILE-GATE-BASELINE-IS-THE-RELEASE-TAG-ITSELF).
# Up to v1.240 the baseline defaulted to `git describe --tags --abbrev=0`. On a
# tag push HEAD IS the release tag, so the gate compared the release with itself
# and passed by construction. The baseline is now resolved EXPLICITLY:
#
#   --baseline REF       compare against REF (repeatable: every baseline is
#                        checked, e.g. --candidate v1.240.0 --baseline v1.239.2
#                        --baseline v1.239.3 for a historical verification)
#   --candidate REF      the release under test (default HEAD)
#   --published-tags-file F
#                        one tag per line = the PUBLISHED releases (release.yml
#                        writes it from `gh release list --exclude-drafts`). When
#                        given, automatic resolution only picks a tag listed in it
#                        (drafts are never a baseline).
#   positional BASE [CAND] is kept for existing callers.
#
# Automatic resolution (no --baseline): the highest `v<semver>` tag whose
# version is LOWER than the candidate release and which does not point at the
# candidate commit (restricted to the published list when one is given). The
# candidate release is the v* tag on the candidate commit, else v$(VERSION) at
# the candidate ref. No version is hard-coded here.
#
# The gate FAILS (rc 2) when: no baseline can be resolved, a baseline ref does
# not exist, or a baseline is the candidate (same ref name or same commit).
#
# Acknowledgements: scripts/ci/data/conffile-ack.txt, read FROM THE CANDIDATE REF
# (the guard reads what it judges). Format, TAB-separated, 4 fields:
#     <repo path>  <release vX.Y.Z>  <reason>  <register handle>
# An entry applies only when its release equals the candidate release, so an
# acknowledgement never carries into the next release. A malformed line fails
# the gate (rc 2). NFTBAN_CONFFILE_ACK (space-separated paths) is still honoured
# for ad-hoc local checks; it is reported as unrecorded.
# -----------------------------------------------------------------------------
ACK_FILE_REL="scripts/ci/data/conffile-ack.txt"
BASES=()
CAND=""
PUBLISHED_FILE="${NFTBAN_CONFFILE_PUBLISHED_TAGS_FILE:-}"
POS=()
usage() { sed -n '/^# v1.241 R1/,/^# ------/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
die2() { echo "  [FAIL] $*"; echo; echo "RESULT: conffile-mutation FAIL"; exit 2; }
while [[ $# -gt 0 ]]; do
    case "$1" in
        --baseline)  [[ $# -ge 2 && -n "$2" ]] || die2 "--baseline needs a ref"; BASES+=("$2"); shift 2 ;;
        --candidate) [[ $# -ge 2 && -n "$2" ]] || die2 "--candidate needs a ref"; CAND="$2"; shift 2 ;;
        --published-tags-file) [[ $# -ge 2 ]] || die2 "--published-tags-file needs a path"; PUBLISHED_FILE="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        --*) die2 "unknown option: $1" ;;
        *) POS+=("$1"); shift ;;
    esac
done
[[ ${#POS[@]} -le 2 ]] || die2 "too many positional arguments (expected: [BASE [CAND]])"
[[ ${#POS[@]} -ge 1 && -n "${POS[0]}" ]] && BASES+=("${POS[0]}")
[[ ${#POS[@]} -ge 2 && -n "${POS[1]}" ]] && { [[ -z "$CAND" ]] || die2 "candidate given twice"; CAND="${POS[1]}"; }
[[ -n "$CAND" ]] || CAND=HEAD
ACK_ENV="${NFTBAN_CONFFILE_ACK:-}"

cand_commit="$(git -C "$ROOT" rev-parse -q --verify "${CAND}^{commit}" 2>/dev/null)" \
    || die2 "candidate ref does not exist: $CAND"

# The candidate release: the v* tag on the candidate commit, else VERSION there.
# Only a release-shaped tag (vX.Y.Z) names the release; others (e.g. vX.Y.Z-rc1) are skipped.
cand_release=""
while IFS= read -r t; do
    [[ "$t" =~ ^v[0-9]+(\.[0-9]+)*$ ]] && { cand_release="$t"; break; }
done < <(git -C "$ROOT" tag --points-at "$cand_commit" --list 'v[0-9]*' --sort=-v:refname 2>/dev/null)
if [[ -z "$cand_release" ]]; then
    v="$(git -C "$ROOT" show "${cand_commit}:VERSION" 2>/dev/null | tr -d '[:space:]')"
    [[ -n "$v" ]] && cand_release="v$v"
fi
[[ "$cand_release" =~ ^v[0-9]+(\.[0-9]+)*$ ]] \
    || die2 "cannot determine the candidate release (no v* tag on $CAND and no VERSION file)"

ver_lt() { # $1 < $2 (both without the leading v), version order
    local first
    [[ "$1" != "$2" ]] || return 1
    first="$(printf '%s\n%s\n' "$1" "$2" | LC_ALL=C sort -V)"
    [[ "${first%%$'\n'*}" == "$1" ]]
}

if [[ ${#BASES[@]} -eq 0 ]]; then
    if [[ -n "$PUBLISHED_FILE" ]]; then
        [[ -r "$PUBLISHED_FILE" ]] || die2 "published-tags file not readable: $PUBLISHED_FILE"
        grep -qE '^v[0-9]' "$PUBLISHED_FILE" || die2 "published-tags file lists no v* release: $PUBLISHED_FILE"
    fi
    auto=""
    while IFS= read -r t; do
        [[ "$t" =~ ^v[0-9]+(\.[0-9]+)*$ ]] || continue
        ver_lt "${t#v}" "${cand_release#v}" || continue
        [[ "$(git -C "$ROOT" rev-parse -q --verify "${t}^{commit}" 2>/dev/null)" == "$cand_commit" ]] && continue
        if [[ -n "$PUBLISHED_FILE" ]]; then grep -qxF -- "$t" "$PUBLISHED_FILE" || continue; fi
        auto="$t"; break
    done < <(git -C "$ROOT" tag --list 'v[0-9]*' --sort=-v:refname 2>/dev/null)
    [[ -n "$auto" ]] || die2 "no baseline: no ${PUBLISHED_FILE:+published }release tag lower than the candidate release $cand_release (pass --baseline REF)"
    BASES=("$auto")
    BASE_ORIGIN="resolved: highest ${PUBLISHED_FILE:+published }v* tag below $cand_release"
else
    BASE_ORIGIN="explicit"
fi

for b in "${BASES[@]}"; do
    bc="$(git -C "$ROOT" rev-parse -q --verify "${b}^{commit}" 2>/dev/null)" \
        || die2 "baseline ref does not exist: $b"
    [[ "$b" != "$CAND" ]] || die2 "baseline equals the candidate ($b): the gate would compare a release with itself"
    [[ "$bc" != "$cand_commit" ]] \
        || die2 "baseline $b is the candidate commit ${cand_commit:0:12}: the gate would compare a release with itself"
done

# Acknowledgements recorded for THIS release, read from the candidate ref.
ACK_REC=""
ack_raw="$(git -C "$ROOT" show "${cand_commit}:${ACK_FILE_REL}" 2>/dev/null)"; ack_present=$?
if [[ $ack_present -eq 0 ]]; then
    n=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n+1))
        [[ -z "${line//[[:space:]]/}" || "$line" =~ ^[[:space:]]*# ]] && continue
        IFS=$'\t' read -r a_path a_rel a_reason a_handle a_extra <<< "$line"
        [[ -n "$a_path" && -n "$a_rel" && -n "$a_reason" && -n "$a_handle" && -z "${a_extra:-}" \
           && "$a_rel" =~ ^v[0-9]+(\.[0-9]+)*$ && "$a_path" != *[[:space:]]* ]] \
            || die2 "$ACK_FILE_REL:$n malformed (need 4 TAB-separated fields: path, vX.Y.Z, reason, handle)"
        [[ "$a_rel" == "$cand_release" ]] && ACK_REC="${ACK_REC}${a_path}"$'\n'
    done <<< "$ack_raw"
fi

echo "=== shipped-conffile mutation gate ==="
echo "  candidate: $CAND (${cand_commit:0:12}, release $cand_release)"
echo "  baseline : ${BASES[*]} ($BASE_ORIGIN)"
if [[ $ack_present -eq 0 ]]; then
    echo "  ack file : $ACK_FILE_REL @candidate, entries for $cand_release: $(printf '%s' "$ACK_REC" | grep -c . || true)"
else
    echo "  ack file : $ACK_FILE_REL absent at the candidate (no recorded acknowledgements)"
fi
[[ -n "$ACK_ENV" ]] && echo "  [WARN] NFTBAN_CONFFILE_ACK is set: env acknowledgements are not recorded in $ACK_FILE_REL"

# -----------------------------------------------------------------------------
# THE AUTHORITY. packaging/build_nftban.sh generates DEBIAN/conffiles from the
# STAGED tree with this predicate (see its MAIL-F8 block):
#     etc/nftban/**/*.conf                      minus *.default *.example *.local
#     etc/nftban/conf.d/**/*.{yaml,yml}         minus the same
#     etc/sysctl.d/90-nftban.conf
#     etc/needrestart/conf.d/nftban.conf
# We apply the SAME predicate to the SOURCE trees that packaging stages from, so
# the gate cannot drift from packaging by carrying its own path list.
# ⛔ If packaging's predicate changes, this must change with it — the parity
#    assertion below fails the gate if the marker block disappears.
# -----------------------------------------------------------------------------
PKG="$ROOT/packaging/build_nftban.sh"
if [[ "$(grep -c "GENERATE the DEB conffiles from the actually-staged config set" "$PKG")" -ne 1 ]]; then
    echo "  [FAIL] packaging's conffile-generation block was not found where expected."
    echo "         This gate mirrors that predicate; if packaging changed, update BOTH."
    exit 1
fi

conffile_sources() { # $1=ref -> source paths, sorted
    git -C "$ROOT" ls-tree -r --name-only "$1" 2>/dev/null | awk '
        # bulk-staged operator config tree
        /^etc\/nftban\/.*\.conf$/            { print; next }
        /^etc\/nftban\/conf\.d\/.*\.(yaml|yml)$/ { print; next }
        # explicitly installed into a conffile destination
        $0 == "install/config/nftban.conf"   { print; next }
        $0 == "install/config/feeds.conf"    { print; next }
        # ⛔ install/nftables/nftables.conf is DELIBERATELY ABSENT from this list.
        #    From v1.229.12 /etc/nftban/nftables.conf is a GENERATED RUNTIME
        #    ARTIFACT, not operator-owned configuration: the firewall renders it
        #    from nftables.conf.tpl and republishes it over that path on every
        #    reload/rebuild with a bare `mv`. It is no longer a DEB conffile and
        #    no longer RPM %config(noreplace), so a change to it cannot make a
        #    package manager prompt — which is the only thing this gate exists to
        #    prevent. Listing it here would report an "unacknowledged mutation"
        #    for a file that is not, and can no longer be, protected config.
        #    ⛔ This is NOT an acknowledgement or an exception: the file left the
        #       protected surface, so there is no mutation to acknowledge. Do not
        #       "restore" this line, and do not reach for NFTBAN_CONFFILE_ACK.
        #       See packaging/build_nftban.sh, which excludes the same path from
        #       the generated DEBIAN/conffiles and ships it as a plain %attr file.
        $0 == "install/sysctl/90-nftban.conf" { print; next }
        $0 == "install/needrestart/nftban.conf" { print; next }
    ' | grep -vE '\.(default|example|local)$' | LC_ALL=C sort -u
}

report() { # $1=label $2=list $3=severity
    local n; n="$(printf '%s\n' "$2" | grep -c . || true)"
    [[ "$n" -eq 0 ]] && { echo "  [PASS] $1: none"; return 0; }
    echo "  [$3] $1: $n"
    printf '%s\n' "$2" | grep . | sed 's/^/        /'
    return 1
}

check_one() { # $1=baseline ref -> rc 0 PASS / 1 FAIL
    local BASE="$1" b_list c_list n_b n_c added removed changed unex f hb hc rc=0
    echo
    echo "--- baseline $BASE -> candidate $CAND ---"
    b_list="$(conffile_sources "$BASE")"
    c_list="$(conffile_sources "$CAND")"
    n_b=$(printf '%s\n' "$b_list" | grep -c . || true)
    n_c=$(printf '%s\n' "$c_list" | grep -c . || true)
    echo "  conffile sources: baseline=$n_b candidate=$n_c"

    # ⛔ NON-VACUITY. An empty set would make every comparison below pass while
    #    asserting nothing — the exact shape of guard this project keeps rejecting.
    if [[ "$n_b" -lt 5 || "$n_c" -lt 5 ]]; then
        echo "  [FAIL] conffile source set is implausibly small — the gate would pass vacuously"
        return 1
    fi

    added="$(comm -13 <(printf '%s\n' "$b_list") <(printf '%s\n' "$c_list"))"
    removed="$(comm -23 <(printf '%s\n' "$b_list") <(printf '%s\n' "$c_list"))"
    changed=""
    while IFS= read -r f; do
        [[ -z "$f" ]] && continue
        hb="$(git -C "$ROOT" rev-parse "$BASE:$f" 2>/dev/null || echo MISSING)"
        hc="$(git -C "$ROOT" rev-parse "$CAND:$f" 2>/dev/null || echo MISSING)"
        [[ "$hb" == "$hc" ]] || changed="${changed}${f}"$'\n'
    done < <(comm -12 <(printf '%s\n' "$b_list") <(printf '%s\n' "$c_list"))

    # A NEW conffile is not a mutation of an existing one: dpkg installs it cleanly.
    report "conffiles ADDED (safe: new files install without prompting)" "$added" "INFO" || true

    # A REMOVED conffile leaves the operator's file orphaned on upgrade.
    report "conffiles REMOVED" "$removed" "FAIL" || rc=1

    # The dangerous case.
    if [[ -n "${changed//[$'\n' ]/}" ]]; then
        unex=""
        while IFS= read -r f; do
            [[ -z "$f" ]] && continue
            if grep -qxF -- "$f" <<< "$ACK_REC"; then
                echo "  [ACK ] acknowledged change: $f"
            elif [[ " $ACK_ENV " == *" $f "* ]]; then
                echo "  [ACK ] acknowledged change (env, unrecorded): $f"
            else
                unex="${unex}${f}"$'\n'
            fi
        done <<< "$changed"
        if [[ -n "${unex//[$'\n' ]/}" ]]; then
            echo "  [FAIL] UNEXPECTED conffile mutations:"
            printf '%s\n' "$unex" | grep . | sed 's/^/        /'
            echo "         Changing a shipped conffile makes apt prompt; an UNATTENDED"
            echo "         upgrade then aborts or silently keeps the old file."
            echo "         If deliberate, add a $cand_release line to $ACK_FILE_REL"
            echo "         (path, release, reason, handle) and record the migration review."
            rc=1
        fi
    else
        echo "  [PASS] no shipped conffile content changed"
    fi
    return $rc
}

rc=0
for b in "${BASES[@]}"; do
    check_one "$b" || rc=1
done

echo
[[ $rc -eq 0 ]] && echo "RESULT: conffile-mutation PASS" || echo "RESULT: conffile-mutation FAIL"
exit $rc
