// NFTBan - durable apply-boundary never-ban exemption guard
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="exemption"
// meta:type="core"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-06-29"
// meta:description="Authoritative never-ban exemption resolver consulted by Backend.Ban() before any IP is written to a drop set. Establishes the never-ban invariant for admin/management/whitelist/system/live-SSH IPs at the durable apply boundary (NOT relying on firewall rule order or the unprivileged shell scanner gate). Range-aware (CIDR), v4+v6 parity, fail-safe (a resolver failure NEVER blocks a legitimate ban — it falls back to no-exemption + rule-order). Sources: whitelist.d (operator 99-manual / session 00-session / system 00-system, CIDR-aware via internal/whitelist), DetectSystemIPs (server/gateway/dns/loopback/current-SSH), live AUTHENTICATED SSH sessions (ESTABLISHED to an SSH port in /proc/net/tcp{,6} AND a utmp USER_PROCESS login from the same address; v1.239: a pre-auth connection is never exempt), and an optional NFTBAN_MANAGEMENT_IPS env. Also publishes the resolved exempt list to a scanner-readable file so the unprivileged BotScan scanner can suppress signals cheaply (no nft read)."
// meta:inventory.files="/etc/nftban/whitelist.d/*.conf,/proc/net/tcp,/proc/net/tcp6,/run/utmp,/var/run/utmp,/etc/ssh/sshd_config"
// meta:inventory.binaries=""
// meta:inventory.env_vars="NFTBAN_MANAGEMENT_IPS"
// meta:inventory.config_files="/etc/nftban/whitelist.d/*.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================

package exemption

import (
	"bufio"
	"encoding/binary"
	"encoding/hex"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/itcmsgr/nftban/internal/netutil"
	"github.com/itcmsgr/nftban/internal/safety"
	"github.com/itcmsgr/nftban/internal/whitelist"
)

// Resolver holds the never-ban exemption snapshot and refreshes it on a TTL.
// IsExempt reads the snapshot under an RLock; a stale snapshot triggers one refresh.
// Fail-safe: on any source error a previously-good snapshot is kept; if nothing has
// ever loaded the snapshot is simply empty (so bans proceed — a broken resolver must
// NEVER block legitimate bans; admin safety then degrades to the pre-existing rule
// order, not worse than before).
type Resolver struct {
	mu          sync.RWMutex
	configDir   string
	scannerFile string
	ttl         time.Duration

	loaded   bool
	loadedAt time.Time
	exact    map[string]struct{} // canonical single-IP strings
	prefixes []netip.Prefix      // CIDR ranges (incl. loopback)

	// sourceErr: the errors the latest Refresh's required sources returned (whitelist
	// load, system-IP detection); "" = that refresh read every required source. Published
	// with the snapshot under mu. A valid empty source is not an error. Only AdmitPrefix
	// reads it: IsExempt, SubtractExempt and the per-IP paths keep their fail-safe.
	sourceErr string
}

func NewResolver(configDir, scannerFile string) *Resolver {
	// NOTE: does NOT Refresh here — the initial load must stay OFF the daemon startup
	// path (Refresh touches /proc, files, and host detection; it must never gate the
	// daemon reaching READY). EnableExemptionGuard warms it in a goroutine; IsExempt
	// also lazily refreshes on first use. Until first load, IsExempt returns
	// NOT-exempt (fail-safe: bans proceed; rule order still protects).
	return &Resolver{
		configDir:   configDir,
		scannerFile: scannerFile,
		ttl:         30 * time.Second,
		exact:       map[string]struct{}{},
	}
}

// Exemption is the never-ban authority (the same resolver Ban() consults) for code that
// has no Backend: v1.236 `nftban-core ruleset content`, which renders the set contents of
// a reload/rebuild without the daemon.
type Exemption interface {
	IsExempt(ip string) (bool, string)
	SubtractExempt(cidrs []string) (kept []string, removed int, omitted []string)
}

// NewExemption returns a loaded never-ban authority for configDir. Unlike the daemon's
// resolver it is refreshed once, up front (a one-shot command has no startup path to
// protect), and publishes no scanner file.
func NewExemption(configDir string) Exemption {
	r := NewResolver(configDir, "")
	r.Refresh()
	return r
}

