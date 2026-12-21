// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftbackend/internal_iface_admission_v1241_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="v1.241 row 1294 (owner FINAL 2026-12-16): a ban of ANY kind (detector, admin, bulk) of an address, or a prefix inside one, on an interface classified internal (fwd_antispoof_ifaces) is refused; the admin refusal names the route drop command; a wider prefix that only covers the bridge subnet and WAN addresses are admitted; the blacklist.d sync filter (row 1305 sync limb) makes the same decision, reads the classification once per family and counts skips/UNKNOWN in Ban's stats (refused admin bans are not persisted by nftban-core: cmd_ban.go persists only after nftband accepts, row 1305); an unreadable classification admits and counts UNKNOWN. Injected classification reader; no netlink, no root. Documentation addresses only (a public-class address would pass the class gate; the admission decision itself is address-class independent)."
package nftbackend

import (
	"errors"
	"net/netip"
	"os"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/bansource"
)

func internalReader(v6 bool) (map[netip.Prefix]string, error) {
	if v6 {
		return map[netip.Prefix]string{netip.MustParsePrefix("2001:db8:17:1::/64"): "br-app0"}, nil
	}
	return map[netip.Prefix]string{netip.MustParsePrefix("192.0.2.64/26"): "br-app0"}, nil
}

func TestInternalIfaceAdmission_Decision(t *testing.T) {
	b := &Backend{internalPrefixes: internalReader}
	cases := []struct {
		name   string
		req    BanRequest
		reject bool
		hint   bool // the admin refusal names the route drop command
	}{
		{"detector, container address", BanRequest{IP: "192.0.2.67", Source: "portscan", Origin: bansource.OriginDetector}, true, false},
		{"detector, container IPv6", BanRequest{IP: "2001:db8:17:1::3", Source: "loginmon", Origin: bansource.OriginDetector}, true, false},
		{"detector by legacy label, container address", BanRequest{IP: "192.0.2.67", Source: "botscan"}, true, false},
		// owner FINAL 2026-12-16: internal networks get port/route policy only, admin bans included.
		{"admin ban of the container address", BanRequest{IP: "192.0.2.67", Source: "manual", Origin: bansource.OriginOperator}, true, true},
		{"admin ban of the container IPv6", BanRequest{IP: "2001:db8:17:1::3", Source: "manual", Origin: bansource.OriginOperator}, true, true},
		{"admin CIDR inside the bridge subnet", BanRequest{IP: "192.0.2.64/27", Source: "manual", Origin: bansource.OriginOperator}, true, true},
		{"admin CIDR equal to the bridge subnet", BanRequest{IP: "192.0.2.64/26", Source: "manual", Origin: bansource.OriginOperator}, true, true},
		{"bulk (feed) of the container address", BanRequest{IP: "192.0.2.67", Source: "feeds", Origin: bansource.OriginBulkSync}, true, true},
		// A wider prefix that only COVERS the bridge subnet is a WAN range too: refusing it would
		// drop its WAN part; the template keeps every ban match off internal ingress instead.
		{"admin CIDR covering the bridge subnet (wider)", BanRequest{IP: "192.0.2.0/24", Source: "manual", Origin: bansource.OriginOperator}, false, false},
		{"detector, prefix covering the bridge (wider)", BanRequest{IP: "192.0.2.0/24", Source: "loginmon", Origin: bansource.OriginDetector}, false, false},
		{"detector, WAN address", BanRequest{IP: "198.51.100.7", Source: "portscan", Origin: bansource.OriginDetector}, false, false},
		{"admin, WAN address", BanRequest{IP: "198.51.100.7", Source: "manual", Origin: bansource.OriginOperator}, false, false},
		{"detector, WAN IPv6", BanRequest{IP: "2001:db8:5::7", Source: "portscan", Origin: bansource.OriginDetector}, false, false},
	}
	for _, c := range cases {
		reject, reason, unknown := b.detectorInternalRejection(c.req)
		if reject != c.reject || unknown {
			t.Errorf("%s: reject=%v unknown=%v reason=%q; want reject=%v unknown=false", c.name, reject, unknown, reason, c.reject)
		}
		if reject && !strings.Contains(reason, "internal interface br-app0") {
			t.Errorf("%s: reason %q must name the interface", c.name, reason)
		}
		if c.hint != strings.Contains(reason, "internal network: use port/route policy (nftban firewall forward allow route … --action drop)") {
			t.Errorf("%s: reason %q: route-policy hint present=%v, want %v", c.name, reason, !c.hint, c.hint)
		}
	}
}

