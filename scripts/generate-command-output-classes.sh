#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# generate-command-output-classes.sh: build cli/lib/nftban/data/command_output_classes.tsv
# from the output_class fields, subcommands and aliases of commands.registry.yml.
#
# The installed registry is a config file that an upgrade may keep in an old version, and reading
# YAML at every start is slow. The CLI therefore reads this small generated file
# (core/nftban_output.sh, _nftban_banner_resolve). It lies in the library and is replaced on upgrade.
# Line: <command path> TAB <class> TAB <canonical path, only for an alias>
#
# Usage (repo root): scripts/generate-command-output-classes.sh [--check]
# Needs yq v4 (NFTBAN_YQ=<path> to choose one) and jq.
set -Eeuo pipefail
export LC_ALL=C
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/commands.registry.yml"
OUT="$ROOT/cli/lib/nftban/data/command_output_classes.tsv"
YQ="${NFTBAN_YQ:-yq}"

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
"$YQ" -o=json '.' "$SRC" > "$tmp/r.json"
jq -r '
  def walk_cmd($path; $canon; $class):
    (.output_class // $class) as $c
    | ([$path, $c] + (if $path == $canon then [] else [$canon] end) | join("\t")),
      ((.subcommands // {}) | to_entries[]
        | .key as $k | (.value // {}) as $v
        | ($k, ($v.aliases // [])[]) as $n
        | $v | walk_cmd($path + " " + $n; $canon + " " + $k; $c));
  to_entries[] | select(.key | IN("_metadata", "global_options", "standard_params") | not) | select(.value | type == "object")
  | .key as $k | .value as $v
  | if ($v.output_class // "") == "" then error("no output_class: " + $k) else . end
  | ($k, ($v.aliases // [])[]) as $n
  | $v | walk_cmd($n; $k; $v.output_class)
' "$tmp/r.json" | sort -u > "$tmp/body"
bad="$(awk -F'\t' '$2 !~ /^(human|short|machine|raw|stream)$/' "$tmp/body")"
[[ -z "$bad" ]] || { printf 'unknown output_class:\n%s\n' "$bad" >&2; exit 2; }
{
    echo "# Generated from commands.registry.yml by scripts/generate-command-output-classes.sh. Do not edit."
    cat "$tmp/body"
} > "$tmp/out"
if [[ "${1:-}" == "--check" ]]; then
    cmp -s "$tmp/out" "$OUT" || { echo "FAIL: $OUT is not current; run scripts/generate-command-output-classes.sh" >&2; exit 1; }
    echo "OK: command_output_classes.tsv is current"
    exit 0
fi
cat "$tmp/out" > "$OUT"
echo "written: $OUT ($(wc -l < "$tmp/body") paths)"
