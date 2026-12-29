// =============================================================================
// NFTBan - NFTables Manager - Batch element operations, CIDR support, and timeouts
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nft"
// meta:type="package"
// meta:version="1.41.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Batch element operations, CIDR support, and timeouts"
// meta:depends="github.com/google/nftables"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================

package setsync

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/google/nftables"
	"github.com/itcmsgr/nftban/internal/safety"
	"golang.org/x/sys/unix"
)

// addSetElementsBatch adds a single batch of IPs or CIDRs
func (m *NFTManager) addSetElementsBatch(set *nftables.Set, ips []string) error {
	release, err := BeginWrite()
	if err != nil {
		return err
	}
	defer release()

	// INV-NFT-TX-01: private connection, owned for this transaction only.
	conn, errTx := m.txConn()
	if errTx != nil {
		return errTx
	}
	elements := make([]nftables.SetElement, 0, len(ips)*2) // Pre-allocate (*2 for CIDR ranges)
	for _, ipStr := range ips {
		var key []byte

		// Check if this is a CIDR range or single IP
		if strings.Contains(ipStr, "/") {
			// CIDR notation - parse as network
			_, ipNet, err := net.ParseCIDR(ipStr)
			if err != nil {
				return fmt.Errorf("invalid CIDR: %s (%w)", ipStr, err)
			}

			// For interval sets, use the network address
			if set.KeyType == nftables.TypeIPAddr {
				// IPv4 CIDR
				if ipNet.IP.To4() == nil {
					return fmt.Errorf("CIDR %s is not IPv4", ipStr)
				}
				key = ipNet.IP.To4()
			} else {
				// IPv6 CIDR
				if ipNet.IP.To4() != nil {
					return fmt.Errorf("CIDR %s is not IPv6", ipStr)
				}
				key = ipNet.IP.To16()
			}

			// Add CIDR with mask
			elements = append(elements, nftables.SetElement{
				Key:         key,
				IntervalEnd: false,
			})

			// Calculate and add the interval end (broadcast address)
			broadcastIP := make(net.IP, len(ipNet.IP))
			copy(broadcastIP, ipNet.IP)
			for i := range broadcastIP {
				broadcastIP[i] |= ^ipNet.Mask[i]
			}

			var endKey []byte
			if set.KeyType == nftables.TypeIPAddr {
				endKey = broadcastIP.To4()
			} else {
				endKey = broadcastIP.To16()
			}

			// Increment by 1 for interval end
			for i := len(endKey) - 1; i >= 0; i-- {
				endKey[i]++
				if endKey[i] != 0 {
					break
				}
			}

			elements = append(elements, nftables.SetElement{
				Key:         endKey,
				IntervalEnd: true,
			})
		} else {
			// Single IP
			ip := net.ParseIP(ipStr)
			if ip == nil {
				return fmt.Errorf("invalid IP: %s", ipStr)
			}

			// Convert to appropriate format
			if set.KeyType == nftables.TypeIPAddr {
				// IPv4 - use To4()
				ip = ip.To4()
				if ip == nil {
					return fmt.Errorf("IP %s is not IPv4", ipStr)
				}
			} else {
				// IPv6 - use To16()
				ip = ip.To16()
				if ip == nil {
					return fmt.Errorf("IP %s is not IPv6", ipStr)
				}
			}

			elements = append(elements, nftables.SetElement{
				Key: ip,
			})
		}
	}

	if err := conn.SetAddElements(set, elements); err != nil {
		return fmt.Errorf("failed to add elements: %w", err)
	}

	if err := conn.Flush(); err != nil {
		return fmt.Errorf("failed to flush add elements: %w", err)
	}

	return nil
}

