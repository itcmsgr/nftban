// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="conf_write_v1241"
// meta:type="go"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 FS-NOFOLLOW-001: nftban-core writes into root-owned directories (nftban.conf.local, feeds.state, filters.conf.local, whitelist.d, trust lists) through internal/safety, keeping an existing file's owner, group and mode."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"

package main

import (
	"os"
	"syscall"

	"github.com/itcmsgr/nftban/internal/safety"
)

// writeFileKeepOwner replaces path through safety.WriteFileDurableOwned (descriptor walk of a
// root-owned parent, O_EXCL temp, fsync, rename; a planted link or an unsafe directory is
// refused with the path and the reason). os.WriteFile rewrote an existing file in place and so
// kept its owner, group and mode (e.g. nftban.conf.local root:nftban 0640, read by services
// running as nftban); this keeps them on the replacement. A new file gets perm and the
// writer's owner, as before.
func writeFileKeepOwner(path string, data []byte, perm os.FileMode) error {
	uid, gid := -1, -1
	if fi, err := os.Lstat(path); err == nil && fi.Mode().IsRegular() {
		perm = fi.Mode().Perm()
		if st, ok := fi.Sys().(*syscall.Stat_t); ok {
			if int(st.Uid) != os.Geteuid() {
				uid = int(st.Uid)
			}
			if int(st.Gid) != os.Getegid() {
				gid = int(st.Gid)
			}
		}
	}
	return safety.WriteFileDurableOwned(path, data, perm, uid, gid)
}
