// =============================================================================
// NFTBan v1.240 — UFW takeover plan: access-change preview, review list, plan id
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="extfw_ufwplan_v1240_test"
// meta:type="test"
// meta:description="FEAT-TAKEOVER-EXPLICIT-CHOICE-AND-ACCESS-PREVIEW: BuildUFWPlan compares UFW's user rules (v4 and v6) and default policy with NFTBan's inbound ports: a UFW deny on a port NFTBan accepts is an access change on IPv4 and IPv6; a port only NFTBan accepts changes from the default policy; a UFW allow NFTBan does not accept changes to drop; rules with an interface, a source, a port range or an application profile are 'Requires review'; the plan id changes when a rule changes."
// =============================================================================
package extfw

import (
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

func ufwPlanMock(user4, user6 string) *executor.MockExecutor {
	m := executor.NewMockExecutor()
	m.Files["/etc/default/ufw"] = []byte("IPV6=yes\nDEFAULT_INPUT_POLICY=\"DROP\"\nDEFAULT_OUTPUT_POLICY=\"ACCEPT\"\n")
	m.Files["/etc/ufw/user.rules"] = []byte(user4)
	m.Files["/etc/ufw/user6.rules"] = []byte(user6)
	return m
}

const (
	u4 = "### RULES ###\n\n### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in\n-A ufw-user-input -p tcp --dport 22 -j ACCEPT\n\n" +
		"### tuple ### deny tcp 80 0.0.0.0/0 any 0.0.0.0/0 in\n### tuple ### reject tcp 2222 0.0.0.0/0 any 0.0.0.0/0 in\n" +
		"### tuple ### allow tcp 8443 0.0.0.0/0 any 0.0.0.0/0 in\n" +
		"### tuple ### allow tcp 3306 0.0.0.0/0 any 192.0.2.0/24 in\n" +
		"### tuple ### allow tcp 6000:6007 0.0.0.0/0 any 0.0.0.0/0 in\n" +
		"### tuple ### allow tcp 25 0.0.0.0/0 any 0.0.0.0/0 in_eth1\n" +
		"### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 OpenSSH - in\n"
	u6 = "### tuple ### allow tcp 22 ::/0 any ::/0 in\n### tuple ### deny tcp 80 ::/0 any ::/0 in\n### tuple ### reject tcp 2222 ::/0 any ::/0 in\n### tuple ### allow tcp 8443 ::/0 any ::/0 in\n"
)

func TestUFWPlanAccessChanges(t *testing.T) {
	p := BuildUFWPlan(ufwPlanMock(u4, u6), NftbanInbound{TCP: []int{22, 80, 443}})
	all := strings.Join(p.Lines(), "\n")
	for _, want := range []string{
		"TCP/80 — access change on IPv4 and IPv6. UFW drops today; with the NFTBan policy the port will accept. The original rule is in the backup.",
		"TCP/443 — access change on IPv4 and IPv6. UFW drops (default policy) today; with the NFTBan policy the port will accept.",
		"TCP/8443 — access change on IPv4 and IPv6. UFW accepts today; with the NFTBan policy the port will drop.",
		"Requires review: IPv4: allow tcp 3306 0.0.0.0/0 any 192.0.2.0/24 in (source/destination restriction)",
		"Requires review: IPv4: allow tcp 6000:6007 0.0.0.0/0 any 0.0.0.0/0 in (port 6000:6007 is not a single port)",
		"Requires review: IPv4: allow tcp 25 0.0.0.0/0 any 0.0.0.0/0 in_eth1 (direction/interface in_eth1)",
		"Requires review: IPv4: allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 OpenSSH - in (application profile or extra fields)",
	} {
		if !strings.Contains(all, want) {
			t.Fatalf("missing %q in:\n%s", want, all)
		}
	}
	// 22 accepted by both, 2222 dropped/rejected by both: no access change
	for _, notWant := range []string{"TCP/22 —", "TCP/2222 —"} {
		if strings.Contains(all, notWant) {
			t.Fatalf("unexpected change %q in:\n%s", notWant, all)
		}
	}
	if len(p.ID) != 12 {
		t.Fatalf("plan id %q", p.ID)
	}
}

func TestUFWPlanIDChangesWithRules(t *testing.T) {
	a := BuildUFWPlan(ufwPlanMock(u4, u6), NftbanInbound{TCP: []int{22, 80, 443}})
	b := BuildUFWPlan(ufwPlanMock(u4, u6), NftbanInbound{TCP: []int{22, 80, 443}})
	c := BuildUFWPlan(ufwPlanMock(u4+"### tuple ### deny tcp 443 0.0.0.0/0 any 0.0.0.0/0 in\n", u6), NftbanInbound{TCP: []int{22, 80, 443}})
	d := BuildUFWPlan(ufwPlanMock(u4, u6), NftbanInbound{TCP: []int{22, 443}})
	if a.ID != b.ID || a.ID == c.ID || a.ID == d.ID {
		t.Fatalf("plan ids: same input %s/%s, changed rule %s, changed policy %s", a.ID, b.ID, c.ID, d.ID)
	}
}

func TestUFWPlanUnknownInputsAreReview(t *testing.T) {
	m := executor.NewMockExecutor() // no files at all
	p := BuildUFWPlan(m, NftbanInbound{TCP: []int{22}})
	all := strings.Join(p.Lines(), "\n")
	if !strings.Contains(all, "Requires review: /etc/ufw/user.rules could not be read") || !strings.Contains(all, "default input policy unknown") {
		t.Fatalf("unknown inputs not listed for review:\n%s", all)
	}
	if strings.Contains(all, "— access change") {
		t.Fatalf("a change was guessed from unknown inputs:\n%s", all)
	}
}
