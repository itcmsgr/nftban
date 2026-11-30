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
# expected-substr: CMD_SUBST_IN_HEREDOC_COMMENT_LINE

# A $( ) on a comment line of an unquoted heredoc inside a function. The
# function-context relaxation (PASS_FUNCTION_CONTEXT) must NOT cover it: the
# line is documentation in the generated file and the command runs anyway.
write_conf() {
    local port="$1"
    cat <<EOF
# To list the rules use $(nft list ruleset) on the host.
port = ${port}
EOF
}

write_conf 22
