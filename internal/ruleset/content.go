// =============================================================================
// NFTBan - Ruleset content: the set elements a reload/rebuild loads in ONE transaction
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ruleset"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-10-22"
// meta:description="Renders the derived and carried set elements that a firewall reload/rebuild appends to the rendered schema so the whole replacement is one nft transaction (v1.236 Stage 2, plan §11.2 / design §9.6)"
// meta:inventory.files="/etc/nftban/whitelist.d/*.conf,/etc/nftban/blacklist.d/*.conf,/etc/nftban/geoban.d/*.conf,/var/lib/nftban/feeds/*.txt,/var/lib/nftban/trust/*.txt"
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/nftban/nftban.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
//
// Why: the rendered schema (install/nftables/nftables.conf.tpl) starts with
// `delete table ip/ip6 nftban` and declares every set EMPTY. Loading it alone emptied
// every ban and feed set until later steps refilled them: measured on lab2 2026-10-22,
// banned sources were admitted during update, reload and rebuild. Appending the set
// contents to the SAME file makes the kernel go from the old complete state to the new
// complete state in one commit (nft -f is one netlink batch; a rejected file changes
// nothing: txscale T3).
//
// What is rendered vs carried (design §9.6, step A):
//   - whitelist_*: whitelist.d (durable, incl. system IPs and timed entries with
//     remaining lifetime) + kernel elements with a timeout (runtime) + kernel permanent
//     elements covered by a trust cache file. Other kernel-only permanent whitelist
//     entries are NOT carried: a removed whitelist.d entry must disappear.
//   - blacklist_manual_*: blacklist.d single IPs + every kernel element (kernel-only
//     permanent bans and timed bans with remaining TTL); blacklist.d permanence wins.
//   - blacklist_*: union of feed files, geoban.d and blacklist.d CIDRs (as the daemon's
//     full sync builds it) + kernel elements with a timeout. While one of these sources cannot
//     be read, also the kernel's permanent elements: what it holds is unknown, not removed.
//   - http_bot_*: every kernel element, remaining TTL.
//   - port_allow_*: the stored grants of "nftban port allow" (access.d/port_allow.conf), with
//     their remaining lifetime + every other kernel element (v1.243: they were missing from a
//     boot or reload until the next maintenance run, up to 15 minutes).
//   - never-ban: every element bound for a drop set passes the same authority Ban() uses.
//   - port sets, ssh_ports, forwarding sets: rendered by the schema itself, not here.
//   - meters / connlimit sets: dynamic, reset (stated).
// Remaining TTL is computed from the read and shortened by Options.CommitMargin, so a
// carried element never outlives its original expiry.
// =============================================================================

package ruleset

import (
	"errors"
	"fmt"
	"maps"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/blacklist"
	"github.com/itcmsgr/nftban/internal/constants"
	"github.com/itcmsgr/nftban/internal/feeds"
	"github.com/itcmsgr/nftban/internal/geoban"
	"github.com/itcmsgr/nftban/internal/model"
	"github.com/itcmsgr/nftban/internal/netutil"
	"github.com/itcmsgr/nftban/internal/runtime"
	nftsync "github.com/itcmsgr/nftban/internal/setsync"
	"github.com/itcmsgr/nftban/internal/util"
)

// Exemption is the never-ban authority (exemption.NewExemption).
type Exemption interface {
	IsExempt(ip string) (bool, string)
	SubtractExempt(cidrs []string) (kept []string, removed int, omitted []string)
}

// Element is one kernel set element as read back. Remaining is the time left before
// it expires (0 with HasTimeout=false = permanent).
type Element struct {
	Key        string // nft syntax: "1.2.3.4", "10.0.0.0/8", "a-b", "1.2.3.4 . 443"
	HasTimeout bool
	Remaining  time.Duration
}

// SetReader reads one kernel set (family "ip"/"ip6", table "nftban"). A set that does
// not exist returns (nil, nil).
type SetReader func(family, set string) ([]Element, error)

