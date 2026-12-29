// =============================================================================
// NFTBan v1.242 - single-address bans while a list is imported
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="setsync/hash_set_writes"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="One lock over every read-and-write of a hash set, and the addresses unbanned while a sync runs, so that an import in parts neither brings back an unban nor changes a ban that is just written."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package setsync

import (
	"sync"

	"github.com/google/nftables"
)

// Why this file exists. An import of single addresses (UpsertPermanentElements) is written in parts,
// and bans and unbans run between the parts. The import works with the list it has read at its start,
// so it must be told which of its addresses were unbanned since then.

// hashWriteMu is held from the read of an element, or of the unban notes, to the commit. It is held for
// one ban, one unban or one part of an import, never for a whole import. Lock order: the write section
// (BeginWrite) first.
var hashWriteMu sync.Mutex

// unbanNotes are the addresses deleted from a hash set while a sync runs. Guarded by hashWriteMu.
var unbanNotes struct {
	syncs int
	gone  map[string]struct{}
}

func noteKey(set *nftables.Set, key []byte) string { return set.Name + "\x00" + string(key) }

// CollectUnbans starts to note the deleted addresses until the returned function is called. A sync
// calls it before it reads the stored bans: an address that was unbanned after that is not imported.
func CollectUnbans() (end func()) {
	hashWriteMu.Lock()
	defer hashWriteMu.Unlock()
	if unbanNotes.syncs == 0 {
		unbanNotes.gone = map[string]struct{}{}
	}
	unbanNotes.syncs++
	return sync.OnceFunc(func() {
		hashWriteMu.Lock()
		defer hashWriteMu.Unlock()
		if unbanNotes.syncs--; unbanNotes.syncs == 0 {
			unbanNotes.gone = nil
		}
	})
}

// noteUnbanned records deleted elements, those that were not in the set too: an import may still have
// them in its list. The caller holds hashWriteMu.
func noteUnbanned(set *nftables.Set, els []nftables.SetElement) {
	if unbanNotes.syncs == 0 {
		return
	}
	for _, e := range els {
		unbanNotes.gone[noteKey(set, e.Key)] = struct{}{}
	}
}

// withoutUnbanned returns keys without the noted ones. The caller holds hashWriteMu.
func withoutUnbanned(set *nftables.Set, keys [][]byte) [][]byte {
	if len(unbanNotes.gone) == 0 {
		return keys
	}
	out := make([][]byte, 0, len(keys))
	for _, k := range keys {
		if _, gone := unbanNotes.gone[noteKey(set, k)]; !gone {
			out = append(out, k)
		}
	}
	return out
}