// AddIPWithTimeout adds a single IP to a set with optional timeout
// If timeout is 0, IP is added permanently
// If timeout > 0, IP will auto-expire after the specified duration
//
// IMPORTANT: For interval sets, uses nft CLI to avoid corrupted ranges.
// The netlink library doesn't properly handle interval markers for single IPs,
// which can cause corrupted ranges like "1.2.3.4-255.255.255.255".
func (m *NFTManager) AddIPWithTimeout(set *nftables.Set, ipStr string, timeout time.Duration) error {
	if timeout < 0 {
		return fmt.Errorf("%s: invalid timeout %s", ipStr, timeout) // v1.242: it was written as permanent
	}
	if timeout > 0 {
		var err error
		if set, err = m.setForTimed(set); err != nil {
			return err
		}
	}
	if isWhitelistSet(set) {
		return m.addWhitelistElement(set, ipStr, timeout) // v1.241: never through nft's auto-merge
	}
	if isBanRangeSet(set) {
		return m.addBanSpan(set, ipStr, timeout) // v1.242: the same for network bans
	}
	release, err := BeginWrite()
	if err != nil {
		return err
	}
	defer release()

	// INV-NFT-TX-01: private connection, owned for this transaction only.
	conn, errTx := m.txConn()
	if errTx != nil {
		return errTx
	}
	// Try parsing as single IP first
	ip := net.ParseIP(ipStr)

	// If single IP parsing fails, try CIDR notation
	var isCIDR bool
	if ip == nil {
		_, cidrNet, err := net.ParseCIDR(ipStr)
		if err != nil {
			return fmt.Errorf("invalid IP or CIDR: %s", ipStr)
		}
		// CIDR parsed successfully - extract base IP for validation
		ip = cidrNet.IP
		isCIDR = true
	}

	// Validate IP type matches set type
	if set.KeyType == nftables.TypeIPAddr {
		if ip.To4() == nil {
			return fmt.Errorf("IP %s is not IPv4", ipStr)
		}
	} else {
		if ip.To4() != nil {
			return fmt.Errorf("IP %s is not IPv6", ipStr)
		}
	}

	// For interval sets OR CIDR ranges, use nft CLI
	// The netlink library doesn't properly handle interval markers for single IPs
	// CIDR ranges require interval sets and must use CLI
	if set.Interval || isCIDR {
		return m.addIPWithTimeoutCLI(set, ipStr, timeout)
	}

	// Non-interval sets: use netlink directly
	hashWriteMu.Lock() // v1.242: no other ban, unban or part of an import between the read and the write
	defer hashWriteMu.Unlock()
	var key []byte
	if set.KeyType == nftables.TypeIPAddr {
		key = ip.To4()
	} else {
		key = ip.To16()
	}

	element := nftables.SetElement{
		Key: key,
	}

	// Add timeout if specified
	if timeout > 0 {
		element.Timeout = timeout
	}

	// v1.235 audit H11: a PERMANENT add over an existing timed element must drop the timeout.
	// A plain add of an existing element is a no-op in the kernel (measured lab4: the old
	// timeout stays, so the "permanent" ban expired). Replace it in ONE transaction (delete +
	// add, the IP is never absent); if the element does not exist, the plain add below runs.
	if timeout == 0 {
		swap, err := m.txConn() // INV-NFT-TX-01: its own private transaction
		if err != nil {
			return err
		}
		if err := swap.SetDeleteElements(set, []nftables.SetElement{{Key: key}}); err != nil {
			return fmt.Errorf("failed to queue element replace: %w", err)
		}
		if err := swap.SetAddElements(set, []nftables.SetElement{element}); err != nil {
			return fmt.Errorf("failed to queue element replace: %w", err)
		}
		err = swap.Flush()
		if err == nil {
			return nil
		}
		if !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("failed to replace element: %w", err)
		}
		// Not present: fall through to the plain add.
	}

	// v1.239 BUG-BAN-LATER-SHORTER-BAN-SHORTENS-EXISTING-LONGER-BAN (owner rule 2026-11-30): a
	// TIMED add over an existing element keeps the LATER expiry. A plain add of an existing
	// element with a timeout replaces its timeout on the fleet kernels (measured v1.238.4: a
	// 24 h BotScan ban followed by a 1 h ban was gone after 1 h), so it must not be sent when it
	// would shorten the ban. Permanent element -> unchanged; remaining >= requested -> unchanged;
	// remaining < requested -> extended (delete + add in ONE transaction, the IP is never absent).
	if timeout > 0 {
		// v1.242: only this element is read. The read of the whole set took 0.14 s with 20000 bans.
		current, err := m.lookupHashElement(set, key)
		if err != nil {
			return fmt.Errorf("failed to read %s before timed add: %w", set.Name, err)
		}
		switch planTimedAdd(current, key, timeout) {
		case timedAddKeep:
			return nil
		case timedAddExtend:
			swap, err := m.txConn() // INV-NFT-TX-01: its own private transaction
			if err != nil {
				return err
			}
			if err := swap.SetDeleteElements(set, []nftables.SetElement{{Key: key}}); err != nil {
				return fmt.Errorf("failed to queue element extend: %w", err)
			}
			if err := swap.SetAddElements(set, []nftables.SetElement{element}); err != nil {
				return fmt.Errorf("failed to queue element extend: %w", err)
			}
			err = swap.Flush()
			if err == nil {
				return nil
			}
			if !errors.Is(err, os.ErrNotExist) {
				return fmt.Errorf("failed to extend element: %w", err)
			}
			// Expired between the read and the commit: fall through to the plain add.
		}
	}

	if err := conn.SetAddElements(set, []nftables.SetElement{element}); err != nil {
		return fmt.Errorf("failed to add element: %w", err)
	}

	if err := conn.Flush(); err != nil {
		// Ignore EEXIST errors - element already in set
		if !errors.Is(err, os.ErrExist) {
			return fmt.Errorf("failed to flush: %w", err)
		}
		// Element already exists - not an error
	}

	return nil
}

// setForTimed returns set for the write of a timed element. A caller can hold a set from before a
// rebuild, so the live one decides whether it takes a time.
func (m *NFTManager) setForTimed(set *nftables.Set) (*nftables.Set, error) {
	if set.HasTimeout {
		return set, nil
	}
	live, err := m.FindSetInTable(set.Table, set.Name)
	if err != nil {
		return nil, err
	}
	if live == nil || !live.HasTimeout {
		return nil, errNoTimeoutSupport(set)
	}
	return live, nil
}

// errNoTimeoutSupport refuses a timed element for a set without the timeout flag (v1.242): the library
// would leave out the time without an error, and the ban would be permanent.
func errNoTimeoutSupport(set *nftables.Set) error {
	return fmt.Errorf("%s: the live set has no timeout support, a timed ban would become permanent; run 'nftban firewall rebuild'", set.Name)
}

// timedAddAction is what a timed add does to an element that may already be in the set.
type timedAddAction int

const (
	timedAddNew    timedAddAction = iota // absent: plain add with the requested timeout
	timedAddKeep                         // permanent, or its remaining time >= requested: unchanged
	timedAddExtend                       // remaining time < requested: replace with the requested timeout
)

// planTimedAdd decides a timed add of key (timeout > 0) against the element the set holds for it, if any:
// the later expiry wins and a permanent element is never given a timeout. Pure (unit-tested).
func planTimedAdd(current []nftables.SetElement, key []byte, timeout time.Duration) timedAddAction {
	for _, e := range current {
		if e.IntervalEnd || !bytes.Equal(e.Key, key) {
			continue
		}
		if e.Timeout == 0 && e.Expires == 0 {
			return timedAddKeep // permanent
		}
		if e.Expires >= timeout {
			return timedAddKeep
		}
		return timedAddExtend
	}
	return timedAddNew
}

// upsertConn is the subset of *nftables.Conn the permanent upsert commit uses, so its
// single-transaction semantics are unit-testable with a recording fake (no kernel, no root).
type upsertConn interface {
	SetDeleteElements(s *nftables.Set, vals []nftables.SetElement) error
	SetAddElements(s *nftables.Set, vals []nftables.SetElement) error
	Flush() error
}

// upsertMaxCommits bounds UpsertPermanentElements: every element is written at most twice, the second
// time when the verification read shows that another writer changed it meanwhile.
const upsertMaxCommits = 2

// upsertPart is how many elements one transaction of UpsertPermanentElements writes (v1.242). A
// transaction is one netlink send, and the kernel refuses a send that is larger than the send buffer of
// the socket (EMSGSIZE; 212992 bytes by default). A part of 1000 IPv6 addresses that are all replaced
// has 56 KB. All in one transaction failed from 13245 new IPv4 and 7584 new IPv6 addresses.
const upsertPart = replaceAddBatch