// Options configures one render.
type Options struct {
	ConfigDir string
	DataDir   string
	// CommitMargin is subtracted from every carried remaining TTL (the time between the
	// read and the commit); an element with less than CommitMargin left is dropped.
	CommitMargin time.Duration
	// MaxElements refuses the render (ErrOversized) above this many elements; 0 = no limit.
	MaxElements int
	// FeedsMaster is NFTBAN_FEEDS_ENABLED; with the feed switches and the recorded state it
	// decides which feed files are rendered (feeds.Evaluate, design §7).
	FeedsMaster bool
	// ModuleSets are carried module sets per family ("ip"/"ip6"), from ExtractModules: their
	// elements are carried like the runtime sets (remaining TTL, never-ban on every element).
	ModuleSets map[string][]string
}

// ErrOversized is returned before anything is rendered when the replacement would exceed
// Options.MaxElements (design §9.4: refuse before mutation; existing protection untouched).
var ErrOversized = fmt.Errorf("ruleset content exceeds the supported transaction size")

// Result is the rendered content plus its accounting.
type Result struct {
	Script   string         // `add element` statements, ready to append to the schema
	Counts   map[string]int // elements per "family/set"
	Elements int
	Carried  int // elements taken from the kernel
	Expired  int // kernel elements dropped (expired, or less than CommitMargin left)
	Exempt   int // elements refused by the never-ban authority
	// Omitted are union inputs dropped WHOLE at the exemption split limit (a gap, named).
	Omitted []string
	// Unread names the ban sources (blacklist.d, country lists, GeoBan switch) that exist and could
	// not be read; the kernel's permanent network bans were kept because of it (v1.242).
	Unread error
	// CampaignRefused are campaign_prefix_ipv4 elements not carried: untimed (a campaign ban is
	// never permanent), a range key, or a prefix the never-ban authority does not admit whole.
	CampaignRefused int
	// GrantsInvalid are lines of access.d/port_allow.conf that are not a usable grant; GrantsUnread is
	// set when that file exists and cannot be read. Such a grant is not loaded: the port stays closed.
	GrantsInvalid int
	GrantsUnread  error
	// Keys are the rendered element keys per "family/set" (the same slices the script was
	// written from; durable keys are plain, carried timed keys carry their " timeout" suffix).
	// v1.237: the validator renders the durable content with an empty kernel reader and checks
	// these keys against the kernel after a failed boot load (BUG-STATUS-PROTECTED-DURING-BOOT-SET-LOAD-WINDOW).
	Keys map[string][]string
}

// prefixAdmitter is the all-or-nothing, fail-closed never-ban decision for an automatic
// prefix escalation (nftbackend AdmitPrefix). An authority without it carries no campaign
// prefix: refusing is the safe side for a /24 drop.
type prefixAdmitter interface {
	AdmitPrefix(prefix string) (bool, string)
}

type family struct {
	name   string // "ip" / "ip6"
	suffix string // "ipv4" / "ipv6"
	v4     bool
}

var families = []family{{"ip", "ipv4", true}, {"ip6", "ipv6", false}}

// carriedTimedSets are carried whole from the kernel (runtime-only state).
var carriedTimedSets = map[bool][]string{
	true:  {"http_bot_suspect", "http_bot_pending", "http_bot_allow", "http_bot_grey", "http_bot_ban", "http_bot_emergency", "port_allow_tcp_ipv4", "port_allow_udp_ipv4"},
	false: {"http_bot_suspect6", "http_bot_pending6", "http_bot_allow6", "http_bot_grey6", "http_bot_ban6", "http_bot_emergency6", "port_allow_tcp_ipv6", "port_allow_udp_ipv6"},
}

// dropSets are the carried sets whose elements block traffic: never-ban applies.
var dropSets = map[string]bool{
	"http_bot_ban": true, "http_bot_emergency": true, "http_bot_ban6": true, "http_bot_emergency6": true,
}

