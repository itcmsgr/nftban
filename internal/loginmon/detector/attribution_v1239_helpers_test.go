// =============================================================================
// NFTBan v1.239 - LoginMon detector test helpers
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="loginmon_detector_attribution_v1239_helpers_test"
// meta:type="test"
// meta:version="1.239.0"
// meta:owner="NFTBan Project / Antonios Voulvoulis"
// meta:description="Test-only helper for tests that check verdict semantics (success, scoring) rather than routing: tries a line on every source in turn. Routing itself is tested in attribution_v1239_test.go. In-memory unit test, no traffic."
// meta:inventory.files="internal/loginmon/detector/source.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package detector

// detectAnySource returns the first verdict any source gives for line.
func detectAnySource(r *Registry, line []byte) (Verdict, bool) {
	for s := SourceJournal; s <= SourceEVE; s++ {
		if res := r.DetectFrom(s, line); res.Matched {
			return res.Verdict, true
		}
	}
	return Verdict{}, false
}
