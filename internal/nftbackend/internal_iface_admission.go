// =============================================================================
// NFTBan - detector ban admission: internal-interface sources (v1.241 row 1294)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="nftbackend/internal_iface_admission"
// meta:type="core"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 row 1294 (owner 2026-12-16): automatic bans apply to WAN/untrusted ingress; internal container traffic is governed by the forward policy. A DETECTOR ban (bansource DetectorEphemeral) of an address on an interface classified internal by the existing forward classification (kernel set fwd_antispoof_ifaces = egress bridges + route-row in-interfaces) is refused and logged. Admin (ManualPersistent) and bulk (ReplaceManaged) bans are unchanged. Not a whitelist entry and not an exemption hole. When the classification cannot be read the ban is ADMITTED and the check is logged UNKNOWN (a ban is the conservative outcome)."
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================

package nftbackend

import (
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"os/exec"
	"strings"

	"github.com/itcmsgr/nftban/internal/bansource"
)

// internalIfaceSet is the existing forward classification of internal interfaces.
const internalIfaceSet = "fwd_antispoof_ifaces"

// internalPrefixesFunc returns the address prefixes of the interfaces classified internal for
// one family (true = IPv6), with the interface that owns each prefix. An error means the
// classification could not be read (UNKNOWN).
type internalPrefixesFunc func(v6 bool) (map[netip.Prefix]string, error)

// readInternalPrefixes reads the kernel set fwd_antispoof_ifaces of the family's nftban table
// and the addresses of those interfaces. Read-only.
func readInternalPrefixes(v6 bool) (map[netip.Prefix]string, error) {
	fam := "ip"
	if v6 {
		fam = "ip6"
	}
	out, err := exec.Command("nft", "-j", "list", "set", fam, "nftban", internalIfaceSet).Output()
	if err != nil {
		return nil, fmt.Errorf("nft list set %s nftban %s: %v", fam, internalIfaceSet, err)
	}
	var doc struct {
		Nftables []struct {
			Set *struct {
				Elem []json.RawMessage `json:"elem"`
			} `json:"set"`
		} `json:"nftables"`
	}
	if err := json.Unmarshal(out, &doc); err != nil {
		return nil, fmt.Errorf("nft -j list set %s nftban %s: unparseable: %v", fam, internalIfaceSet, err)
	}
	found := false
	res := map[netip.Prefix]string{}
	for _, o := range doc.Nftables {
		if o.Set == nil {
			continue
		}
		found = true
		for _, raw := range o.Set.Elem {
			var name string
			if json.Unmarshal(raw, &name) != nil || name == "" {
				return nil, fmt.Errorf("set %s: element %s is not an interface name", internalIfaceSet, string(raw))
			}
			ifc, err := net.InterfaceByName(name)
			if err != nil {
				continue // a classified bridge that is absent now (Compose down) has no addresses
			}
			addrs, err := ifc.Addrs()
			if err != nil {
				return nil, fmt.Errorf("interface %s: addresses unreadable: %v", name, err)
			}
			for _, a := range addrs {
				ipn, ok := a.(*net.IPNet)
				if !ok {
					continue
				}
				p, ok := netip.AddrFromSlice(ipn.IP)
				if !ok {
					continue
				}
				p = p.Unmap()
				if p.Is6() != v6 || p.IsLinkLocalUnicast() {
					continue
				}
				bits, _ := ipn.Mask.Size()
				res[netip.PrefixFrom(p, bits).Masked()] = name
			}
		}
	}
	if !found {
		return nil, fmt.Errorf("nft -j list set %s nftban %s: no set in the output", fam, internalIfaceSet)
	}
	return res, nil
}

// detectorInternalRejection decides the admission of one ban request: reject=true when a
// DETECTOR ban targets an address (or a prefix overlapping one) on an internal interface.
// unknown=true when the classification could not be read: the ban is then admitted.
// Any other kind of ban is never examined.
func (b *Backend) detectorInternalRejection(req BanRequest) (reject bool, reason string, unknown bool) {
	if bansource.Resolve(req.Source, req.Origin) != bansource.DetectorEphemeral {
		return false, "", false
	}
	var target netip.Prefix
	if strings.Contains(req.IP, "/") {
		p, err := netip.ParsePrefix(strings.TrimSpace(req.IP))
		if err != nil {
			return false, "", false
		}
		target = p.Masked()
	} else {
		a, err := netip.ParseAddr(strings.TrimSpace(req.IP))
		if err != nil {
			return false, "", false
		}
		a = a.Unmap()
		target = netip.PrefixFrom(a, a.BitLen())
	}
	read := b.internalPrefixes
	if read == nil {
		read = readInternalPrefixes
	}
	prefixes, err := read(target.Addr().Is6())
	if err != nil {
		return false, err.Error(), true
	}
	for p, ifname := range prefixes {
		if p.Overlaps(target) {
			return true, fmt.Sprintf("detector source on internal interface %s (%s)", ifname, p), false
		}
	}
	return false, "", false
}