// planPermanentUpsert compares the wanted canonical keys with the set's current elements:
// absent -> add; present WITH a timeout -> replace (audit H11: a plain add keeps the timeout);
// present and permanent -> unchanged. Pure, so the decision is unit-tested on its own.
func planPermanentUpsert(current []nftables.SetElement, want [][]byte) (add, replace [][]byte, unchanged int) {
	timed := make(map[string]bool, len(current))
	for _, e := range current {
		if e.IntervalEnd {
			continue
		}
		timed[string(e.Key)] = e.Timeout > 0 || e.Expires > 0
	}
	for _, k := range want {
		isTimed, present := timed[string(k)]
		switch {
		case !present:
			add = append(add, k)
		case isTimed:
			replace = append(replace, k)
		default:
			unchanged++
		}
	}
	return add, replace, unchanged
}

// commitPermanentUpsert applies one part of a plan in ONE transaction on conn: the timed elements are
// deleted and every add/replace key is added permanent, all queued in replaceAddBatch batches
// (queueInBatches, shared with ReplaceSetElements) and committed by a single Flush. The kernel
// applies all of it or none of it: a replaced element is never absent.
func commitPermanentUpsert(conn upsertConn, set *nftables.Set, add, replace [][]byte) error {
	els := func(keys [][]byte) []nftables.SetElement {
		out := make([]nftables.SetElement, len(keys))
		for i, k := range keys {
			out[i] = nftables.SetElement{Key: k}
		}
		return out
	}
	if start, end, err := queueInBatches(set, els(replace), conn.SetDeleteElements); err != nil {
		return fmt.Errorf("upsert %s: queue delete batch [%d:%d]: %w", set.Name, start, end, err)
	}
	if start, end, err := queueInBatches(set, els(append(append([][]byte{}, replace...), add...)), conn.SetAddElements); err != nil {
		return fmt.Errorf("upsert %s: queue add batch [%d:%d]: %w", set.Name, start, end, err)
	}
	if err := conn.Flush(); err != nil {
		return fmt.Errorf("upsert %s: commit transaction: %w", set.Name, err)
	}
	return nil
}

// UpsertPermanentElements makes every single IP in values a PERMANENT element of the hash set,
// keeping every OTHER element (it is additive: unlike ReplaceSetElements it never flushes the
// set, so runtime timed and kernel-only bans survive). v1.236 safety lane stage 1: it replaces the
// sync's per-IP AddIPWithTimeout(ip, 0) loop (2-3 transactions per IP; ~3200 bans took 15-30 s).
//
// Rules shared with ReplaceSetElements: hashSetIsV4 (interval sets refused, family from KeyType)
// and canonicalHashKey; batching via queueInBatches. Per element, the effect equals
// AddIPWithTimeout(ip, 0): absent -> added; timed -> replaced in the same transaction (H11);
// permanent -> unchanged.
//
// A plan is written in parts of upsertPart elements, the replaced ones first, each part in its own
// transaction and write section (commitPermanentUpsert; v1.242, before that all in one, which a large
// list did not fit). Bans, unbans and a rebuild run between the parts. A verification read follows. If
// another writer changed wanted elements meanwhile (a timed ban added after our read, an expiry), one
// corrective round is written; durable blacklist.d intent wins over a concurrent timed ban. A part the
// kernel rejects (ENOENT: a timed element expired before the commit; EEXIST) applied NOTHING, so it is
// re-planned from a fresh read within the same bound. An address unbanned since the sync began
// (CollectUnbans) is left out.
//
// A part that fails for another reason applied nothing either; what was in the set stays, the parts
// before and after it are loaded, and the error says how many are missing. The next call reads the set
// and adds what is missing.
//
// Accounting follows ACKNOWLEDGED commits only, each key counted once, so a retry never counts
// twice. Converged reports whether the final read, or a lookup of what it did not show (confirmUnseen),
// found every wanted key present and permanent; Converged=false with a nil error means "applied, not
// verified converged" (another writer kept changing them).
func (m *NFTManager) UpsertPermanentElements(set *nftables.Set, values []string) (*SyncStats, error) {
	st, err := upsertPermanentElements(set, values,
		func() (setReader, error) { return m.readConn() },
		func() (upsertConn, error) { return m.txConn() })
	if err != nil || st.Converged {
		return st, err
	}
	started := time.Now()
	if conn, derr := m.lookupConn(); derr == nil {
		confirmUnseen(set, st, func(key []byte) ([]nftables.SetElement, error) { return lookupElementOn(conn, set, key) })
		_ = conn.Close()
	}
	st.unseen = nil
	st.Duration += time.Since(started)
	return st, nil
}

// confirmUnseen asks the kernel for each address that the final read did not show as permanent. The
// kernel gives a set out in parts and goes on by position: when an element is removed between two parts
// (an unban, a ban that ends), a read leaves out elements that are there, and not every kernel marks
// such a read as interrupted. 'nftban sync' then reported a complete import as partial (v1.242). The
// first address that is not permanent ends the pass, and one that cannot be looked up counts as not
// verified. An address unbanned since the sync began is not missing.
func confirmUnseen(set *nftables.Set, st *SyncStats, lookup func(key []byte) ([]nftables.SetElement, error)) {
	for _, k := range st.unseen {
		els, err := lookup(k)
		if err != nil {
			return
		}
		if len(els) == 1 && els[0].Timeout == 0 && els[0].Expires == 0 {
			continue
		}
		hashWriteMu.Lock()
		still := withoutUnbanned(set, [][]byte{k})
		hashWriteMu.Unlock()
		if len(still) > 0 {
			return
		}
		st.IPsUnbanned++
	}
	st.Converged = true
}

// setReader is the subset of *nftables.Conn the upsert reads with (unit-testable).
type setReader interface {
	GetSetElements(s *nftables.Set) ([]nftables.SetElement, error)
}