// Render builds the content. read must reflect the kernel at the moment of the call.
func Render(opts Options, read SetReader, ex Exemption) (*Result, error) {
	res := &Result{Counts: map[string]int{}, Keys: map[string][]string{}}
	var script strings.Builder

	state := runtime.NewRuntimeState(opts.ConfigDir)
	if err := state.LoadWhitelists(); err != nil {
		return nil, fmt.Errorf("load whitelists: %w", err)
	}
	if err := state.LoadBlacklists(); err != nil {
		return nil, fmt.Errorf("load blacklists: %w", err)
	}
	wl4, wl6, wlExpiry := state.GetWhitelistSnapshotWithExpiry()
	bl4, bl6 := state.GetBlacklistSnapshot()

	unionV4, unionV6, unread, err := durableUnion(opts, bl4, bl6, false)
	if err != nil {
		return nil, err
	}
	res.Unread = errors.Join(state.BlacklistReadError(), unread)
	trust := trustPrefixes(filepath.Join(opts.DataDir, "trust"))
	now := time.Now()
	grants := portGrants(opts, now, res)

	type plan struct {
		fam  family
		set  string
		keys []string
	}
	var plans []plan
	total := 0
	add := func(f family, set string, keys []string) {
		if len(keys) == 0 {
			return
		}
		plans = append(plans, plan{f, set, keys})
		total += len(keys)
	}

	for _, f := range families {
		wl, bl, union := wl4, bl4, unionV4
		if !f.v4 {
			wl, bl, union = wl6, bl6, unionV6
		}

		// whitelist_*: durable first; runtime timed + trust-covered permanent from the kernel.
		wset := "whitelist_" + f.suffix
		keyed := map[string]string{}
		for _, ip := range wl {
			if exp, ok := wlExpiry[ip]; ok {
				left := exp.Sub(now) - opts.CommitMargin
				if left < time.Second {
					res.Expired++
					continue
				}
				keyed[ip] = withTimeout(ip, left)
				continue
			}
			keyed[ip] = ip
		}
		kernel, err := read(f.name, wset)
		if err != nil {
			return nil, fmt.Errorf("read %s %s: %w", f.name, wset, err)
		}
		for _, e := range kernel {
			if _, durable := keyed[e.Key]; durable {
				continue
			}
			switch {
			case e.HasTimeout:
				if v, ok := carry(e, opts.CommitMargin, res); ok {
					keyed[e.Key] = v
				}
			case coveredBy(e.Key, trust):
				keyed[e.Key] = e.Key
				res.Carried++
			}
		}
		add(f, wset, values(keyed))

		// blacklist_manual_*: blacklist.d singles (permanent) + every kernel element.
		mset := "blacklist_manual_" + f.suffix
		singles, _ := splitCIDRs(bl)
		keyed = map[string]string{}
		for _, ip := range singles {
			if reject, _ := netutil.EnforcementClassReject(ip); reject {
				res.Exempt++
				continue
			}
			if ok, _ := ex.IsExempt(ip); ok {
				res.Exempt++
				continue
			}
			keyed[ip] = ip
		}
		kernel, err = read(f.name, mset)
		if err != nil {
			return nil, fmt.Errorf("read %s %s: %w", f.name, mset, err)
		}
		for _, e := range kernel {
			if _, durable := keyed[e.Key]; durable {
				continue // blacklist.d permanence wins over a kernel timed copy (H11)
			}
			if ok, _ := ex.IsExempt(e.Key); ok {
				res.Exempt++
				continue
			}
			if v, ok := carry(e, opts.CommitMargin, res); ok {
				keyed[e.Key] = v
			}
		}
		add(f, mset, values(keyed))

		// blacklist_*: the durable union + kernel timed elements (never-ban subtracted).
		bset := "blacklist_" + f.suffix
		kernel, err = read(f.name, bset)
		if err != nil {
			return nil, fmt.Errorf("read %s %s: %w", f.name, bset, err)
		}
		if res.Unread != nil { // v1.242: keep what the unreadable source put there
			union = append(union, PermanentPrefixes(kernel)...)
		}
		kept, removed, omitted := ex.SubtractExempt(union)
		res.Exempt += removed
		res.Omitted = append(res.Omitted, omitted...)
		canon, _, err := nftsync.CanonicalCIDRElements(kept)
		if err != nil {
			return nil, fmt.Errorf("%s union: %w", bset, err)
		}
		keyed = map[string]string{}
		for _, c := range canon {
			keyed[c] = c
		}
		for _, e := range kernel {
			if !e.HasTimeout {
				continue // permanent interval elements are re-derived from their sources (or kept above)
			}
			// A range key ("a-b", auto-merged by the kernel) cannot be split here; it is
			// carried as is. An address or prefix that covers a never-ban address is not.
			if !strings.Contains(e.Key, "-") {
				if _, removed, omitted := ex.SubtractExempt([]string{e.Key}); removed > 0 || len(omitted) > 0 {
					res.Exempt++
					continue
				}
			}
			if _, durable := keyed[e.Key]; durable {
				continue // v1.242: the stored permanent ban wins over a kernel timed copy
			}
			if v, ok := carry(e, opts.CommitMargin, res); ok {
				keyed[e.Key] = v
			}
		}
		add(f, bset, nftsync.WithoutCovered(values(keyed), f.v4))

		// Runtime-only sets: carried whole.
		for _, set := range carriedTimedSets[f.v4] {
			kernel, err := read(f.name, set)
			if err != nil {
				return nil, fmt.Errorf("read %s %s: %w", f.name, set, err)
			}
			keyed = map[string]string{}
			maps.Copy(keyed, grants[set]) // port_allow_*: the stored grants first (at boot the kernel has none)
			for _, e := range kernel {
				if _, stored := keyed[e.Key]; stored {
					continue
				}
				if dropSets[set] {
					if ok, _ := ex.IsExempt(e.Key); ok {
						res.Exempt++
						continue
					}
				}
				if v, ok := carry(e, opts.CommitMargin, res); ok {
					keyed[e.Key] = v
				}
			}
			add(f, set, values(keyed))
		}

		// campaign_prefix_ipv4 (BotScan HTTP campaign, IPv4 only): runtime-only and timed.
		// Carried with the remaining TTL, capped at the campaign maximum, so a reload or
		// rebuild never extends a ban nor restarts its timer. Never carried: an untimed
		// element, a range key (the set has no auto-merge, so a range is not ours), or a
		// prefix the never-ban authority does not admit whole (re-checked at every render:
		// a whitelist entry added after the ban removes it here).
		// Not carried at all while the campaign is disabled (marker absent): a reload or
		// rebuild after a disable empties the set.
		if f.v4 {
			cset := constants.CampaignPrefixSetIPv4
			kernel, err := read(f.name, cset)
			if err != nil {
				return nil, fmt.Errorf("read %s %s: %w", f.name, cset, err)
			}
			enabled := opts.DataDir != "" && util.FileExists(filepath.Join(opts.DataDir, constants.CampaignEnabledMarker))
			admit, canAdmit := ex.(prefixAdmitter)
			keyed = map[string]string{}
			for _, e := range kernel {
				if !enabled || !e.HasTimeout || strings.Contains(e.Key, "-") || !canAdmit {
					res.CampaignRefused++
					continue
				}
				if ok, _ := admit.AdmitPrefix(e.Key); !ok {
					res.CampaignRefused++
					continue
				}
				if e.Remaining > constants.BotscanCampaignBanMax {
					e.Remaining = constants.BotscanCampaignBanMax
				}
				if v, ok := carry(e, opts.CommitMargin, res); ok {
					keyed[e.Key] = v
				}
			}
			add(f, cset, values(keyed))
		}

		// v1.236 step B: carried module sets (ddos ban/limit sets, ...): every element passes
		// the never-ban authority; expired or nearly expired elements are dropped.
		for _, set := range opts.ModuleSets[f.name] {
			kernel, err := read(f.name, set)
			if err != nil {
				return nil, fmt.Errorf("read %s %s: %w", f.name, set, err)
			}
			keyed = map[string]string{}
			for _, e := range kernel {
				if ok, _ := ex.IsExempt(e.Key); ok {
					res.Exempt++
					continue
				}
				if v, ok := carry(e, opts.CommitMargin, res); ok {
					keyed[e.Key] = v
				}
			}
			add(f, set, values(keyed))
		}
	}

	if opts.MaxElements > 0 && total > opts.MaxElements {
		return nil, fmt.Errorf("%w: %d entries, limit %d", ErrOversized, total, opts.MaxElements)
	}
	for _, p := range plans {
		writeAdds(&script, p.fam.name, p.set, p.keys)
		res.Counts[p.fam.name+"/"+p.set] = len(p.keys)
		res.Keys[p.fam.name+"/"+p.set] = p.keys
		res.Elements += len(p.keys)
	}
	res.Script = script.String()
	return res, nil
}

