// =============================================================================
// NFTBan v1.242 - a timed ban never becomes permanent
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="suricata/filter_ban_time_v1242_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="v1.242: a Suricata filter that bans for a time and has no ban_time is refused; 0 stays allowed for ban_type permanent."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package suricata

import "testing"

func TestFilterWithoutBanTimeIsNotPermanent(t *testing.T) {
	for line, ok := range map[string]bool{
		"true | ssh | 70 |     | ban | temporary       | x": false,
		"true | ssh | 70 | 0   | ban | escalate:3:24h  | x": false,
		"true | ssh | 70 | 1h  | ban | temporary       | x": true,
		"true | ssh | 70 | 0   | ban | permanent       | x": true,
		"true | ssh | 70 |     | log | temporary       | x": true,
	} {
		if err := (&Config{Filters: map[string]*FilterConfig{}}).parseFilterLine("ssh", line, 1); (err == nil) != ok {
			t.Errorf("%q: error %v, want accepted=%v", line, err, ok)
		}
	}
}
