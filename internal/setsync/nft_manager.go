// =============================================================================
// NFTBan - NFTables Manager - NFTManager struct, table management, and IP conversion helpers
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nft"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="NFTManager struct, table management, and IP conversion helpers"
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
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"sync"

	"github.com/google/nftables"
	"github.com/mdlayher/netlink"
)

// =============================================================================
// IPv4 Helper Functions for Range-Aware Operations
// =============================================================================

// ipv4ToUint32 converts an IPv4 address to uint32 for arithmetic operations
func ipv4ToUint32(ip net.IP) (uint32, error) {
	v4 := ip.To4()
	if v4 == nil {
		return 0, fmt.Errorf("not an IPv4 address: %v", ip)
	}
	return binary.BigEndian.Uint32(v4), nil
}

// uint32ToIPv4 converts uint32 back to an IPv4 address
func uint32ToIPv4(v uint32) net.IP {
	b := make([]byte, 4)
	binary.BigEndian.PutUint32(b, v)
	return net.IP(b)
}

// NFTManager handles nftables operations via netlink.
//
// v1.229.0 INV-NFT-TX-01 — TRANSACTION OWNERSHIP IS STRUCTURAL.
// This type deliberately holds NO *nftables.Conn. Every method obtains a
// PRIVATE connection from txConn() and owns it for exactly one
// queue -> Flush transaction.
//
// Why: a *nftables.Conn buffers queued messages in cc.messages, and Flush()
// transmits the WHOLE buffer then nils it. A second caller sharing that Conn
// finds len(messages)==0 and returns nil under the upstream comment
// "Messages were already programmed, returning nil" — so it reports success
// for a transaction it never transmitted, while its work was committed inside
// somebody else's batch. Reproduced on this tree: writer A's Flush transmitted
// [BATCH_BEGIN, NEWTABLE, NEWTABLE, BATCH_END] carrying BOTH writers' work;
// writer B then sent nothing and returned nil.
//
// A mutex would not fix it: caller B can append into caller A's buffer before
// A ever acquires the lock. Ownership must be a property of the object graph,
// not of lock discipline — hence a private Conn per transaction.
//
// This costs nothing. nftables.New() without AsLasting() is NON-LASTING: the
// library dials a fresh netlink socket inside every Flush/query and closes it
// again (conn.go netlinkConnUnderLock). Nothing was ever sharing a socket;
// only the defective buffer was shared.
type NFTManager struct {
	// cacheMu guards cachedTables ONLY. It is not a transaction lock and must
	// never be held across a Flush — transactions are isolated by ownership,
	// not by serialization.
	cacheMu      sync.RWMutex
	cachedTables map[nftables.TableFamily]*nftables.Table

	// newConn creates one private transaction connection. Production leaves it
	// nil and gets nftables.New(). It exists so the INV-NFT-TX-01 regression
	// suite can inject nftables.WithTestDial and assert on the messages each
	// transaction actually transmits — without that hook the guard could only
	// check pointer identity, and a reintroduced shared buffer would slip
	// through. Test-only injection; never set on the daemon path.
	newConn func() (*nftables.Conn, error)

	// dialLookup is newConn for the lookup of one element (element_lookup.go). Test-only.
	dialLookup func() (*netlink.Conn, error)

	// wlRange: per whitelist set, when a timed range ends (whitelist_spans.go); under wlWriteMu.
	wlRange map[string]*wlRangeState
}

// txConn returns a PRIVATE connection owning exactly one transaction.
//
// The caller must queue and Flush on the returned conn and then let it go. On
// any error path the caller simply returns: the queued messages die with the
// connection. That is the second half of the defect this fixes — the shared
// buffer had no discard API, so an early error left residue that rode into the
// NEXT writer's commit.
func (m *NFTManager) txConn() (*nftables.Conn, error) {
	if WriteGate != nil {
		if err := WriteGate(); err != nil {
			return nil, err
		}
	}
	return m.readConn()
}

// WriteGate (v1.235, owner 2026-10-10) is asked before every transaction that can change
// the kernel (txConn) and before every `nft -f` load. nftband sets it to the shared
// firewall-authority decision (state.FirewallAuthority), so a daemon whose authority was
// withdrawn while it runs (disable, refused or failed install) writes nothing more. Nil
// (tests, other binaries) = no gate.
var WriteGate func() error

// WriteSection (v1.236, design V1236_STAGE2_DESIGN_DRAFT.md §9.1a) opens a section of
// the inner write boundary (nftlock.Boundary): a firewall replacement holding it
// exclusively is waited for (bounded) instead of overlapped, so it can read the kernel
// and commit without a daemon write landing in between. nftband sets it; nil (tests,
// other binaries) = no boundary.
var WriteSection func() (func(), error)

// SectionLock returns a descriptor sharing the open write section's lock (nil when no
// section is open); nftband sets it to nftlock.Boundary.ChildLock. See AttachSectionLock.
var SectionLock func() *os.File

