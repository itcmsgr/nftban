// =============================================================================
// NFTBan v1.240 — installed-but-inactive ufw / firewalld are not an active authority
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="extfw_dormant_v1240_test"
// meta:type="test"
// meta:description="BUG-INSTALL-ABORTS-ON-INSTALLED-BUT-INACTIVE-UFW: Ubuntu ufw.service is active (oneshot, RemainAfterExit) even when /etc/ufw/ufw.conf has ENABLED=no; Detect must not count it as an active authority (the install aborted FAILED_AUTHORITY_ABORT), DetectDormant lists it. ENABLED=yes and an unreadable ufw.conf keep the old active classification. firewalld installed but stopped is dormant; a masked unit is not listed."
// =============================================================================
package extfw

import "testing"

func TestUFWServiceActiveButConfigDisabledIsDormantNotActive(t *testing.T) {
	m := cleanMock()
	m.Services["ufw.service"] = true
	m.ServicesEnabled["ufw.service"] = true
	m.ExistingCommands["ufw"] = true
	m.Files["/etc/ufw/ufw.conf"] = []byte("# /etc/ufw/ufw.conf\n#\nENABLED=no\nLOGLEVEL=low\n")
	res := Detect(m, newTestLogger())
	if len(res.Active) != 0 || res.Authoritative != NameNone {
		t.Fatalf("inactive ufw counted as active authority: %+v", res)
	}
	d := DetectDormant(m)
	if len(d) != 1 || d[0].Name != NameUFW || d[0].Unit != "ufw.service" {
		t.Fatalf("dormant ufw not listed: %+v", d)
	}
}

func TestUFWEnabledStaysActive(t *testing.T) {
	for name, conf := range map[string][]byte{
		"ENABLED=yes":     []byte("ENABLED=yes\n"),
		"quoted yes":      []byte("ENABLED=\"yes\"\n"),
		"unreadable conf": nil,
	} {
		m := cleanMock()
		m.Services["ufw.service"] = true
		m.ExistingCommands["ufw"] = true
		if conf != nil {
			m.Files["/etc/ufw/ufw.conf"] = conf
		}
		res := Detect(m, newTestLogger())
		if res.Authoritative != NameUFW {
			t.Fatalf("%s: active ufw must stay the authority: %+v", name, res)
		}
		if d := DetectDormant(m); len(d) != 0 {
			t.Fatalf("%s: an active ufw is not dormant: %+v", name, d)
		}
	}
}

func TestFirewalldInstalledStoppedIsDormant(t *testing.T) {
	m := cleanMock()
	m.ExistingCommands["firewall-cmd"] = true
	m.ServicesEnabled["firewalld.service"] = true
	if res := Detect(m, newTestLogger()); len(res.Active) != 0 {
		t.Fatalf("stopped firewalld counted as active: %+v", res)
	}
	d := DetectDormant(m)
	if len(d) != 1 || d[0].Name != NameFirewalld {
		t.Fatalf("dormant firewalld not listed: %+v", d)
	}
	// already masked (symlink to /dev/null reads empty): nothing left to do
	m.Files["/etc/systemd/system/firewalld.service"] = []byte{}
	if d := DetectDormant(m); len(d) != 0 {
		t.Fatalf("masked firewalld listed: %+v", d)
	}
	// running firewalld is a conflict, not dormant
	m2 := cleanMock()
	m2.ExistingCommands["firewall-cmd"] = true
	m2.Services["firewalld.service"] = true
	if d := DetectDormant(m2); len(d) != 0 {
		t.Fatalf("active firewalld listed as dormant: %+v", d)
	}
}

func TestNoFirewallInstalledNothingDormant(t *testing.T) {
	if d := DetectDormant(cleanMock()); len(d) != 0 {
		t.Fatalf("clean host: %+v", d)
	}
}