// canonPrefix returns p in the SAME canonical identity form the exact keys use.
// An IPv4-mapped IPv6 prefix ("::ffff:203.0.113.0/120") is rewritten to its IPv4
// equivalent ("203.0.113.0/24") so that a canonicalized (unmapped) lookup address
// compares correctly. Without this, canonicalizing only the lookup side would move
// the mismatch instead of removing it. Non-mapped prefixes are returned unchanged.
func canonPrefix(p netip.Prefix) netip.Prefix {
	if p.Addr().Is4In6() && p.Bits() >= 96 {
		if c := netip.PrefixFrom(p.Addr().Unmap(), p.Bits()-96); c.IsValid() {
			return c
		}
	}
	return p
}

// IsExempt reports whether ipStr (a single IP literal) must never be banned, plus a
// short reason. Returns false for non-single-IP inputs (CIDR ban requests are not the
// admin/session class this guard protects). Range-aware, v4+v6, and IPv4-mapped-IPv6
// aware: the input is canonicalized before any membership comparison.
func (r *Resolver) IsExempt(ipStr string) (bool, string) {
	addr, err := netip.ParseAddr(strings.TrimSpace(ipStr))
	if err != nil {
		return false, ""
	}
	// CANONICAL IDENTITY BEFORE THE SECURITY DECISION.
	//
	// The store canonicalizes every exact key with Unmap() (see :addExact); the
	// lookup did not. An IPv4-mapped IPv6 form of an exempt address therefore
	// missed BOTH membership paths and the ban proceeded:
	//
	//   stored key                 "203.0.113.5"
	//   addr.String()              "::ffff:203.0.113.5"  -> exact MISS
	//   v4prefix.Contains(mapped)   false (family mismatch) -> cidr MISS
	//
	// That is a never-ban BYPASS at the authority itself, not a downstream
	// suppression gap: Ban(), IsExempt() and the AddElement guard all resolve
	// through this one function, so all three inherited the miss.
	//
	// Canonicalizing here — once, at the parse boundary, before any comparison —
	// fixes every consumer rather than patching each membership path. Prefixes are
	// canonicalized to the same form at store time (see canonPrefix), because
	// comparing a canonical address against a non-canonical prefix would simply
	// move the mismatch: a stored "::ffff:203.0.113.0/120" Contains() the mapped
	// form but NOT the unmapped one, so unmapping only here would have broken a
	// case that previously worked.
	addr = addr.Unmap()
	r.maybeRefresh()

	r.mu.RLock()
	defer r.mu.RUnlock()
	if _, ok := r.exact[addr.String()]; ok {
		return true, "exact"
	}
	for _, p := range r.prefixes {
		if p.Contains(addr) {
			return true, "cidr"
		}
	}
	return false, ""
}

// =============================================================================
// P1S-A — PREFIX-AWARE NEVER-BAN AUTHORITY (v1.231.0)
// =============================================================================
//
// WHY A SECOND METHOD EXISTS, AND WHY IsExempt COULD NOT BE REUSED.
//
// IsExempt answers "is THIS ADDRESS exempt". Every bulk producer of
// blacklist_ipv4/_ipv6 content emits PREFIXES, never addresses:
// cmd/nftband/daemon_handlers_sync.go rewrites every feed single IP to "<ip>/32"
// before the unified replace, geoban is CIDR-native, and blacklist.d CIDRs are
// CIDRs by definition. IsExempt returns false for all of them (it fails the
// netip.ParseAddr at :89), so dropping an IsExempt call into the unified replace
// loop would have been a NO-OP that merely looked like a guard.
//
// Making IsExempt itself prefix-aware was REJECTED: IsExempt is also the input to
// Backend.Ban and to exemptAddRejection, where a true answer REFUSES the whole
// operation. A wide feed prefix containing one admin IP would then be refused
// outright — a denial of service caused by the exemption itself, and a silent
// regression for the legitimate "add a CIDR to an enforcement set" path.
//
// So the prefix question gets its own answer with its own remedy: SUBTRACT the
// exempt address space from the prefix and keep the rest. The exempt snapshot,
// its TTL, its canonicalisation and its fail-safe semantics are shared with
// IsExempt — there is exactly ONE exemption source.