func upsertPermanentElements(set *nftables.Set, values []string,
	read func() (setReader, error), tx func() (upsertConn, error)) (*SyncStats, error) {
	started := time.Now()
	stats := &SyncStats{SetName: set.Name, TotalDesired: len(values)}
	done := func(err error) (*SyncStats, error) {
		stats.Error = err
		stats.Duration = time.Since(started)
		return stats, err
	}
	isV4, err := hashSetIsV4(set)
	if err != nil {
		return done(fmt.Errorf("upsert %s: %w", set.Name, err))
	}
	want := make([][]byte, 0, len(values))
	seen := make(map[string]struct{}, len(values))
	for _, v := range values {
		key, kerr := canonicalHashKey(strings.TrimSpace(v), isV4)
		if kerr != nil {
			stats.IPsInvalid++
			continue
		}
		if _, dup := seen[string(key)]; dup {
			continue
		}
		seen[string(key)] = struct{}{}
		want = append(want, key)
	}

	counted := make(map[string]struct{}, len(want)) // keys already counted as Added/Replaced
	count := func(keys [][]byte, n *int) {
		for _, k := range keys {
			if _, c := counted[string(k)]; !c {
				counted[string(k)] = struct{}{}
				*n++
			}
		}
	}
	for round := 0; ; round++ {
		rconn, err := read()
		if err != nil {
			return done(err)
		}
		current, err := rconn.GetSetElements(set)
		if err != nil {
			return done(fmt.Errorf("upsert %s: read set: %w", set.Name, err))
		}
		hashWriteMu.Lock()
		still := withoutUnbanned(set, want)
		hashWriteMu.Unlock()
		stats.IPsUnbanned, want = stats.IPsUnbanned+len(want)-len(still), still
		add, replace, unchanged := planPermanentUpsert(current, want)
		if round == 0 {
			stats.TotalCurrent = len(current)
			stats.IPsUnchanged = unchanged
		}
		if len(add)+len(replace) == 0 {
			stats.Converged = true
			return done(nil)
		}
		if round == upsertMaxCommits {
			stats.unseen = append(add, replace...)
			return done(nil) // applied what the kernel acknowledged; not verified converged
		}
		missing, firstErr := 0, error(nil)
		for len(add)+len(replace) > 0 {
			r := min(len(replace), upsertPart)
			a := min(len(add), upsertPart-r)
			failed, err := writeUpsertPart(set, add[:a], replace[:r], tx, func(add, replace [][]byte) {
				count(add, &stats.IPsAdded)
				count(replace, &stats.IPsReplaced)
			})
			add, replace = add[a:], replace[r:]
			if errors.Is(err, errUpsertStopped) {
				return done(fmt.Errorf("%w; %d addresses not written", err, failed+missing+len(add)+len(replace)))
			}
			if err != nil && firstErr == nil {
				firstErr = err
			}
			missing += failed
		}
		if firstErr != nil {
			return done(fmt.Errorf("%w; %d addresses not written", firstErr, missing))
		}
	}
}

// errUpsertStopped: no transaction can be opened now (write gate, a rebuild holds the boundary).
var errUpsertStopped = errors.New("import stopped")

// writeUpsertPart writes one part in its own write section and reports what the kernel acknowledged.
// failed is the number of elements it could not write; a part rejected with ENOENT or EEXIST is not
// failed, the next round plans it again. A part that is still too large for the send buffer of this
// host is halved.
func writeUpsertPart(set *nftables.Set, add, replace [][]byte, tx func() (upsertConn, error),
	written func(add, replace [][]byte)) (failed int, err error) {
	err = func() error {
		release, err := BeginWrite()
		if err != nil {
			return fmt.Errorf("upsert %s: %w: %w", set.Name, errUpsertStopped, err)
		}
		defer release()
		hashWriteMu.Lock()
		defer hashWriteMu.Unlock()
		add, replace = withoutUnbanned(set, add), withoutUnbanned(set, replace)
		if len(add)+len(replace) == 0 {
			return nil
		}
		conn, err := tx()
		if err != nil {
			return fmt.Errorf("upsert %s: %w: %w", set.Name, errUpsertStopped, err)
		}
		return commitPermanentUpsert(conn, set, add, replace)
	}()
	switch n := len(add) + len(replace); {
	case err == nil:
		written(add, replace)
		return 0, nil
	case errors.Is(err, os.ErrNotExist) || errors.Is(err, os.ErrExist):
		return 0, nil
	case errors.Is(err, unix.EMSGSIZE) && n > 1:
		a, r := (len(add)+1)/2, len(replace)/2
		f1, err1 := writeUpsertPart(set, add[:a], replace[:r], tx, written)
		if errors.Is(err1, errUpsertStopped) {
			return n, err1
		}
		f2, err2 := writeUpsertPart(set, add[a:], replace[r:], tx, written)
		if err1 == nil {
			err1 = err2
		}
		return f1 + f2, err1
	default:
		return n, err
	}
}

// addIPWithTimeoutCLI adds a single IP to an interval set using nft CLI
// This avoids the corrupted interval range bug in netlink library
func (m *NFTManager) addIPWithTimeoutCLI(set *nftables.Set, ipStr string, timeout time.Duration) error {
	// Determine table family
	family := nftFamily(set.Table.Family == nftables.TableFamilyIPv4)

	// Build element string with optional timeout
	var elementStr string
	if timeout > 0 {
		// Format: { IP timeout Xs }
		elementStr = fmt.Sprintf("{ %s timeout %ds }", ipStr, int(timeout.Seconds()))
	} else {
		elementStr = fmt.Sprintf("{ %s }", ipStr)
	}

	// v1.235 audit H11: a PERMANENT add must drop the timeout of an existing element (a plain
	// add keeps it). ONE `nft -f` transaction: delete + add (never absent in between). If the
	// IP is not its own element (absent, or covered by a range in this interval set) the
	// transaction fails as not-existing and the plain add below keeps today's behaviour.
	if timeout == 0 {
		script := fmt.Sprintf("delete element %s %s %s %s\nadd element %s %s %s %s\n",
			family, set.Table.Name, set.Name, elementStr, family, set.Table.Name, set.Name, elementStr)
		tmp, err := os.CreateTemp(scriptTempDir, "nftban-elemrepl-*.nft")
		if err != nil {
			return fmt.Errorf("failed to create temp file: %w", err)
		}
		defer func() { _ = os.Remove(tmp.Name()) }()
		if _, err := tmp.WriteString(script); err != nil {
			_ = tmp.Close()
			return fmt.Errorf("failed to write element-replace script: %w", err)
		}
		if err := tmp.Close(); err != nil {
			return fmt.Errorf("failed to close temp file: %w", err)
		}
		out, err := runNftFile(tmp.Name())
		if err == nil {
			return nil
		}
		if !isIgnorableNftError(string(out), ErrElementNotExist, ErrNoSuchFile) {
			return fmt.Errorf("failed to replace element %s in %s: %w: %s", ipStr, set.Name, err, out)
		}
	}

	// Use centralized add element (ignores interval overlaps and file exists)
	return nftAddElement(family, set.Table.Name, set.Name, elementStr)
}

