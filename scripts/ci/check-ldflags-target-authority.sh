#!/usr/bin/env bash
# =============================================================================
# NFTBan CI — every -X linker target must be a DECLARED STRING VARIABLE
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:description="BLOCKING. `go build -ldflags -X pkg.Symbol=value` sets STRING
#   VARIABLES ONLY. Pointing it at a function, a constant, or a symbol that does
#   not exist is a SILENT NO-OP: the linker emits no diagnostic and the binary
#   keeps its compiled-in default. That is how .github/slsa/nftban-core.yml came
#   to target pkg/version.FullVersion — a func — so every SLSA-built nftban-core
#   shipped \"vdev (git dev, build unknown)\" while build.sh, targeting the real
#   vars, was correct. Two builders, same intent, silently divergent identity.
#   This guard resolves every -X target in the repo back to its Go declaration and
#   fails unless it is a `var` of string type. It does NOT check the VALUE — only
#   that the target can receive one. v1.240: also asserts PRODUCER PARITY: build.sh
#   and every .github/slsa/*.yml set the same -X targets, apart from declared
#   exemptions (OPEN-RELEASE-BUILD-PRODUCER-ENUMERATION-INCOMPLETE)."
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
FAILS=0
ok(){ printf '  [PASS] %s\n' "$1"; }
bad(){ printf '  [FAIL] %s\n' "$1"; FAILS=$((FAILS+1)); }

echo "=== ldflags -X target authority ==="

# Collect every -X target: <import/path>.<Symbol>=
# Sources that can carry ldflags: workflows, SLSA configs, build scripts, Makefiles.
mapfile -t HITS < <(
  # --exclude this file: a CHECKER MUST NOT BE ITS OWN SUBJECT. Its documentation
  # necessarily quotes the -X construct it forbids, and matching that prose would
  # make the guard report on itself instead of on the build configuration.
  grep -rhoE '\-X [A-Za-z0-9_./-]+\.[A-Za-z_][A-Za-z0-9_]*=' \
    --include='*.yml' --include='*.yaml' --include='*.sh' --include='Makefile*' \
    --exclude='check-ldflags-target-authority.sh' \
    .github scripts build.sh packaging 2>/dev/null \
  | sed -E 's/^-X //; s/=$//' | sort -u
)

[ "${#HITS[@]}" -gt 0 ] || { bad "no -X targets found at all — the collector is broken, not the tree"; echo "=== ldflags target authority: FAILS=$FAILS ==="; exit 1; }

MODULE="$(awk '/^module /{print $2; exit}' go.mod 2>/dev/null)"
[ -n "$MODULE" ] || { bad "cannot read module path from go.mod"; exit 1; }

for t in "${HITS[@]}"; do
    sym="${t##*.}"
    pkgpath="${t%.*}"
    case "$pkgpath" in
        "$MODULE"/*) rel="${pkgpath#"$MODULE"/}" ;;
        *) ok "$t (outside this module — not resolvable here, skipped)"; continue ;;
    esac
    if [ ! -d "$rel" ]; then
        bad "$t -> package directory '$rel' does not exist"
        continue
    fi
    # A valid target: `var Symbol = "..."` or `var Symbol string`
    if grep -rhqE "^[[:space:]]*var[[:space:]]+${sym}[[:space:]]*(=[[:space:]]*\"|string\b)" "$rel"/*.go 2>/dev/null; then
        ok "$t -> declared string var"
    elif grep -rhqE "^[[:space:]]*func[[:space:]]+${sym}[[:space:]]*\(" "$rel"/*.go 2>/dev/null; then
        bad "$t -> '${sym}' is a FUNC. -X on a function is a SILENT NO-OP; the binary keeps its default"
    elif grep -rhqE "^[[:space:]]*const[[:space:]]+${sym}\b" "$rel"/*.go 2>/dev/null; then
        bad "$t -> '${sym}' is a CONST. -X cannot set a constant; silent no-op"
    else
        bad "$t -> '${sym}' is not declared in '$rel' — silent no-op"
    fi
done

# =============================================================================
# v1.240 — PRODUCER PARITY (OPEN-RELEASE-BUILD-PRODUCER-ENUMERATION-INCOMPLETE)
# =============================================================================
# Two independent producers build the shipped binaries, each with its OWN -X list:
#   build.sh               -> DEB/RPM nftban-core + nftband, standalone nftband
#   .github/slsa/*.yml     -> standalone nftban-core (SLSA builder)
# v1.232.0 added BuildSource to build.sh only; the SLSA nftban-core shipped
# "source unknown" while 5 of 6 binaries were correct. Every -X target build.sh
# sets must also be set by every SLSA config (and the other way round), unless a
# DECLARED exemption below names the producer, the target and the reason.
echo "=== ldflags producer parity ==="
# <producer>|<target>   (reason in the comment; one per line)
PARITY_EXEMPT=(
  # BuildDate is deliberately not injected by the SLSA builder: a wall-clock
  # value would make rebuilds of the same tag differ byte for byte.
  ".github/slsa/nftban-core.yml|${MODULE}/pkg/version.BuildDate"
)
in_list() { local x="$1" e; shift; for e in "$@"; do [ "$e" = "$x" ] && return 0; done; return 1; }
# -X targets of ONE producer file, comment lines excluded (documentation that
# quotes a -X construct is not an injection).
producer_targets() {
  grep -vE '^[[:space:]]*#' "$1" \
    | grep -oE '\-X [A-Za-z0-9_./-]+\.[A-Za-z_][A-Za-z0-9_]*=' \
    | sed -E 's/^-X //; s/=$//' | sort -u
}

REF_PRODUCER="build.sh"
REF_TARGETS=()
if [ -f "$REF_PRODUCER" ]; then
  mapfile -t REF_TARGETS < <(producer_targets "$REF_PRODUCER")
fi
if [ "${#REF_TARGETS[@]}" -eq 0 ]; then
  bad "parity: $REF_PRODUCER sets no -X target (or is missing); the reference producer cannot be read"
fi

shopt -s nullglob
SLSA_CONFIGS=(.github/slsa/*.yml .github/slsa/*.yaml)
shopt -u nullglob
if [ "${#SLSA_CONFIGS[@]}" -eq 0 ]; then
  bad "parity: no SLSA builder config under .github/slsa/; the second producer moved or the collector is broken"
fi

for cfg in "${SLSA_CONFIGS[@]}"; do
  mapfile -t CFG_TARGETS < <(producer_targets "$cfg")
  if [ "${#CFG_TARGETS[@]}" -eq 0 ]; then
    bad "parity: $cfg sets no -X target at all"
    continue
  fi
  for t in "${REF_TARGETS[@]}"; do
    if in_list "$t" "${CFG_TARGETS[@]}"; then
      ok "parity: $cfg sets $t (as $REF_PRODUCER does)"
    elif in_list "$cfg|$t" "${PARITY_EXEMPT[@]}"; then
      ok "parity: $cfg does not set $t (declared exemption)"
    else
      bad "parity: $REF_PRODUCER sets $t but $cfg does not; the binary it builds keeps the compiled-in default"
    fi
  done
  for t in "${CFG_TARGETS[@]}"; do
    if ! in_list "$t" "${REF_TARGETS[@]}"; then
      bad "parity: $cfg sets $t but $REF_PRODUCER does not; the packaged binaries keep the compiled-in default"
    fi
  done
done

echo "=== ldflags target authority: FAILS=$FAILS ==="
[ "$FAILS" -eq 0 ]