// MaxSplitPerPrefix bounds the output of a single subtraction. Splitting a prefix
// around k holes costs O(k * prefixlen) output prefixes, so a pathological input
// (a very wide IPv6 prefix riddled with exempt singletons) could otherwise
// allocate without bound on a path that already accepts up to 1M feed CIDRs.
// Exceeding the bound DROPS the input prefix rather than emitting it: the
// invariant that nothing covering an exempt address reaches a drop set is
// absolute, and the bound is far above anything a real exempt snapshot produces.
const MaxSplitPerPrefix = 4096

// SubtractExempt removes never-ban-exempt address space from a list of elements
// destined for an enforcement (drop) set.
//
// Each input is kept, split, or dropped:
//   - covers no exempt address      -> kept VERBATIM (the original string, untouched)
//   - covers some exempt addresses  -> SPLIT into the minimal set of prefixes that
//     cover the input minus the exempt addresses
//   - is entirely exempt (an exempt /32, or any prefix inside an exempt CIDR)
//     -> dropped, emitting nothing
//
// removed counts INPUT elements that covered exempt space and were therefore split
// or dropped. It is not the number of addresses withheld and not the number of
// output prefixes; it is the count a silent regression would drive to zero.
//
// omitted lists the inputs dropped WHOLE because splitting them around the exempt
// addresses would exceed MaxSplitPerPrefix (reason "exemption_split_limit"). Their
// NON-exempt addresses are then NOT loaded: a protection gap. It is returned (never
// folded into removed alone) so every caller can log it, count it and report the
// operation as degraded (owner 2026-10-08: no silent omission, no false success).
//
// FAIL-SAFE (this must never block a legitimate feed load): a nil resolver, an
// empty input, a snapshot that has never loaded, or a snapshot with nothing in it
// all subtract NOTHING and return the input unchanged. There is no error return —
// a resolver problem degrades to the pre-existing behaviour, never to a refusal.
//
// Accepts both "a.b.c.d/nn" and a bare "a.b.c.d"; an input it cannot parse is
// passed through untouched for the downstream CIDR filter to reject or keep.
// v4 + v6 parity, and IPv4-mapped-IPv6 inputs are canonicalised through the same
// canonPrefix the snapshot is stored with — but a mapped input that gets split is
// re-emitted in mapped form, because the caller has already routed it to the v6
// set and rewriting its family there would corrupt the element.
func (r *Resolver) SubtractExempt(cidrs []string) (kept []string, removed int, omitted []string) {
	if r == nil || len(cidrs) == 0 {
		return cidrs, 0, nil
	}
	holes, loaded, _ := r.holes() // source errors do not change the feed path's fail-safe
	if !loaded || len(holes) == 0 {
		return cidrs, 0, nil
	}

	kept = make([]string, 0, len(cidrs))
	for _, raw := range cidrs {
		p, mapped, ok := parseElementPrefix(raw)
		if !ok {
			kept = append(kept, raw)
			continue
		}
		if !anyHoleInside(p, holes) && !anyHoleCovers(p, holes) {
			// FAST PATH — and the ONLY path that reaches the kernel byte-for-byte
			// as the producer wrote it. Never re-render an element we did not change.
			kept = append(kept, raw)
			continue
		}
		removed++
		var out []netip.Prefix
		subtractPrefix(p, holes, &out)
		if len(out) > MaxSplitPerPrefix {
			omitted = append(omitted, raw)
			continue
		}
		for _, q := range out {
			kept = append(kept, formatElement(q, mapped))
		}
	}
	return kept, removed, omitted
}

// holes is the exempt snapshot as prefixes (each exact address as a host prefix), whether
// it has loaded, and the source errors of the refresh that published it (read together,
// under one lock). Shared by SubtractExempt and AdmitPrefix: one snapshot, one shape.
func (r *Resolver) holes() ([]netip.Prefix, bool, string) {
	r.maybeRefresh()

	r.mu.RLock()
	defer r.mu.RUnlock()
	holes := make([]netip.Prefix, 0, len(r.exact)+len(r.prefixes))
	for ip := range r.exact {
		a, err := netip.ParseAddr(ip)
		if err != nil {
			continue
		}
		a = a.Unmap()
		holes = append(holes, netip.PrefixFrom(a, a.BitLen()))
	}
	return append(holes, r.prefixes...), r.loaded, r.sourceErr
}