// DeleteSetElements removes IPs from a set (batch operation)
func (m *NFTManager) DeleteSetElements(set *nftables.Set, ips []string) error {
	if isWhitelistSet(set) {
		return m.deleteWhitelistElements(set, ips) // v1.241: neighbours keep their own lifetime
	}
	if isBanRangeSet(set) {
		if err := m.cutBanTokens(set, ips); !errors.Is(err, os.ErrNotExist) { // v1.242: the same
			return err
		}
		return nil // the batch delete has never reported an absent element
	}
	release, err := BeginWrite()
	if err != nil {
		return err
	}
	defer release()

	// INV-NFT-TX-01: private connection, owned for this transaction only.
	conn, errTx := m.txConn()
	if errTx != nil {
		return errTx
	}
	if len(ips) == 0 {
		return nil
	}

	// Check if any IPs are CIDRs - if so, use CLI method
	hasCIDR := false
	for _, ipStr := range ips {
		if strings.Contains(ipStr, "/") {
			hasCIDR = true
			break
		}
	}

	// For interval sets or CIDR ranges, use nft CLI
	if set.Interval || hasCIDR {
		return m.deleteSetElementsCLI(set, ips)
	}

	elements := make([]nftables.SetElement, 0, len(ips)) // Pre-allocate
	for _, ipStr := range ips {
		ip := net.ParseIP(ipStr)
		if ip == nil {
			return fmt.Errorf("invalid IP: %s", ipStr)
		}

		// Convert to appropriate format
		if set.KeyType == nftables.TypeIPAddr {
			// IPv4
			ip = ip.To4()
			if ip == nil {
				return fmt.Errorf("IP %s is not IPv4", ipStr)
			}
		} else {
			// IPv6
			ip = ip.To16()
			if ip == nil {
				return fmt.Errorf("IP %s is not IPv6", ipStr)
			}
		}

		elements = append(elements, nftables.SetElement{
			Key: ip,
		})
	}

	if err := conn.SetDeleteElements(set, elements); err != nil {
		return fmt.Errorf("failed to delete elements: %w", err)
	}

	hashWriteMu.Lock()
	defer hashWriteMu.Unlock()
	err = conn.Flush()
	if err == nil || errors.Is(err, os.ErrNotExist) {
		noteUnbanned(set, elements) // v1.242: an import that runs now must not bring them back
	}
	if err != nil {
		return fmt.Errorf("failed to flush delete elements: %w", err)
	}

	return nil
}

// errNilTable (v1.239) is returned when a set helper is given a nil table: a family
// whose table init failed (e.g. IPv6 disabled in the kernel) must degrade with an
// error instead of panicking in conn.GetSets(nil).
func errNilTable(setName string) error {
	return fmt.Errorf("set %s: table not initialized (nil table)", setName)
}

// GetPortSet retrieves an existing port set without creating it
// Returns nil, nil if the set doesn't exist (not an error - idempotent behavior)
// Port sets use TypeInetService (uint16) for port numbers
func (m *NFTManager) GetPortSet(table *nftables.Table, setName string) (*nftables.Set, error) {
	if table == nil {
		return nil, errNilTable(setName)
	}
	// INV-NFT-TX-01: private connection, owned for this transaction only (read-only).
	conn, errTx := m.readConn()
	if errTx != nil {
		return nil, errTx
	}
	sets, err := conn.GetSets(table)
	if err != nil {
		return nil, fmt.Errorf("failed to list sets: %w", err)
	}

	for _, set := range sets {
		if set.Name == setName {
			return set, nil
		}
	}

	// Set doesn't exist - return nil without error (idempotent)
	return nil, nil
}

// GetOrCreatePortSet creates or gets an existing port set for TCP or UDP
// Port sets use TypeInetService (uint16) for port numbers
func (m *NFTManager) GetOrCreatePortSet(table *nftables.Table, setName string) (*nftables.Set, error) {
	if table == nil {
		return nil, errNilTable(setName)
	}
	release, err := BeginWrite()
	if err != nil {
		return nil, err
	}
	defer release()

	// INV-NFT-TX-01: private connection, owned for this transaction only.
	conn, errTx := m.txConn()
	if errTx != nil {
		return nil, errTx
	}
	// Try to get existing set
	sets, err := conn.GetSets(table)
	if err != nil {
		return nil, fmt.Errorf("failed to list sets: %w", err)
	}

	for _, set := range sets {
		if set.Name == setName {
			return set, nil
		}
	}

	// Create new port set (uint16 for port numbers)
	set := &nftables.Set{
		Table:   table,
		Name:    setName,
		KeyType: nftables.TypeInetService, // uint16 for ports
	}

	if err := conn.AddSet(set, nil); err != nil {
		return nil, fmt.Errorf("failed to add port set: %w", err)
	}

	if err := conn.Flush(); err != nil {
		return nil, fmt.Errorf("failed to create port set: %w", err)
	}

	return set, nil
}

// AddPortElements adds port numbers to a port set
func (m *NFTManager) AddPortElements(set *nftables.Set, ports []int) error {
	release, err := BeginWrite()
	if err != nil {
		return err
	}
	defer release()

	// INV-NFT-TX-01: private connection, owned for this transaction only.
	conn, errTx := m.txConn()
	if errTx != nil {
		return errTx
	}
	if len(ports) == 0 {
		return nil
	}

	elements := make([]nftables.SetElement, 0, len(ports)) // Pre-allocate
	for _, port := range ports {
		// Validate port range
		if port < 1 || port > 65535 {
			return fmt.Errorf("invalid port number: %d (must be 1-65535)", port)
		}

		// Port numbers are uint16 in big-endian format
		portBytes := []byte{byte(port >> 8), byte(port & 0xff)}
		elements = append(elements, nftables.SetElement{
			Key: portBytes,
		})
	}

	if err := conn.SetAddElements(set, elements); err != nil {
		return fmt.Errorf("failed to add port elements: %w", err)
	}

	if err := conn.Flush(); err != nil {
		return fmt.Errorf("failed to flush port elements: %w", err)
	}

	return nil
}

