// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// =============================================================================
// meta:name="daemon_start_hint"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="The command that starts nftband on this host: 'nftban enable' while NFTBan is switched off (the unit refuses to start then), otherwise systemctl (v1.242)"
// meta:inventory.files="/etc/nftban/conf.d/services.conf,/etc/nftban/conf.d/services.conf.local"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/nftban/conf.d/services.conf"
// meta:inventory.systemd_units="nftband.service"
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package main

import "github.com/itcmsgr/nftban/internal/configloader"

const defaultConfigDir = "/etc/nftban"

func daemonStartHint(configDir string) string {
	if st, _, _, _ := configloader.MasterSwitch(configDir); st == configloader.SwitchOff {
		return "NFTBan is switched off; as root: nftban enable"
	}
	return "systemctl start nftband"
}
