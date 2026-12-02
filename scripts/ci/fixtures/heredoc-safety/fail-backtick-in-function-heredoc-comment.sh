#!/usr/bin/env bash
# =============================================================================
# NFTBan V108 Item 3 — CI Gate Test Fixture
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="heredoc-safety-fixture"
# meta:type="test-fixture"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-11-30"
# meta:description="Synthetic shell script for V108 Item 3 CI gate testing (v1.239 product scope)"
# meta:inventory.files=""
# meta:inventory.binaries=""
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
set -Eeuo pipefail
# expected-exit: 1
# expected-substr: UNESCAPED_BACKTICK_IN_UNQUOTED_HEREDOC

# v1.238 BUG-BOTGUARD-FRAGMENT-HEREDOC-BACKTICK-COMMENT shape: an unquoted
# heredoc inside a function (its variables must expand) whose COMMENT line
# holds a backticked word. Bash runs `accept` at render time. Must FAIL even
# though the heredoc is in function context.
render_fragment() {
    local rate="${1:-10}"
    local content
    content=$(cat <<EOF
# Chain verdicts are `return` (exempt from the rest), not
# `accept` — the DDoS checks still run.
add rule ip nftban bg ct state new limit rate ${rate}/second return
EOF
)
    printf '%s\n' "$content"
}

render_fragment 10