// DeletePortElements removes port numbers from a port set
// Returns nil for "no such file" errors (idempotent - element already doesn't exist)
func (m *NFTManager) DeletePortElements(set *nftables.Set, ports []int) error {
	release, err := BeginWrite()
	if err != nil {
		return err
	}
	defer release()

	// INV-NFT-TX-01: private connection, owned for this transaction only.
	conn, errTx := m.txConn()
	if errTx != nil {
		return errTx
	}
	if len(ports) == 0 {
		return nil
	}

	elements := make([]nftables.SetElement, 0, len(ports)) // Pre-allocate
	for _, port := range ports {
		// Port numbers are uint16 in big-endian format
		portBytes := []byte{byte(port >> 8), byte(port & 0xff)}
		elements = append(elements, nftables.SetElement{
			Key: portBytes,
		})
	}

	if err := conn.SetDeleteElements(set, elements); err != nil {
		return fmt.Errorf("failed to delete port elements: %w", err)
	}

	if err := conn.Flush(); err != nil {
		// Tolerate ENOENT errors - element already doesn't exist (idempotent)
		if errors.Is(err, os.ErrNotExist) {
			return nil // Idempotent: element already gone
		}
		return fmt.Errorf("failed to flush port delete: %w", err)
	}

	return nil
}

// AddCIDRElements adds CIDR ranges to an interval set (batch operation with chunking)
// Uses nft command-line tool with a temporary file to avoid argument list limits
// Automatically canonicalizes and merges overlapping CIDRs before loading
func (m *NFTManager) AddCIDRElements(set *nftables.Set, cidrs []string) error {
	_, err := m.AddCIDRElementsWithStats(set, cidrs)
	return err
}

// DeleteSetElementExact removes one element; an element that is not in the set is
// os.ErrNotExist (v1.236 F7, the unban path). Interval sets and CIDRs go through the nft CLI
// without the bulk path's "ignore not found".
func (m *NFTManager) DeleteSetElementExact(set *nftables.Set, element string) error {
	if !set.Interval && !strings.Contains(element, "/") {
		return m.DeleteSetElements(set, []string{element})
	}
	if isBanRangeSet(set) {
		return m.cutBanTokens(set, []string{element})
	}
	return nftDeleteElementExact(nftFamily(set.Table.Family == nftables.TableFamilyIPv4), set.Table.Name, set.Name, element)
}

// DeleteAddressUncovered removes one address from an interval ban set when it is an element of its
// own; an address that is absent, or that a range covers, is os.ErrNotExist. The nft program does
// not refuse to delete an address inside a range of an auto-merge set, it cuts it out (v1.241).
// It reads the one element with nft: a netlink dump of a large set takes seconds, and the caller
// holds the ban lock.
func (m *NFTManager) DeleteAddressUncovered(set *nftables.Set, ip string) error {
	v4 := set.Table.Family == nftables.TableFamilyIPv4
	out, err := runNft("-n", "get", "element", nftFamily(v4), set.Table.Name, set.Name, "{ "+ip+" }")
	if err != nil {
		if isIgnorableNftError(string(out), ErrElementNotExist, ErrNoSuchFile) {
			return os.ErrNotExist
		}
		return err
	}
	spans, err := nftElementSpans(string(out), v4)
	if err != nil {
		return fmt.Errorf("%s: %w", set.Name, err)
	}
	for _, s := range spans {
		if s.from != s.to {
			return os.ErrNotExist
		}
	}
	return m.DeleteSetElementExact(set, ip)
}

// nftElementSpans reads the elements of an nft set listing ("elements = { a, b/n, c-d timeout … }").
func nftElementSpans(listing string, v4 bool) ([]wlSpan, error) {
	spans, err := nftTimedSpans(listing, v4, time.Now())
	for i := range spans {
		spans[i].expires = time.Time{}
	}
	return spans, err
}

// nftTimedSpans is nftElementSpans with the end of the timed elements, counted from now.
func nftTimedSpans(listing string, v4 bool, now time.Time) (spans []wlSpan, err error) {
	err = scanTimedSpans(strings.NewReader(listing), v4, now, func(s wlSpan) { spans = append(spans, s) })
	if err != nil {
		return nil, err
	}
	return spans, nil
}

// scanTimedSpans reads a listing without holding it as a whole: a ban set can have 100000 elements.
func scanTimedSpans(r io.Reader, v4 bool, now time.Time, each func(wlSpan)) error {
	br := bufio.NewReader(r)
	for {
		head, err := br.ReadSlice('{')
		if errors.Is(err, io.EOF) {
			return nil // an empty set
		}
		if err != nil {
			return err
		}
		if bytes.HasSuffix(head, []byte("elements = {")) {
			break
		}
	}
	for last := false; !last; {
		el, err := br.ReadSlice(',')
		if err != nil && !errors.Is(err, io.EOF) {
			return err
		}
		el, _, last = bytes.Cut(bytes.TrimSuffix(el, []byte(",")), []byte("}"))
		if err != nil && !last {
			return fmt.Errorf("incomplete nft listing")
		}
		fields := bytes.Fields(el) // the element, then its timeout
		if len(fields) == 0 {
			continue
		}
		s, err := parseWLSpan(string(fields[0]), v4)
		if err != nil {
			return err
		}
		if len(fields) > 1 && string(fields[1]) == "timeout" {
			// "timeout 1h expires 59m58s120ms"; right after the write without "expires".
			left, err := nftDuration(string(fields[len(fields)-1]))
			if err != nil {
				return fmt.Errorf("lifetime of %s: %w", fields[0], err)
			}
			s.expires = now.Add(left)
		}
		each(s)
	}
	return nil
}

// nftDuration reads a time of the nft program: "1d2h3m4s5ms".
func nftDuration(s string) (time.Duration, error) {
	days, rest, found := strings.Cut(s, "d")
	if !found {
		return time.ParseDuration(s)
	}
	n, err := strconv.Atoi(days)
	if err != nil {
		return 0, fmt.Errorf("invalid time %q", s)
	}
	var d time.Duration
	if rest != "" {
		if d, err = time.ParseDuration(rest); err != nil {
			return 0, err
		}
	}
	return d + time.Duration(n)*24*time.Hour, nil
}