// AttachSectionLock hands an nft child the open section's lock (ExtraFiles), so a daemon
// crash mid-transaction cannot release the boundary before the child's batch lands. Call
// before Start; the returned func closes the parent's copy and runs after the child exits.
func AttachSectionLock(cmd *exec.Cmd) func() {
	if SectionLock == nil {
		return func() {}
	}
	f := SectionLock()
	if f == nil {
		return func() {}
	}
	cmd.ExtraFiles = append(cmd.ExtraFiles, f)
	return func() { _ = f.Close() } // #nosec G104
}

// BeginWrite opens a write-boundary section around one kernel transaction (no-op
// without WriteSection). Every NFTManager method that changes the kernel calls it first.
func BeginWrite() (func(), error) {
	if WriteSection == nil {
		return func() {}, nil
	}
	return WriteSection()
}

// readConn is txConn without the write gate, for the read-only methods (list/get/count):
// a daemon that may not write still reports what is in the kernel.
func (m *NFTManager) readConn() (*nftables.Conn, error) {
	if m.newConn != nil {
		return m.newConn()
	}
	conn, err := nftables.New()
	if err != nil {
		return nil, fmt.Errorf("failed to create nftables connection: %w", err)
	}
	return conn, nil
}

// NewNFTManager creates a new nftables manager.
//
// The probe connection is created and DISCARDED: it proves netlink is usable
// at construction (preserving the previous failure semantics) without retaining
// shared transaction state.
func NewNFTManager() (*NFTManager, error) {
	if _, err := nftables.New(); err != nil {
		return nil, fmt.Errorf("failed to create nftables connection: %w", err)
	}

	return &NFTManager{
		cachedTables: make(map[nftables.TableFamily]*nftables.Table),
	}, nil
}

// Close is retained for interface compatibility. Since v1.229.0 the manager
// holds no connection to close — transactions own private, non-lasting Conns
// that release their socket at the end of each Flush.
func (m *NFTManager) Close() {
	// Connection cleanup handled by Go GC
}

// ErrTableAbsent is returned by GetOrCreateTable when the family's nftban table does not
// exist. Test with errors.Is; the wrapped error names the family.
var ErrTableAbsent = errors.New("nftban table absent: it is installed only by the ruleset load (nftban firewall rebuild), never created by the daemon")

// GetOrCreateTable returns the family's EXISTING nftban table. Since v1.241 it never creates
// one (BOOT-RULESET-LOAD-FAILURE, owner condition "no auto-sync creation of hookless
// enforcement tables"): a bare table created here held sets but no base chains, the hookless
// state that enforced nothing while status looked populated. Every daemon path (backend
// init, opqueue, sync, load_cidrs, ports, access, health) reached that creation through this
// one method, so it is closed here. The name is kept for those callers.
//
// Lookup only: no write gate (a daemon without write authority still resolves tables for
// reads; its writes stay gated). A found table is cached; an absent one is not, so the next
// call after `nftban firewall rebuild` finds the new table without a daemon restart.
func (m *NFTManager) GetOrCreateTable(family nftables.TableFamily) (*nftables.Table, error) {
	// R2: cachedTables is reached from OpQueue workers, IPC handler goroutines and the
	// backend concurrently; only getCachedTable/setCachedTable touch it.
	if cached, ok := m.getCachedTable(family); ok {
		return cached, nil
	}
	conn, err := m.readConn()
	if err != nil {
		return nil, err
	}
	tables, err := conn.ListTables()
	if err != nil {
		return nil, fmt.Errorf("failed to list tables: %w", err)
	}
	for _, table := range tables {
		if table.Name == "nftban" && table.Family == family {
			m.setCachedTable(family, table)
			return table, nil
		}
	}
	return nil, fmt.Errorf("%s %w", familyLabel(family), ErrTableAbsent)
}

func familyLabel(family nftables.TableFamily) string {
	if family == nftables.TableFamilyIPv6 {
		return "ip6"
	}
	return "ip"
}

// getCachedTable / setCachedTable are the ONLY accessors to cachedTables.
// R2 is fixed here and nowhere else: this lock guards the map, never a
// transaction. It must not be held across a Flush.
func (m *NFTManager) getCachedTable(family nftables.TableFamily) (*nftables.Table, bool) {
	m.cacheMu.RLock()
	defer m.cacheMu.RUnlock()
	t, ok := m.cachedTables[family]
	return t, ok
}

func (m *NFTManager) setCachedTable(family nftables.TableFamily, table *nftables.Table) {
	m.cacheMu.Lock()
	defer m.cacheMu.Unlock()
	m.cachedTables[family] = table
}

// InvalidateTableCache clears the table cache (use after external table changes)
func (m *NFTManager) InvalidateTableCache() {
	m.cacheMu.Lock()
	defer m.cacheMu.Unlock()
	m.cachedTables = make(map[nftables.TableFamily]*nftables.Table)
}
