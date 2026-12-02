// =============================================================================
// NFTBan v1.239 - LoginMon attribution test feeders
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_attribution_v1239_helpers_test"
// meta:type="test"
// meta:version="1.239.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="Feeds one journal JSON record or one file line into the module exactly as the watchers do (processJournalEntry / processLine with the watcher's source). Kept apart from attribution_v1239_module_test.go so the same scenario file can be replayed against the pre-fix code with a feeder of the old signature (non-vacuity). In-memory unit test, no traffic."
// meta:inventory.files="internal/loginmon/module.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package loginmon

import "github.com/itcmsgr/nftban/internal/loginmon/detector"

func feedJournal(m *Module, raw string) { m.processJournalEntry([]byte(raw)) }

func feedFile(m *Module, src detector.Source, line string) { m.processLine(src, []byte(line)) }