// OpenRange removes what an interval ban set holds inside cidr, except the ranges in keep, which
// other bans still need. Only the parts that nothing else covers are cut out, in one transaction,
// so no other ban is open for a moment. The set is read again: covered is what stays blocked inside cidr because of keep, and
// anything else that stays blocked is an error (v1.241: a range held in several parts was "not in
// the set", and a range inside a kept one was cut out of it).
func (m *NFTManager) OpenRange(set *nftables.Set, cidr string, keep []string) (removed bool, covered []string, err error) {
	v4 := set.Table.Family == nftables.TableFamilyIPv4
	target, err := parseWLSpan(cidr, v4)
	if err != nil {
		return false, nil, err
	}
	inside := func(in []wlSpan) (out []wlSpan) {
		for _, s := range in {
			if s.to.Less(target.from) || target.to.Less(s.from) {
				continue
			}
			if s.from.Less(target.from) {
				s.from = target.from
			}
			if target.to.Less(s.to) {
				s.to = target.to
			}
			out = append(out, s)
		}
		return out
	}
	var others []wlSpan
	for _, k := range keep {
		if s, perr := parseWLSpan(k, v4); perr == nil {
			others = append(others, inside([]wlSpan{s})...)
		}
	}
	others = normalizeWLSpans(others)
	read := func() (held, free []wlSpan, err error) {
		out, err := runNft("-n", "list", "set", nftFamily(v4), set.Table.Name, set.Name)
		if err != nil {
			return nil, nil, err
		}
		live, err := nftElementSpans(string(out), v4)
		if err != nil {
			return nil, nil, fmt.Errorf("%s: %w", set.Name, err)
		}
		held = inside(live)
		free = held
		for _, o := range others {
			free, _ = subtractWLSpan(free, o)
		}
		return held, free, nil
	}

	held, free, err := read()
	if err != nil {
		return false, nil, err
	}
	if len(free) > 0 {
		if err := m.cutBanSpans(set, free); err != nil && !errors.Is(err, os.ErrNotExist) {
			return false, nil, err
		}
		if held, free, err = read(); err != nil {
			return false, nil, err
		}
		if len(free) > 0 {
			return false, nil, fmt.Errorf("%s is still blocked in %s: %s (%d part(s)); nftban sync loads the set again from the stored bans", cidr, set.Name, free[0], len(free))
		}
		removed = true
	}
	for _, s := range held {
		covered = append(covered, s.String())
	}
	return removed, covered, nil
}

// AddCIDRElementsWithStats adds CIDR elements to an interval set and returns merge statistics
func (m *NFTManager) AddCIDRElementsWithStats(set *nftables.Set, cidrs []string) (*MergeStats, error) {
	if len(cidrs) == 0 {
		return &MergeStats{}, nil
	}

	// Determine table family
	var family string
	switch set.Table.Family {
	case nftables.TableFamilyIPv4:
		family = "ip"
	case nftables.TableFamilyIPv6:
		family = "ip6"
	default:
		return nil, fmt.Errorf("unsupported table family: %v", set.Table.Family)
	}

	canonicalCIDRs, stats, err := CanonicalCIDRElements(cidrs)
	if err != nil {
		return nil, err
	}

	// Atomically replace the set contents: flush + add in ONE `nft -f`
	// transaction (V-NFT-SET-REFRESH-ATOMICITY). Previously this flushed via a
	// standalone `nft flush set` and repopulated in a SEPARATE `nft -f`, leaving
	// the shared blacklist_* set transiently EMPTY between transactions — the
	// F-FEED / F-GEO fail-open window where banned IPs were admitted during the
	// daily feed / weekly geoban refresh. The single-transaction replace closes
	// it; on nft failure the transaction rolls back and the prior (blocked)
	// contents are retained (fail-CLOSED).
	if err := replaceSetElementsViaFile(family, set.Table.Name, set.Name, canonicalCIDRs); err != nil {
		return nil, err
	}

	return stats, nil
}

// ReplaceCIDRUnion replaces an interval blacklist set with exactly these elements — the
// canonical durable union (CanonicalCIDRElements) plus carried elements already rendered
// as "<key> timeout <n>s" — in ONE `nft -f` transaction (v1.236, F5/F6). Unlike
// AddCIDRElementsWithStats it also runs for an empty list: the caller has established that
// the union is complete, so nothing durable left means the set keeps only what is carried.
func (m *NFTManager) ReplaceCIDRUnion(set *nftables.Set, elements []string) error {
	var family string
	switch set.Table.Family {
	case nftables.TableFamilyIPv4:
		family = "ip"
	case nftables.TableFamilyIPv6:
		family = "ip6"
	default:
		return fmt.Errorf("unsupported table family: %v", set.Table.Family)
	}
	at := time.Now()
	if isBanRangeSet(set) {
		elements = WithoutCovered(elements, family == "ip")
	}
	if err := replaceSetElementsViaFile(family, set.Table.Name, set.Name, elements); err != nil {
		return err
	}
	return m.settleRendered(set, elements, at) // v1.242: a permanent ban keeps its place when a timed one ends
}

// CanonicalCIDRElements validates, deduplicates and merges CIDRs into the element
// list an interval blacklist set receives (MergeCIDRsSafe also filters bogon and
// oversized ranges). v1.236: shared by the daemon's set replace above and the
// ruleset content renderer (internal/ruleset), so both load the same elements.
func CanonicalCIDRElements(cidrs []string) ([]string, *MergeStats, error) {
	// Step 1: Validate and deduplicate CIDRs
	inputCount := len(cidrs)
	seen := make(map[string]bool, len(cidrs))
	validCIDRs := make([]string, 0, len(cidrs)) // Pre-allocate to avoid reallocations

	// Parse and deduplicate CIDRs using standard net package
	for _, cidr := range cidrs {
		// Validate CIDR using standard library
		_, ipNet, err := net.ParseCIDR(cidr)
		if err != nil {
			// Skip invalid CIDRs
			continue
		}

		// Normalize to canonical form
		canonical := ipNet.String()
		if !seen[canonical] {
			seen[canonical] = true
			validCIDRs = append(validCIDRs, canonical)
		}
	}

	// Step 2: Merge overlapping and adjacent CIDRs using safe interval merging
	// MergeCIDRsSafe automatically filters problematic CIDRs (bogon ranges, oversized)
	canonicalCIDRs, stats, filterStats, err := MergeCIDRsSafe(validCIDRs)
	if err != nil {
		return nil, nil, fmt.Errorf("failed to merge CIDRs: %w", err)
	}

	// Log if any CIDRs were filtered (important for troubleshooting feed issues)
	if filterStats != nil && filterStats.Filtered > 0 {
		log.Printf("[SYNC] CIDR filter: removed %d problematic entries (bogon=%d, oversized=%d) from %d total",
			filterStats.Filtered, filterStats.Bogon, filterStats.TooLarge, filterStats.Total)
		// Record filter stats for metrics export
		if err := safety.RecordFilterState(filterStats.Total, filterStats.Filtered,
			filterStats.Bogon, filterStats.TooLarge, filterStats.Kept); err != nil {
			log.Printf("[SYNC] Warning: Failed to record filter state: %v", err)
		}
	}

	// Update stats to reflect total reduction (including invalid/duplicate removal)
	stats.InputCIDRs = inputCount
	if inputCount > 0 {
		stats.OverlapsMerged = inputCount - len(canonicalCIDRs)
		stats.ReductionPct = float64(stats.OverlapsMerged) / float64(inputCount) * 100.0
	}

	return canonicalCIDRs, stats, nil
}