// AdmitPrefix is SubtractExempt's question with a different remedy, for an AUTOMATIC prefix
// escalation (BotScan HTTP campaign): a prefix that touches exempt space is refused WHOLE
// instead of split; an unloaded snapshot, or one whose latest refresh could not read a
// required source, refuses instead of passing through.
func (r *Resolver) AdmitPrefix(raw string) (bool, string) {
	p, _, ok := parseElementPrefix(raw)
	if !ok {
		return false, "unparseable"
	}
	p = p.Masked()
	if reject, why := netutil.EnforcementClassReject(p.Addr().String()); reject {
		return false, "non-bannable-class:" + why
	}
	if r == nil {
		return false, "exemption-unavailable"
	}
	holes, loaded, sourceErr := r.holes()
	if !loaded {
		return false, "exemption-unavailable"
	}
	if sourceErr != "" {
		return false, "exemption-incomplete: " + sourceErr
	}
	if anyHoleCovers(p, holes) || anyHoleInside(p, holes) {
		return false, "overlaps-exempt"
	}
	return true, ""
}

// parseElementPrefix canonicalises one set element into the identity form the
// exempt snapshot uses. wasMapped records that the caller's element was
// IPv4-mapped-IPv6 so a split can be re-emitted in the family the caller routed it
// to.
func parseElementPrefix(s string) (p netip.Prefix, wasMapped, ok bool) {
	s = strings.TrimSpace(s)
	if s == "" {
		return netip.Prefix{}, false, false
	}
	if strings.Contains(s, "/") {
		q, err := netip.ParsePrefix(s)
		if err != nil {
			return netip.Prefix{}, false, false
		}
		// v1.241: masked. With host bits set, both halves of a split were the same prefix at every
		// set bit, so "<address>/64" over an exempt address grew exponentially, and part of the
		// network was left out of the result.
		c := canonPrefix(q).Masked()
		return c, q.Addr().Is4In6() && c.Addr().Is4(), c.IsValid()
	}
	a, err := netip.ParseAddr(s)
	if err != nil {
		return netip.Prefix{}, false, false
	}
	mapped := a.Is4In6()
	a = a.Unmap()
	return netip.PrefixFrom(a, a.BitLen()), mapped, true
}

// formatElement renders a subtraction result, restoring IPv4-mapped-IPv6 form when
// the input carried it.
func formatElement(p netip.Prefix, remap bool) string {
	if remap && p.Addr().Is4() {
		if m := netip.PrefixFrom(netip.AddrFrom16(p.Addr().As16()), p.Bits()+96); m.IsValid() {
			return m.String()
		}
	}
	return p.String()
}

// anyHoleCovers reports whether some hole contains p ENTIRELY (p is wholly exempt).
func anyHoleCovers(p netip.Prefix, holes []netip.Prefix) bool {
	for _, h := range holes {
		if h.Bits() <= p.Bits() && h.Contains(p.Addr()) {
			return true
		}
	}
	return false
}

// anyHoleInside reports whether some hole lies strictly INSIDE p (p must be split).
func anyHoleInside(p netip.Prefix, holes []netip.Prefix) bool {
	for _, h := range holes {
		if p.Bits() < h.Bits() && p.Contains(h.Addr()) {
			return true
		}
	}
	return false
}

// subtractPrefix appends to out the minimal prefix cover of p minus every hole.
// Two prefixes are either disjoint or nested, so at each step p is wholly exempt
// (emit nothing), wholly clean (emit p), or straddling (halve and recurse).
// Recursion is bounded by p.Addr().BitLen() — 32 for IPv4, 128 for IPv6.
func subtractPrefix(p netip.Prefix, holes []netip.Prefix, out *[]netip.Prefix) {
	if anyHoleCovers(p, holes) {
		return
	}
	if !anyHoleInside(p, holes) {
		*out = append(*out, p)
		return
	}
	lo, hi, ok := splitPrefix(p)
	if !ok {
		// Cannot narrow further yet a hole is reportedly inside: withhold rather
		// than emit. Unreachable for well-formed prefixes; fails toward the
		// never-ban invariant, not away from it.
		return
	}
	subtractPrefix(lo, holes, out)
	subtractPrefix(hi, holes, out)
}