// portGrants reads the stored grants of "nftban port allow add" (access.d/port_allow.conf, one line
// port|ip|proto|timeout_seconds|comment|added_at) as elements per set name. The rules are those of
// nftban_port_allow_replay (lib/nftban_port_allow.sh): 0 seconds = permanent, an expired grant is
// left out, and a lifetime that cannot be read never becomes a permanent grant. Only a plain address
// is accepted, so that one bad line can never make nft refuse the whole ruleset.
func portGrants(opts Options, now time.Time, res *Result) map[string]map[string]string {
	out := map[string]map[string]string{}
	data, err := os.ReadFile(filepath.Join(opts.ConfigDir, "access.d", "port_allow.conf")) // #nosec G304 -- fixed name in the config directory
	if err != nil {
		if !os.IsNotExist(err) {
			res.GrantsUnread = err
		}
		return out
	}
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		f := strings.Split(line, "|")
		if len(f) < 4 {
			res.GrantsInvalid++
			continue
		}
		port, perr := strconv.ParseUint(f[0], 10, 16)
		ip, ierr := netip.ParseAddr(f[1])
		proto := strings.ToLower(f[2])
		seconds, serr := strconv.ParseUint(f[3], 10, 31)
		if perr != nil || port == 0 || ierr != nil || ip.Zone() != "" || ip.Is4In6() || serr != nil || (proto != "tcp" && proto != "udp") {
			res.GrantsInvalid++
			continue
		}
		key := fmt.Sprintf("%s . %d", ip, port)
		elem := key
		if seconds > 0 {
			life := time.Duration(seconds) * time.Second
			added, terr := time.Parse(time.RFC3339, f[len(f)-1])
			if terr != nil {
				res.GrantsInvalid++
				continue
			}
			// min: a clock that is behind at boot does not make the grant longer than it was given.
			left := min(added.Add(life).Sub(now), life) - opts.CommitMargin
			if left < time.Second {
				res.Expired++
				continue
			}
			elem = withTimeout(key, left)
		}
		set := "port_allow_" + proto + "_ipv4"
		if ip.Is6() {
			set = "port_allow_" + proto + "_ipv6"
		}
		if out[set] == nil {
			out[set] = map[string]string{}
		}
		out[set][key] = elem
	}
	return out
}

