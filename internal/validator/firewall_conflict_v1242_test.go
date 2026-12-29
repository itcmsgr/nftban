// =============================================================================
// NFTBan v1.242 - test: a live conflict is never PROTECTED, and never breaks a rebuild
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="validator-firewall-conflict-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="ufw by its own switch, firewalld, iptables services and fail2ban running or enabled at boot give an error finding (DEGRADED); stopped and disabled software gives none; inside a rebuild the finding is a warning."
// meta:inventory.files="internal/validator/firewall_conflict.go"
// meta:inventory.privileges="none"
// =============================================================================
package validator

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestFirewallConflict_Detection(t *testing.T) {
	oc, ob, os1, oe := ufwConfPath, ufwBinPath, conflictUnitState, conflictUnitEnabled
	t.Cleanup(func() { ufwConfPath, ufwBinPath, conflictUnitState, conflictUnitEnabled = oc, ob, os1, oe })
	for _, c := range []struct {
		name, ufw string
		noBin     bool
		running   string
		enabled   map[string]string
		want      string
	}{
		{name: "nothing"},
		{name: "ufw on", ufw: "ENABLED=yes\n", want: "ufw (switched on)"},
		{name: "ufw off, its unit runs", ufw: "ENABLED=no\n", running: "ufw.service"},
		{name: "ufw commented", ufw: "#ENABLED=yes\n"},
		{name: "ufw removed, file left", ufw: "ENABLED=yes\n", noBin: true},
		{name: "fail2ban runs only", running: "fail2ban.service", want: "fail2ban (running)"},
		{name: "firewalld at boot only", enabled: map[string]string{"firewalld.service": "enabled"}, want: "firewalld (starts at boot)"},
		{name: "stopped and disabled", enabled: map[string]string{"firewalld.service": "disabled", "fail2ban.service": "masked"}},
		{name: "two", running: "firewalld.service fail2ban.service", enabled: map[string]string{"fail2ban.service": "enabled"},
			want: "firewalld (running), fail2ban (running, starts at boot)"},
	} {
		t.Run(c.name, func(t *testing.T) {
			d := t.TempDir()
			ufwConfPath, ufwBinPath = filepath.Join(d, "ufw.conf"), filepath.Join(d, "ufw")
			if c.ufw != "" {
				if err := os.WriteFile(ufwConfPath, []byte(c.ufw), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			if !c.noBin {
				if err := os.WriteFile(ufwBinPath, nil, 0o700); err != nil { // #nosec G306 -- must be executable
					t.Fatal(err)
				}
			}
			conflictUnitState = func(u string) RuntimeState {
				if strings.Contains(" "+c.running+" ", " "+u+" ") {
					return RuntimeRunning
				}
				return RuntimeStopped
			}
			conflictUnitEnabled = func(u string) (string, bool) { s, ok := c.enabled[u]; return s, ok }
			if got := strings.Join(detectFirewallConflicts(), ", "); got != c.want {
				t.Fatalf("got %q, want %q", got, c.want)
			}
		})
	}
}

func TestFirewallConflict_Verdict(t *testing.T) {
	if firewallConflictFinding(nil) != nil {
		t.Fatal("no conflict must give no finding")
	}
	verdict := func(f *Finding) Status {
		r := &ValidationResult{Families: []FamilyResult{{Status: StatusProtected}}}
		r.Findings = append(r.Findings, *f)
		return evaluateOverallStatus(r)
	}
	for _, f := range []func() *Finding{
		func() *Finding { return firewallConflictFinding([]string{"ufw (switched on)"}) },
		func() *Finding { return csfConflictFinding(CSFConflictResult{State: CSFPresent, Evidence: []string{"x"}}) },
	} {
		t.Setenv("NFTBAN_VALIDATE_IN_REBUILD", "")
		if got := verdict(conflictSeverity(f())); got != StatusDegraded {
			t.Errorf("beside a conflict the verdict is %s, want degraded", got)
		}
		t.Setenv("NFTBAN_VALIDATE_IN_REBUILD", "1")
		if got := verdict(conflictSeverity(f())); got == StatusDegraded || got == StatusDown {
			t.Errorf("inside a rebuild a conflict must not decide, got %s", got)
		}
	}
	// ValidateKernel needs a live host: the call is checked in the source, as for CSF.
	if !strings.Contains(readSourceStripped(t, "validator.go"), "firewallConflictFinding(detectFirewallConflicts())") {
		t.Error("ValidateKernel does not ask for firewall conflicts")
	}
}