// bitMask[i] is the bit of byte position i (0 = most significant): a table instead of an
// int->uint shift conversion (gosec G115).
var bitMask = [8]byte{0x80, 0x40, 0x20, 0x10, 0x08, 0x04, 0x02, 0x01}

// splitPrefix halves p into its two immediate sub-prefixes.
func splitPrefix(p netip.Prefix) (netip.Prefix, netip.Prefix, bool) {
	newBits := p.Bits() + 1
	if newBits > p.Addr().BitLen() {
		return netip.Prefix{}, netip.Prefix{}, false
	}
	lo := netip.PrefixFrom(p.Addr(), newBits)
	raw := p.Addr().AsSlice() // fresh slice; safe to mutate
	idx := (newBits - 1) / 8
	if idx >= len(raw) {
		return netip.Prefix{}, netip.Prefix{}, false
	}
	raw[idx] |= bitMask[(newBits-1)%8]
	hiAddr, ok := netip.AddrFromSlice(raw)
	if !ok {
		return netip.Prefix{}, netip.Prefix{}, false
	}
	hi := netip.PrefixFrom(hiAddr, newBits)
	if !lo.IsValid() || !hi.IsValid() {
		return netip.Prefix{}, netip.Prefix{}, false
	}
	return lo, hi, true
}

func (r *Resolver) maybeRefresh() {
	r.mu.RLock()
	fresh := r.loaded && time.Since(r.loadedAt) <= r.ttl
	r.mu.RUnlock()
	if !fresh {
		r.Refresh()
	}
}

// Refresh rebuilds the exemption snapshot from all sources. Each source is best-effort;
// a source error contributes nothing and never aborts the rebuild. The snapshot is
// swapped atomically; the scanner file is then published best-effort.
func (r *Resolver) Refresh() {
	exact := make(map[string]struct{})
	var prefixes []netip.Prefix

	addIP := func(ip net.IP) {
		if ip == nil {
			return
		}
		if a, ok := netip.AddrFromSlice(ip); ok {
			exact[a.Unmap().String()] = struct{}{}
		}
	}
	addEntry := func(value string, isCIDR bool) {
		value = strings.TrimSpace(value)
		if value == "" {
			return
		}
		if isCIDR || strings.Contains(value, "/") {
			if p, err := netip.ParsePrefix(value); err == nil {
				prefixes = append(prefixes, canonPrefix(p))
			}
			return
		}
		if a, err := netip.ParseAddr(value); err == nil {
			exact[a.Unmap().String()] = struct{}{}
		}
	}

	var sourceErrs []string // errors the required sources returned in this refresh

	// 1. whitelist.d (operator 99-manual, live-session 00-session, system 00-system) — CIDR-aware.
	if r.configDir != "" {
		if v4, v6, err := whitelist.LoadAllWhitelistsTyped(r.configDir); err == nil {
			for _, m := range []map[string]whitelist.WhitelistEntry{v4, v6} {
				for _, e := range m {
					addEntry(e.Value, e.IsCIDR)
				}
			}
		} else {
			sourceErrs = append(sourceErrs, "whitelist: "+err.Error())
		}
	}

	// 2. System IPs that must never be blocked (server/gateway/dns/loopback/current-SSH).
	sys, err := safety.DetectSystemIPs()
	if err != nil {
		sourceErrs = append(sourceErrs, "system-ips: "+err.Error())
	}
	if err == nil && sys != nil {
		for _, ip := range sys.ServerIPs {
			addIP(ip)
		}
		for _, ip := range sys.GatewayIPs {
			addIP(ip)
		}
		for _, ip := range sys.DNSServers {
			addIP(ip)
		}
		addIP(sys.CurrentUserIP)
		for i := range sys.LoopbackCIDRs {
			c := sys.LoopbackCIDRs[i]
			if p, err := netip.ParsePrefix(c.String()); err == nil {
				prefixes = append(prefixes, canonPrefix(p))
			}
		}
	}

	// 3. Live AUTHENTICATED inbound SSH sessions — protects the admin who is logged in
	//    right now, even if not whitelisted. A connection that has not authenticated
	//    (pre-auth, e.g. a brute-force attempt) is never exempt (v1.239).
	for _, ip := range detectActiveSSHPeers() {
		if a, err := netip.ParseAddr(ip); err == nil {
			exact[a.Unmap().String()] = struct{}{}
		}
	}

	// 4. Optional explicit operator management IPs/CIDRs.
	for _, tok := range strings.FieldsFunc(os.Getenv("NFTBAN_MANAGEMENT_IPS"), func(r rune) bool {
		return r == ',' || r == ' ' || r == '\t' || r == '\n'
	}) {
		addEntry(tok, strings.Contains(tok, "/"))
	}

	r.mu.Lock()
	// Fail-safe: only overwrite a good snapshot if we resolved at least something OR we
	// never loaded before. (An all-empty rebuild after a previously-populated snapshot
	// likely means a transient source failure — keep the last good set so admin
	// protection doesn't silently vanish.)
	if len(exact) > 0 || len(prefixes) > 0 || !r.loaded {
		r.exact = exact
		r.prefixes = prefixes
		r.loaded = true
		r.loadedAt = time.Now()
	} else {
		r.loadedAt = time.Now() // defer next retry by ttl; keep old snapshot
	}
	// Set on EVERY refresh: a failure is not cleared by older entries remaining in use,
	// and only a refresh that read every required source clears it.
	r.sourceErr = strings.Join(sourceErrs, "; ")
	snapExact := r.exact
	snapPrefixes := r.prefixes
	r.mu.Unlock()

	r.writeScannerFile(snapExact, snapPrefixes)
}

