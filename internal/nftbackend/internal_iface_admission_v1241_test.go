// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftbackend/internal_iface_admission_v1241_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="v1.241 row 1294 (owner FINAL 2026-12-16): a ban of ANY kind (detector, admin, bulk) of an address, or a prefix inside one, on an interface classified internal (fwd_antispoof_ifaces) is refused; the admin refusal names the route drop command; a wider prefix that only covers the bridge subnet and WAN addresses are admitted; PersistRefusal refuses internal and non-bannable addresses before blacklist.d is written and precedes PersistBan in the handler; an unreadable classification admits and counts UNKNOWN. Injected classification reader; no netlink, no root. Documentation addresses only (a public-class address would pass the class gate; the admission decision itself is address-class independent)."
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

// PersistRefusal: the CLI persists a permanent ban before the kernel ban; an internal or
// non-bannable address must be refused there too, so nothing is written to blacklist.d.
func TestInternalIfaceAdmission_PersistRefusal(t *testing.T) {
	// Test addresses stay in documentation/private ranges, which the class gate refuses first;
	// the internal-interface decision itself is TestInternalIfaceAdmission_Decision. Here: the
	// persist gate refuses what Ban refuses, and the handler asks it before writing.
	b := &Backend{internalPrefixes: internalReader}
	for _, ip := range []string{"10.1.2.3", "192.0.2.67", "2001:db8:17:1::3"} {
		if r, why := b.PersistRefusal(ip, "manual"); !r || why == "" {
			t.Errorf("PersistRefusal(%s): refused=%v why=%q; want refused with a reason", ip, r, why)
		}
	}
	src, err := os.ReadFile("internal_iface_admission.go")
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if !strings.Contains(string(src), "b.detectorInternalRejection(BanRequest{IP: ip, Source: source, Origin: bansource.OriginOperator})") {
		t.Error("PersistRefusal must apply the same internal-interface decision as Ban, as an operator ban")
	}
	h, err := os.ReadFile("../../cmd/nftband/daemon_handlers_elements.go")
	if err != nil {
		t.Fatalf("read the persist handler: %v", err)
	}
	gate, write := strings.Index(string(h), "d.backend.PersistRefusal(ip, source)"), strings.Index(string(h), "persistence.PersistBan(configDir, ip, reason, source)")
	if gate < 0 || write < 0 || gate > write {
		t.Fatalf("handlePersistBanRequest: PersistRefusal at %d must precede PersistBan at %d", gate, write)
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
