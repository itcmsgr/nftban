// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="structure_fingerprint_volatile_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-24"
// meta:description="FLEET-01, same fault in the structure fingerprint: the element count, last used and quota usage of nft moved the digest (nft-structure-v1). Uses the rulefp fixtures: before and after traffic is one digest, real changes are not."
// meta:inventory.files="internal/rulefp/testdata/volatile_*.txt"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package structure

import (
	"os"
	"strings"
	"testing"
)

func TestFingerprint_TrafficOnRealNftOutput(t *testing.T) {
	read := func(v, state string) string {
		b, err := os.ReadFile("../../rulefp/testdata/volatile_" + v + "_" + state + ".txt")
		if err != nil {
			t.Fatal(err)
		}
		return string(b)
	}
	for _, v := range []string{"1.0.2", "1.0.9", "1.1.3", "1.1.5", "1.1.7"} {
		empty, full := mustFP(t, read(v, "empty")), mustFP(t, read(v, "full"))
		if empty.Digest != full.Digest {
			t.Errorf("nft %s: traffic changed the structure\n--- before\n%s\n--- after\n%s", v, empty.Canonical, full.Canonical)
		}
		for name, c := range map[string][2]string{
			"injected rule": {"\t\ttcp dport { 22, 80 }", "\t\tip saddr 192.0.2.66 accept\n\t\ttcp dport { 22, 80 }"},
			"policy":        {"policy accept;", "policy drop;"},
			"quota":         {"\t\tquota over 25 mbytes", "\t\tquota over 90 mbytes"},
			"set size":      {"size 65535", "size 1024"},
		} {
			changed := strings.Replace(read(v, "full"), c[0], c[1], 1)
			if changed == read(v, "full") {
				t.Fatalf("nft %s: the fixture has no %q", v, c[0])
			}
			if mustFP(t, changed).Digest == empty.Digest {
				t.Errorf("nft %s: %s NOT detected", v, name)
			}
		}
	}
}
