// =============================================================================
// NFTBan v1.242 - Is a port in a set of the live firewall
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-executor-port-in-set"
// meta:type="lib"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-27"
// meta:description="PortInSet asks the kernel for exactly one port of a set of the nftban tables. Read-only."
// meta:inventory.files="internal/installer/executor/port_in_set.go"
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================

package executor

import "fmt"

// PortInSet reports whether the port is an element of <family> nftban <set>. The kernel is asked for
// this one port, so 22 is not found in 2222, and a port inside a range (20-30) is found. The error is
// set when the set itself cannot be read: then nothing is known about the port.
func PortInSet(exec Executor, family, set string, port int) (bool, error) {
	if exec.Run("nft", "get", "element", family, "nftban", set, fmt.Sprintf("{ %d }", port)).ExitCode == 0 {
		return true, nil
	}
	if _, err := exec.NftListSet(family, "nftban", set); err != nil {
		return false, err
	}
	return false, nil
}
