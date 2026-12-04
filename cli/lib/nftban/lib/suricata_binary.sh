#!/usr/bin/env bash
# =============================================================================
# NFTBan - where is the Suricata executable (one rule for every reader)
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="suricata_binary"
# meta:type="library"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="v1.239.1 O3. EL/EPEL installs /usr/sbin/suricata; the shell readers (login, portscan, ddos, config schema, exporter) and nftband checked only /usr/bin/suricata, so on Rocky 9/10 nftband resolved LoginMon auto to classic while nftban modes said otherwise (v1.239.0 RC R1/R2). One rule, mirrored by the daemon (internal/loginmon findSuricataBinary): a configured path other than the shipped default /usr/bin/suricata is the only path checked (an explicit operator choice); otherwise /usr/bin/suricata, /usr/sbin/suricata, then command -v suricata. Defines one function and nothing else: no shell options, no config loading, safe to source from inside any function."
# meta:input="optional configured path (PORTSCAN_/DDOS_/LOGIN_SURICATA_BINARY)"
# meta:output="path on stdout; rc 0 found, 1 not found"
# meta:depends="bash"
# meta:inventory.files=""
# meta:inventory.binaries="suricata"
# meta:inventory.env_vars="_NFTBAN_SURICATA_CANDIDATES (test seam only)"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
# No `set` here on purpose: callers source this lazily from inside functions, and a
# library that changes shell options would change the caller's (e.g. re-enable -e).

# nftban_suricata_binary [CONFIGURED_PATH] — prints the executable; returns 1 if none.
nftban_suricata_binary() {
    local configured="${1:-}" c
    if [[ -n "$configured" && "$configured" != /usr/bin/suricata ]]; then
        [[ -x "$configured" ]] || return 1
        printf '%s\n' "$configured"; return 0
    fi
    # The candidates are an array: no word splitting, so the caller's IFS (the CLI runs with
    # IFS=$'\n\t') cannot change the list. _NFTBAN_SURICATA_CANDIDATES: test seam only (a
    # hermetic test cannot create /usr/sbin files); IFS is scoped to that one read.
    local -a cands=(/usr/bin/suricata /usr/sbin/suricata)
    [[ -n "${_NFTBAN_SURICATA_CANDIDATES:-}" ]] && IFS=' ' read -ra cands <<<"$_NFTBAN_SURICATA_CANDIDATES"
    for c in "${cands[@]}"; do
        [[ -f "$c" && -x "$c" ]] && { printf '%s\n' "$c"; return 0; }
    done
    c=$(command -v suricata 2>/dev/null) || return 1
    [[ -n "$c" && -f "$c" && -x "$c" ]] || return 1
    printf '%s\n' "$c"
}

# nftban_suricata_binary_is_candidate PATH — true when PATH came from the fixed list
# (label "default"), false when it came from the PATH search (label "PATH").
nftban_suricata_binary_is_candidate() {
    local c
    local -a cands=(/usr/bin/suricata /usr/sbin/suricata)
    [[ -n "${_NFTBAN_SURICATA_CANDIDATES:-}" ]] && IFS=' ' read -ra cands <<<"$_NFTBAN_SURICATA_CANDIDATES"
    for c in "${cands[@]}"; do
        [[ "$c" == "$1" ]] && return 0
    done
    return 1
}