// writeScannerFile publishes the resolved exempt list (one CIDR/IP per line) to a
// 0640 nftban-readable file so the unprivileged BotScan scanner can suppress signals
// without needing nft read. Best-effort; never fatal.
func (r *Resolver) writeScannerFile(exact map[string]struct{}, prefixes []netip.Prefix) {
	if r.scannerFile == "" {
		return
	}
	var b strings.Builder
	b.WriteString("# NFTBan never-ban exemption list (generated by nftband; do not edit)\n")
	for ip := range exact {
		b.WriteString(ip)
		b.WriteByte('\n')
	}
	for _, p := range prefixes {
		b.WriteString(p.String())
		b.WriteByte('\n')
	}
	// safety.SafeWriteFile is the project durability idiom (atomic temp+fsync+rename;
	// also satisfies the FSYNC-RESIDUAL guard). v1.241 FS-NOFOLLOW (D13 B): the file is in
	// /var/lib/nftban/state (root:nftban 2750). The setgid directory gives it group nftban at
	// creation, so the unprivileged BotScan scanner (User=nftban) reads it at 0640; the daemon
	// has no CAP_CHOWN. Best-effort; the daemon guard is the authority regardless.
	_ = safety.SafeWriteFile(r.scannerFile, []byte(b.String()), 0o640)
}

// Sources of detectActiveSSHPeers; variables so tests can point them at fixtures.
var (
	procNetTCPPaths = []string{"/proc/net/tcp", "/proc/net/tcp6"}
	// authenticatedRemoteIPs: remote addresses of logged-in users (utmp USER_PROCESS,
	// written by sshd only after authentication).
	authenticatedRemoteIPs = safety.LoggedInRemoteIPs
)

// detectActiveSSHPeers returns the remote IPs of currently-ESTABLISHED inbound
// connections to an SSH listening port (/proc/net/tcp{,6}) whose remote address
// also has an AUTHENTICATED login session (utmp USER_PROCESS).
//
// v1.239 BUG-NEVER-BAN-LIVE-SSH-EXEMPTION-COVERS-PREAUTH-ATTACKER: an ESTABLISHED
// TCP connection alone is not a session: sshd's pre-auth phase is ESTABLISHED too, so
// an attacker holding one connection open was exempt from every ban while it brute-
// forced over others. Owner rule: only an authenticated session is protected; a
// connection that has not authenticated is never exempt. utmp unreadable -> no peer
// (authentication unknown = not exempt); the other never-ban sources are unaffected.
// Returns nil on any error.
func detectActiveSSHPeers() []string {
	ports := sshListenPorts()
	if len(ports) == 0 {
		return nil
	}
	ips, err := authenticatedRemoteIPs()
	if err != nil || len(ips) == 0 {
		return nil
	}
	authed := make(map[string]struct{}, len(ips))
	for _, ip := range ips {
		if a, ok := netip.AddrFromSlice(ip); ok {
			authed[a.Unmap().String()] = struct{}{}
		}
	}
	var peers []string
	for _, path := range procNetTCPPaths {
		for _, p := range parseProcNetTCP(path, ports) {
			if _, ok := authed[p]; ok {
				peers = append(peers, p)
			}
		}
	}
	return peers
}