// StoredBanRanges are the ranges of one family that the stored bans, the enforced feeds and the
// country lists put into blacklist_ipv4/_ipv6 (the union below, with the filter of the set
// replace). An unban of a CIDR must leave these blocked (v1.241), so anything that exists and cannot
// be read is an error.
func StoredBanRanges(opts Options, v4 bool) ([]string, error) {
	bl4, bl6, err := blacklist.LoadAllBlacklistsComplete(opts.ConfigDir)
	if err != nil {
		return nil, fmt.Errorf("load blacklists: %w", err)
	}
	union, union6, _, err := durableUnion(opts, slices.Collect(maps.Keys(bl4)), slices.Collect(maps.Keys(bl6)), true)
	if err != nil {
		return nil, err
	}
	if !v4 {
		union = union6
	}
	kept, _ := nftsync.FilterProblematicCIDRs(union)
	return kept, nil
}

// durableUnion is the feeds + geoban + blacklist.d CIDR union the daemon's full sync
// loads into blacklist_ipv4/_ipv6 (cmd/nftband/daemon_handlers_sync.go): the feed files the
// feed authority enforces (feeds.Evaluate), every geoban.d ban file, every blacklist.d CIDR.
// An undecidable feed authority (unreadable state or feed file) is an error: the render is
// refused rather than dropping or guessing the feed protection.
//
// Country lists: a boot, reload or rebuild loads the firewall without the lists it cannot read
// (complete=false) and gets the reason in unread; with complete=true such a list is an error.
func durableUnion(opts Options, bl4, bl6 []string, complete bool) (v4, v6 []string, unread, err error) {
	_, cidr4 := splitCIDRs(bl4)
	_, cidr6 := splitCIDRs(bl6)
	v4 = append(v4, cidr4...)
	v6 = append(v6, cidr6...)

	feedsDir := filepath.Join(opts.DataDir, "feeds")
	fd, derr := feeds.Evaluate(opts.ConfigDir, opts.DataDir, opts.FeedsMaster)
	if derr != nil {
		return nil, nil, nil, fmt.Errorf("feed authority: %w", derr)
	}
	if complete && fd.DamagedErr != nil {
		return nil, nil, nil, fmt.Errorf("feed lists: %w", fd.DamagedErr)
	}
	if fd.DamagedErr != nil { // v1.242: the ranges in the firewall stay, as for a country list
		unread = fmt.Errorf("feed lists: %w", fd.DamagedErr)
	}
	if len(fd.Enforced) > 0 {
		ip4, ip6, cidrs4, cidrs6, ferr := feeds.LoadEnforcedFeeds(feedsDir, fd.Enforced)
		if ferr != nil {
			return nil, nil, nil, fmt.Errorf("load feeds: %w", ferr)
		}
		for ip := range ip4 {
			v4 = append(v4, ip+"/32")
		}
		for c := range cidrs4 {
			v4 = append(v4, c)
		}
		for ip := range ip6 {
			v6 = append(v6, ip+"/128")
		}
		for c := range cidrs6 {
			v6 = append(v6, c)
		}
	}

	geoDir := filepath.Join(opts.ConfigDir, "geoban.d")
	// v1.241: same switch as the daemon's full sync; boot, reload and rebuild agree with it.
	off, serr := util.GeobanSwitch(opts.ConfigDir)
	if serr != nil {
		serr = fmt.Errorf("geoban switch: %w", serr)
		if complete {
			return nil, nil, nil, serr
		}
		if off { // "off" may be wrong without that file
			unread = errors.Join(unread, serr)
		}
	}
	if complete || !off {
		data, gerr := CountryBans(geoDir)
		if complete && gerr != nil {
			return nil, nil, nil, gerr
		}
		unread = errors.Join(unread, gerr)
		if !off && data != nil {
			v4 = append(v4, data.IPv4...)
			v6 = append(v6, data.IPv6...)
		}
	}
	return v4, v6, unread, nil
}

