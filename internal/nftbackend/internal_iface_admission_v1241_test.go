// meta:name="nftbackend/internal_iface_admission_v1241_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="v1.241 row 1294: a DETECTOR ban of an address (or a prefix overlapping one) on an interface classified internal (fwd_antispoof_ifaces) is refused and logged; the same address as an ADMIN ban and as a bulk ban is admitted; an unreadable classification admits the detector ban and counts UNKNOWN; a WAN address is admitted. Injected classification reader; no netlink, no root. Documentation addresses only (a public-class address would pass the class gate; the admission decision itself is address-class independent)."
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
		name    string
		req     BanRequest
		reject  bool
		unknown bool
	}{
		{"detector, container address", BanRequest{IP: "192.0.2.67", Source: "portscan", Origin: bansource.OriginDetector}, true, false},
		{"detector, container IPv6", BanRequest{IP: "2001:db8:17:1::3", Source: "loginmon", Origin: bansource.OriginDetector}, true, false},
		{"detector, prefix overlapping the bridge", BanRequest{IP: "192.0.2.0/24", Source: "loginmon", Origin: bansource.OriginDetector}, true, false},
		{"detector by legacy label, container address", BanRequest{IP: "192.0.2.67", Source: "botscan"}, true, false},
		{"admin ban of the same address", BanRequest{IP: "192.0.2.67", Source: "manual", Origin: bansource.OriginOperator}, false, false},
		{"bulk (feed) of the same address", BanRequest{IP: "192.0.2.67", Source: "feeds", Origin: bansource.OriginBulkSync}, false, false},
		{"detector, WAN address", BanRequest{IP: "198.51.100.7", Source: "portscan", Origin: bansource.OriginDetector}, false, false},
		{"detector, WAN IPv6", BanRequest{IP: "2001:db8:5::7", Source: "portscan", Origin: bansource.OriginDetector}, false, false},
	}
	for _, c := range cases {
		reject, reason, unknown := b.detectorInternalRejection(c.req)
		if reject != c.reject || unknown != c.unknown {
			t.Errorf("%s: reject=%v unknown=%v reason=%q; want reject=%v unknown=%v", c.name, reject, unknown, reason, c.reject, c.unknown)
		}
		if reject && !strings.Contains(reason, "internal interface br-app0") {
			t.Errorf("%s: reason %q must name the interface", c.name, reason)
		}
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
