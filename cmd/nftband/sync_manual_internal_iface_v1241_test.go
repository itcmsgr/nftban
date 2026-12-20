// meta:name="nftband/sync_manual_internal_iface_v1241_test" meta:type="test" meta:version="1.0.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="v1.241 row 1305 (sync limb, owner FINAL 2026-12-16): the blacklist.d -> manual set sync skips an entry on an internal interface (the decision Backend.Ban applies), still applies a WAN entry, admits on an UNKNOWN classification, keeps the class and exemption guards first, and the full-sync handler wires the backend filter after the exemption. In-memory unit test, reserved documentation IPs, no traffic/firewall change; the class gate is injected (documentation addresses would be refused by the real one first)."
package main

import (
	"os"
	"strings"
	"testing"
)

func TestManualBannable_InternalInterfaceSkipped(t *testing.T) {
	admitClass := func(string) (bool, string) { return false, "" }
	notExempt := func(string) (bool, string) { return false, "" }
	internal := func(ip string) (bool, string, bool) {
		if strings.HasPrefix(ip, "192.0.2.") {
			return true, ip + "/32 on internal interface br-app0 (192.0.2.64/26)", false
		}
		return false, "", false
	}
	got := manualBannable("IPv4", []string{"192.0.2.67", "198.51.100.7", "203.0.113.9"}, admitClass, notExempt, internal)
	if strings.Join(got, ",") != "198.51.100.7,203.0.113.9" {
		t.Fatalf("manualBannable = %v; want the internal entry skipped and both WAN entries applied", got)
	}
}

func TestManualBannable_UnknownAdmits(t *testing.T) {
	got := manualBannable("IPv4", []string{"192.0.2.67", "198.51.100.7"},
		func(string) (bool, string) { return false, "" },
		func(string) (bool, string) { return false, "" },
		func(string) (bool, string, bool) { return false, "nft list set ip nftban fwd_antispoof_ifaces: exit status 1", true })
	if len(got) != 2 {
		t.Fatalf("UNKNOWN classification: manualBannable = %v; want both admitted", got)
	}
}

func TestManualBannable_ClassAndExemptFirst(t *testing.T) {
	asked := []string{}
	got := manualBannable("IPv4", []string{"192.0.2.1", "192.0.2.2", "198.51.100.7"},
		func(ip string) (bool, string) { return ip == "192.0.2.1", "class" },
		func(ip string) (bool, string) { return ip == "192.0.2.2", "whitelist" },
		func(ip string) (bool, string, bool) { asked = append(asked, ip); return false, "", false })
	if strings.Join(got, ",") != "198.51.100.7" || strings.Join(asked, ",") != "198.51.100.7" {
		t.Fatalf("got=%v internal asked for %v; want class/exempt skips before the internal check", got, asked)
	}
}

// The full-sync handler must pass the backend's internal-interface filter, per family.
func TestFullSync_WiresInternalIfaceFilter(t *testing.T) {
	src, err := os.ReadFile("daemon_handlers_sync.go")
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	if !strings.Contains(string(src), `manualBannable(family, ips, netutil.EnforcementClassReject, d.backend.IsExempt, d.backend.InternalIfaceSyncFilter(family == "IPv6"))`) {
		t.Fatal("full sync: the blacklist.d filter must call manualBannable with d.backend.InternalIfaceSyncFilter")
	}
}