// =============================================================================
// CONCAT SET OPERATIONS (v1.41.0 — IP + port concatenation sets)
// =============================================================================

// GetOrCreateConcatSet creates or retrieves a concat set (IP . port) for per-IP port access.
// The set type is ipv4_addr . inet_service (or ipv6_addr) with timeout flag.
func (m *NFTManager) GetOrCreateConcatSet(table *nftables.Table, setName string, ipv4 bool) (*nftables.Set, error) {
	if table == nil {
		return nil, errNilTable(setName)
	}
	release, err := BeginWrite()
	if err != nil {
		return nil, err
	}
	defer release()

	// INV-NFT-TX-01: private connection, owned for this transaction only.
	conn, errTx := m.txConn()
	if errTx != nil {
		return nil, errTx
	}
	// Try to get existing set
	sets, err := conn.GetSets(table)
	if err != nil {
		return nil, fmt.Errorf("failed to list sets: %w", err)
	}

	for _, set := range sets {
		if set.Name == setName {
			return set, nil
		}
	}

	// Create concat set: IP address . inet_service
	addrType := nftables.TypeIPAddr
	if !ipv4 {
		addrType = nftables.TypeIP6Addr
	}

	set := &nftables.Set{
		Table:      table,
		Name:       setName,
		HasTimeout: true,
		KeyType:    nftables.MustConcatSetType(addrType, nftables.TypeInetService),
	}

	if err := conn.AddSet(set, nil); err != nil {
		return nil, fmt.Errorf("failed to add concat set %s: %w", setName, err)
	}

	if err := conn.Flush(); err != nil {
		return nil, fmt.Errorf("failed to flush concat set creation: %w", err)
	}

	return set, nil
}

// AddConcatIPPort adds an IP+port element to a concat set.
// The key is concatenated as [IP bytes][port bytes (big-endian)].
func (m *NFTManager) AddConcatIPPort(set *nftables.Set, ipStr string, port int, timeout time.Duration) error {
	release, err := BeginWrite()
	if err != nil {
		return err
	}
	defer release()

	// INV-NFT-TX-01: private connection, owned for this transaction only.
	conn, errTx := m.txConn()
	if errTx != nil {
		return errTx
	}
	if port < 1 || port > 65535 {
		return fmt.Errorf("invalid port: %d", port)
	}

	ip := net.ParseIP(ipStr)
	if ip == nil {
		return fmt.Errorf("invalid IP: %s", ipStr)
	}

	// Build concat key: [IP bytes][port uint16 big-endian]
	var key []byte
	if ip4 := ip.To4(); ip4 != nil {
		// IPv4: 4 bytes IP + padding to 4-byte boundary + 2 bytes port + 2 padding
		key = make([]byte, 8) // 4 (IP) + 2 (port) + 2 (padding to align)
		copy(key[0:4], ip4)
		key[4] = byte(port >> 8)
		key[5] = byte(port & 0xff)
	} else if ip6 := ip.To16(); ip6 != nil {
		// IPv6: 16 bytes IP + 2 bytes port + 2 padding
		key = make([]byte, 20) // 16 (IP) + 2 (port) + 2 (padding)
		copy(key[0:16], ip6)
		key[16] = byte(port >> 8)
		key[17] = byte(port & 0xff)
	} else {
		return fmt.Errorf("cannot convert IP: %s", ipStr)
	}

	elem := nftables.SetElement{Key: key}
	if timeout > 0 {
		elem.Timeout = timeout
	}

	if err := conn.SetAddElements(set, []nftables.SetElement{elem}); err != nil {
		return fmt.Errorf("failed to add concat element: %w", err)
	}

	if err := conn.Flush(); err != nil {
		return fmt.Errorf("failed to flush concat element: %w", err)
	}

	return nil
}

// DeleteConcatIPPort removes an IP+port element from a concat set.
func (m *NFTManager) DeleteConcatIPPort(set *nftables.Set, ipStr string, port int) error {
	release, err := BeginWrite()
	if err != nil {
		return err
	}
	defer release()

	// INV-NFT-TX-01: private connection, owned for this transaction only.
	conn, errTx := m.txConn()
	if errTx != nil {
		return errTx
	}
	if port < 1 || port > 65535 {
		return fmt.Errorf("invalid port: %d", port)
	}

	ip := net.ParseIP(ipStr)
	if ip == nil {
		return fmt.Errorf("invalid IP: %s", ipStr)
	}

	var key []byte
	if ip4 := ip.To4(); ip4 != nil {
		key = make([]byte, 8)
		copy(key[0:4], ip4)
		key[4] = byte(port >> 8)
		key[5] = byte(port & 0xff)
	} else if ip6 := ip.To16(); ip6 != nil {
		key = make([]byte, 20)
		copy(key[0:16], ip6)
		key[16] = byte(port >> 8)
		key[17] = byte(port & 0xff)
	} else {
		return fmt.Errorf("cannot convert IP: %s", ipStr)
	}

	if err := conn.SetDeleteElements(set, []nftables.SetElement{{Key: key}}); err != nil {
		return fmt.Errorf("failed to delete concat element: %w", err)
	}

	if err := conn.Flush(); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil // Idempotent: element already gone
		}
		return fmt.Errorf("failed to flush concat delete: %w", err)
	}

	return nil
}