// CountryBans loads the country lists in geoDir (nil: no country is listed). When the directory, a
// country file or an exception file exists and cannot be read, the error names it and the data holds
// only what can be used without it: the other countries, or nothing while an exception is unknown.
// Used by the ruleset content and by the daemon's full sync, so that both answer the same.
func CountryBans(geoDir string) (*model.SetData, error) {
	hasBans, err := hasGeobanBanFiles(geoDir)
	if err != nil {
		return nil, fmt.Errorf("country lists: %w", err)
	}
	if !hasBans {
		return nil, nil
	}
	data, err := geoban.BuildComplete(geoDir)
	if err == nil {
		return data, nil
	}
	err = fmt.Errorf("country lists: %w", err)
	readable, berr := geoban.Build(geoDir, nil)
	if berr != nil {
		return nil, err
	}
	return readable, err
}

// PermanentPrefixes returns the elements without a timeout as prefixes; a range that the kernel
// merged ("a-b") becomes the prefixes that cover exactly it.
func PermanentPrefixes(elements []Element) []string {
	var out []string
	for _, e := range elements {
		if e.HasTimeout {
			continue
		}
		if p, err := netip.ParsePrefix(e.Key); err == nil {
			out = append(out, p.Masked().String())
			continue
		}
		first, last, isRange := strings.Cut(e.Key, "-")
		if !isRange {
			last = first
		}
		from, err1 := netip.ParseAddr(first)
		to, err2 := netip.ParseAddr(last)
		if err1 != nil || err2 != nil || from.BitLen() != to.BitLen() {
			continue
		}
		for from.IsValid() && !to.Less(from) {
			p := netip.PrefixFrom(from, from.BitLen())
			end := from
			for p.Bits() > 0 { // widen while it starts at from and ends inside the range
				w := netip.PrefixFrom(from, p.Bits()-1)
				l := lastAddress(w)
				if w.Masked().Addr() != from || to.Less(l) {
					break
				}
				p, end = w, l
			}
			out = append(out, p.String())
			from = end.Next()
		}
	}
	return out
}

// lastAddress is the last address of p.
func lastAddress(p netip.Prefix) netip.Addr {
	b := p.Addr().AsSlice()
	for i := p.Bits(); i < len(b)*8; i++ {
		b[i/8] |= 1 << (7 - i%8)
	}
	a, _ := netip.AddrFromSlice(b)
	return a
}