// v1.241 row 1305 (sync limb): the blacklist.d -> manual set sync applies the SAME decision as
// Ban (an entry is an operator entry), reads the classification once per family, counts a skip /
// an UNKNOWN in Ban's stats, and admits on UNKNOWN.
func TestInternalIfaceSyncFilter_SameDecisionAsBan(t *testing.T) {
	reads := 0
	b := &Backend{internalPrefixes: func(v6 bool) (map[netip.Prefix]string, error) { reads++; return internalReader(v6) }}
	f4, f6 := b.InternalIfaceSyncFilter(false), b.InternalIfaceSyncFilter(true)
	for _, c := range []struct {
		ip     string
		f      func(string) (bool, string, bool)
		reject bool
	}{
		{"192.0.2.67", f4, true},       // container address (internal bridge)
		{"192.0.2.64/27", f4, true},    // CIDR inside the bridge subnet
		{"2001:db8:17:1::3", f6, true}, // container IPv6
		{"198.51.100.7", f4, false},    // WAN
		{"192.0.2.0/24", f4, false},    // wider prefix that only covers the bridge
		{"2001:db8:5::7", f6, false},   // WAN IPv6
		{"2001:db8:17:1::/80", f6, true},
		{"198.51.100.0/24", f4, false},
	} {
		reject, reason, unknown := c.f(c.ip)
		if reject != c.reject || unknown {
			t.Errorf("sync filter %s: reject=%v unknown=%v reason=%q; want reject=%v", c.ip, reject, unknown, reason, c.reject)
		}
		want, _, _ := b.detectorInternalRejection(BanRequest{IP: c.ip, Source: "manual", Origin: bansource.OriginOperator})
		if reject != want {
			t.Errorf("sync filter %s: reject=%v, Ban's decision=%v; must be the same", c.ip, reject, want)
		}
		if reject && !strings.Contains(reason, "internal interface br-app0") {
			t.Errorf("sync filter %s: reason %q must name the interface", c.ip, reason)
		}
	}
	// The last two rows are blacklist.d CIDR entries (IPv6 inside the bridge subnet, WAN IPv4).
	if reads != 2+8 { // 2 filters (one read each) + 8 detectorInternalRejection comparisons above
		t.Errorf("classification reads = %d, want 10 (one per filter, not one per entry)", reads)
	}
	if b.stats.InternalIfaceSkips != 4 || b.stats.InternalIfaceUnknown != 0 {
		t.Errorf("stats skips=%d unknown=%d; want 4 / 0", b.stats.InternalIfaceSkips, b.stats.InternalIfaceUnknown)
	}
}

func TestInternalIfaceSyncFilter_UnreadableAdmitsAndCountsUnknown(t *testing.T) {
	b := &Backend{internalPrefixes: func(bool) (map[netip.Prefix]string, error) {
		return nil, errors.New("nft list set ip nftban fwd_antispoof_ifaces: exit status 1")
	}}
	f := b.InternalIfaceSyncFilter(false)
	for _, ip := range []string{"192.0.2.67", "198.51.100.7"} {
		if reject, reason, unknown := f(ip); reject || !unknown || reason == "" {
			t.Errorf("unreadable classification %s: reject=%v unknown=%v reason=%q; want admit + UNKNOWN", ip, reject, unknown, reason)
		}
	}
	if b.stats.InternalIfaceUnknown != 2 || b.stats.InternalIfaceSkips != 0 {
		t.Errorf("stats unknown=%d skips=%d; want 2 / 0", b.stats.InternalIfaceUnknown, b.stats.InternalIfaceSkips)
	}
}

func TestInternalIfaceAdmission_UnreadableAdmitsAndReportsUnknown(t *testing.T) {
	b := &Backend{internalPrefixes: func(bool) (map[netip.Prefix]string, error) {
		return nil, errors.New("nft list set ip nftban fwd_antispoof_ifaces: exit status 1")
	}}
	reject, reason, unknown := b.detectorInternalRejection(BanRequest{IP: "192.0.2.67", Source: "portscan", Origin: bansource.OriginDetector})
	if reject || !unknown || reason == "" {
		t.Fatalf("unreadable classification: reject=%v unknown=%v reason=%q; want admit + UNKNOWN with the cause", reject, unknown, reason)
	}
}

// Ban() runs the check after the address-class gate and before the never-ban exemption, so a
// refusal happens before any set write. (A Ban()-level arm would need a public-class address;
// test addresses stay in documentation ranges, which the class gate refuses first.)
func TestInternalIfaceAdmission_WiredIntoBan(t *testing.T) {
	src, err := os.ReadFile("backend.go")
	if err != nil {
		t.Fatalf("read backend.go: %v", err)
	}
	s := string(src)
	ban := strings.Index(s, "func (b *Backend) Ban(")
	class := strings.Index(s[ban:], "netutil.EnforcementClassReject(req.IP)")
	check := strings.Index(s[ban:], "b.detectorInternalRejection(req)")
	exempt := strings.Index(s[ban:], "b.exempt.IsExempt(req.IP)")
	write := strings.Index(s[ban:], "AddIPWithTimeout(")
	if ban < 0 || class < 0 || check < 0 || exempt < 0 || write < 0 || !(class < check && check < exempt && exempt < write) {
		t.Fatalf("Ban order: class=%d internal=%d exempt=%d write=%d; want class < internal < exempt < write", class, check, exempt, write)
	}
}