// sshListenPorts returns the set of SSH ports (default 22 + any `Port` in sshd_config
// and sshd_config.d/*.conf). Match blocks/Include subtleties are ignored — over-
// inclusion only widens exemption (safe; never widens accept).
func sshListenPorts() map[uint16]struct{} {
	ports := map[uint16]struct{}{22: {}}
	files := []string{"/etc/ssh/sshd_config"}
	if extra, err := filepath.Glob("/etc/ssh/sshd_config.d/*.conf"); err == nil {
		files = append(files, extra...)
	}
	for _, f := range files {
		fh, err := os.Open(filepath.Clean(f)) // #nosec G304 -- fixed sshd config paths
		if err != nil {
			continue
		}
		sc := bufio.NewScanner(fh)
		for sc.Scan() {
			line := strings.TrimSpace(sc.Text())
			if len(line) < 5 || line[0] == '#' {
				continue
			}
			if !strings.HasPrefix(strings.ToLower(line), "port") {
				continue
			}
			fields := strings.Fields(line)
			if len(fields) >= 2 && strings.EqualFold(fields[0], "Port") {
				if p, err := strconv.ParseUint(fields[1], 10, 16); err == nil && p > 0 {
					ports[uint16(p)] = struct{}{}
				}
			}
		}
		_ = fh.Close()
	}
	return ports
}

// parseProcNetTCP parses /proc/net/tcp{,6} and returns remote IPs of ESTABLISHED
// connections (st==01) whose local port is in ports.
func parseProcNetTCP(path string, ports map[uint16]struct{}) []string {
	fh, err := os.Open(filepath.Clean(path)) // #nosec G304 -- fixed /proc paths
	if err != nil {
		return nil
	}
	defer func() { _ = fh.Close() }()

	var out []string
	sc := bufio.NewScanner(fh)
	first := true
	for sc.Scan() {
		if first { // header
			first = false
			continue
		}
		fields := strings.Fields(sc.Text())
		if len(fields) < 4 {
			continue
		}
		if fields[3] != "01" { // 01 = TCP_ESTABLISHED
			continue
		}
		localPort, ok := hexPort(fields[1])
		if !ok {
			continue
		}
		if _, want := ports[localPort]; !want {
			continue
		}
		if remIP, ok := hexAddrIP(fields[2]); ok {
			out = append(out, remIP)
		}
	}
	return out
}

// hexPort parses the "ADDR:PORT" hex local/remote field's port part.
func hexPort(field string) (uint16, bool) {
	i := strings.LastIndexByte(field, ':')
	if i < 0 {
		return 0, false
	}
	p, err := strconv.ParseUint(field[i+1:], 16, 16)
	if err != nil {
		return 0, false
	}
	return uint16(p), true
}

// hexAddrIP parses the "ADDR:PORT" hex address part into a canonical IP string.
// IPv4 addr is 8 hex chars (little-endian); IPv6 is 32 hex chars (4 LE words).
func hexAddrIP(field string) (string, bool) {
	i := strings.LastIndexByte(field, ':')
	if i < 0 {
		return "", false
	}
	raw := field[:i]
	b, err := hex.DecodeString(raw)
	if err != nil {
		return "", false
	}
	switch len(b) {
	case 4: // IPv4 stored little-endian → network-order IP is the reversed bytes
		ip := net.IPv4(b[3], b[2], b[1], b[0])
		if a, ok := netip.AddrFromSlice(ip.To4()); ok {
			return a.String(), true
		}
	case 16: // IPv6, four little-endian 32-bit words
		ipb := make([]byte, 16)
		for w := 0; w < 4; w++ {
			word := binary.LittleEndian.Uint32(b[w*4 : w*4+4])
			binary.BigEndian.PutUint32(ipb[w*4:w*4+4], word)
		}
		if a, ok := netip.AddrFromSlice(ipb); ok {
			return a.Unmap().String(), true
		}
	}
	return "", false
}