// hasGeobanBanFiles: a directory that does not exist holds no country bans and is no error.
func hasGeobanBanFiles(dir string) (bool, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		if os.IsNotExist(err) {
			// A broken link gives ENOENT too: present, and its country bans are unknown.
			if _, lerr := os.Lstat(dir); lerr == nil {
				return false, fmt.Errorf("%s is present but cannot be opened (broken link or mount): %w", dir, err)
			}
			err = nil
		}
		return false, err
	}
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), "50-ban-") && strings.HasSuffix(e.Name(), ".conf") {
			return true, nil
		}
	}
	return false, nil
}

// splitCIDRs separates single addresses from CIDR tokens (as the daemon's
// partitionCIDRTokens does for blacklist.d).
func splitCIDRs(items []string) (singles, cidrs []string) {
	for _, it := range items {
		if strings.Contains(it, "/") {
			cidrs = append(cidrs, it)
		} else {
			singles = append(singles, it)
		}
	}
	return singles, cidrs
}

// trustPrefixes reads the trust provider caches (<data>/trust/*.txt, the files the
// daemon's whitelist load_cidrs reads).
func trustPrefixes(dir string) []netip.Prefix {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var out []netip.Prefix
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".txt") {
			continue
		}
		data, err := os.ReadFile(filepath.Join(dir, e.Name())) // #nosec G304 -- fixed NFTBan data dir
		if err != nil {
			continue
		}
		for _, line := range strings.Split(string(data), "\n") {
			line = strings.TrimSpace(line)
			if line == "" || strings.HasPrefix(line, "#") {
				continue
			}
			if !strings.Contains(line, "/") {
				if a, err := netip.ParseAddr(line); err == nil {
					out = append(out, netip.PrefixFrom(a, a.BitLen()))
				}
				continue
			}
			if p, err := netip.ParsePrefix(line); err == nil {
				out = append(out, p.Masked())
			}
		}
	}
	return out
}

// coveredBy reports whether an element (address or prefix) lies inside one of the prefixes.
func coveredBy(key string, prefixes []netip.Prefix) bool {
	if len(prefixes) == 0 {
		return false
	}
	var p netip.Prefix
	if strings.Contains(key, "/") {
		var err error
		if p, err = netip.ParsePrefix(key); err != nil {
			return false
		}
	} else {
		a, err := netip.ParseAddr(key)
		if err != nil {
			return false
		}
		p = netip.PrefixFrom(a, a.BitLen())
	}
	for _, t := range prefixes {
		if t.Bits() <= p.Bits() && t.Contains(p.Addr()) {
			return true
		}
	}
	return false
}

// carry renders a kernel element with its remaining lifetime shortened by margin.
func carry(e Element, margin time.Duration, res *Result) (string, bool) {
	if !e.HasTimeout {
		res.Carried++
		return e.Key, true
	}
	v, ok := TimedCarry(e, margin)
	if !ok {
		res.Expired++
		return "", false
	}
	res.Carried++
	return v, true
}

// TimedCarry renders a kernel element that has a timeout with its remaining lifetime,
// shortened by margin, as an nft element ("<key> timeout <n>s"); false for an element
// without a timeout or with less than a second left. The reload content (carry) and the
// daemon's unified blacklist replace (v1.236 F6) use the same rule.
func TimedCarry(e Element, margin time.Duration) (string, bool) {
	if !e.HasTimeout {
		return "", false
	}
	left := e.Remaining - margin
	if left < time.Second {
		return "", false
	}
	return withTimeout(e.Key, left), true
}

func withTimeout(key string, left time.Duration) string {
	return fmt.Sprintf("%s timeout %ds", key, int64(left/time.Second))
}

func values(m map[string]string) []string {
	out := make([]string, 0, len(m))
	for _, v := range m {
		out = append(out, v)
	}
	sort.Strings(out)
	return out
}

// writeAdds emits `add element` statements in batches of 10000 (the daemon's set-replace
// batch size, internal/setsync renderSetReplaceScript).
func writeAdds(b *strings.Builder, fam, set string, elems []string) {
	const batch = 10000
	for i := 0; i < len(elems); i += batch {
		j := i + batch
		if j > len(elems) {
			j = len(elems)
		}
		fmt.Fprintf(b, "add element %s nftban %s { %s }\n", fam, set, strings.Join(elems[i:j], ", "))
	}
}
