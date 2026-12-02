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
# expected-exit: 0
# expected-substr: PASS

# None of these lines opens a heredoc; the gate must not report
# UNCLOSED_HEREDOC for them (v1.239 parser).
# <<< NFTBAN_ENABLED reader <<<
name="step"
echo "${name}_excerpt<<END"
retries=3
backoff=$((2 * (1 << retries)))
(( backoff = backoff << 1 ))
grep -q x <<< "$name" || true
printf '%s\n' 'quoted <<NOT_A_HEREDOC'
echo "$backoff" # trailing comment <<ALSO_NOT

# A real heredoc inside "$( )" within double quotes IS an opener.
out="$(cat <<EOF
value ${name}
EOF
)"
printf '%s\n' "$out"
