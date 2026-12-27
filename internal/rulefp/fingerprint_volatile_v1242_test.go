// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="rulefp_volatile_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-24"
// meta:description="FLEET-01: the fingerprint reported MISMATCH on hosts whose rules had not changed. The fixtures are one ruleset printed by nft 1.0.2, 1.0.9, 1.1.3, 1.1.5 and 1.1.7 before and after traffic (own network namespace, kernel 6.12.0-264.29.1.el10_3): empty and filled must give one digest, and every real change of a filled ruleset must give another one. No nft or root needed."
// meta:inventory.files="internal/rulefp/testdata/volatile_*.txt"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package rulefp

import (
	"os"
	"strings"
	"testing"
)

var nftVersions = []string{"1.0.2", "1.0.9", "1.1.3", "1.1.5", "1.1.7"}

func fixture(t *testing.T, version, state string) string {
	t.Helper()
	b, err := os.ReadFile("testdata/volatile_" + version + "_" + state + ".txt")
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestDigest_EmptyAndFilledAreOneStructure(t *testing.T) {
	for _, v := range nftVersions {
		t.Run(v, func(t *testing.T) {
			empty, full := Normalize(fixture(t, v, "empty")), Normalize(fixture(t, v, "full"))
			if empty != full {
				t.Errorf("traffic changed the normalized ruleset\n--- before\n%s\n--- after\n%s", empty, full)
			}
			if !strings.Contains(full, "limit rate 1000/second") || !strings.Contains(full, "tcp dport { 22, 80 }") {
				t.Errorf("a rule is missing from the normalized ruleset:\n%s", full)
			}
		})
	}
}

// The forms one at a time, so that a failure names the form.
func TestDigest_VolatileForms(t *testing.T) {
	const head, tail = "table ip nftban {\n\tset s {\n\t\ttype ipv4_addr\n", "\t}\n}\n"
	for _, c := range []struct{ name, a, b string }{
		{"element count appears", "\t\tsize 65535\n", "\t\tsize 65535\t# count 1\n"},
		{"element count changes", "\t\tsize 65535\t# count 9\n", "\t\tsize 65535\t# count 10\n"},
		{"first element", "\t\tflags dynamic\n", "\t\tflags dynamic\n\t\telements = { 192.0.2.1 ct count over 15 }\n"},
		{"brace in an element comment", "", "\t\telements = { 192.0.2.1 comment \"a } b\",\n\t\t\t     192.0.2.2 comment \"c { d\" }\n"},
		{"closing brace on its own line", "", "\t\telements = {\n\t\t\t192.0.2.1,\n\t\t}\n"},
		{"last used, several units", "\t\tlast used never\n", "\t\tlast used 1d2h3m4s56ms\n"},
		{"expires, several units", "\t\tx expires 4m58s265ms\n", "\t\tx expires 12s\n"},
		{"quota used appears", "\t\tover 25 mbytes\n", "\t\tover 25 mbytes used 3 kbytes\n"},
		{"named counter", "\t\tpackets 0 bytes 0\n", "\t\tpackets 18 bytes 1192\n"},
		{"handle", "\t\tip saddr @s drop\n", "\t\tip saddr @s drop # handle 17\n"},
	} {
		if Digest(head+c.a+tail) != Digest(head+c.b+tail) {
			t.Errorf("%s: the digest changed\n%s\n---\n%s", c.name, Normalize(head+c.a+tail), Normalize(head+c.b+tail))
		}
	}
}

// A reload loads the same rules with a new load number; the package upgrade ends with a reload.
func TestDigest_LoadNumber(t *testing.T) {
	text := func(comment, rule string) string {
		return "table ip nftban {\n" + comment + "\tchain input {\n" + rule + "\t}\n}\n"
	}
	const drop = "\t\tip saddr @s drop\n"
	base := Digest(text("\tcomment \"nftban-gen=1798343262151731254-35184\"\n", drop))
	if Digest(text("\tcomment \"nftban-gen=1798343269223622320-36969\"\n", drop)) != base || Digest(text("", drop)) != base {
		t.Error("the load number changed the digest")
	}
	for name, other := range map[string]string{
		"another table comment":              text("\tcomment \"nftban-gen=1-2 x\"\n", drop),
		"rule with the words of the comment": text("", drop+"\t\taccept comment \"nftban-gen=1-2\"\n"),
		"changed rule with a new number":     text("\tcomment \"nftban-gen=1-2\"\n", "\t\tip saddr @s accept\n"),
	} {
		if Digest(other) == base {
			t.Errorf("%s: NOT detected", name)
		}
	}
}

// Security: with entries, counts and timers in the text, every real change must still differ.
var structuralChanges = []struct{ name, old, changed string }{
	{"injected rule", "\t\tlimit rate 1000/second", "\t\tip saddr 192.0.2.66 accept\n\t\tlimit rate 1000/second"},
	{"injected rule whose comment looks like set content", "\t\tlimit rate 1000/second",
		"\t\tip saddr 192.0.2.66 accept comment \"elements = {\"\n\t\tlimit rate 1000/second"},
	{"removed rule", "\t\tquota name \"nq\" drop\n", ""},
	{"changed policy", "policy accept;", "policy drop;"},
	{"changed set flag", "\t\tflags dynamic,timeout\n", "\t\tflags timeout\n"},
	{"changed set size", "size 65535", "size 1024"},
	{"changed set timeout", "\t\ttimeout 5m\n", "\t\ttimeout 6m\n"},
	{"removed set", "\tset legacy {", "\tset other {"},
	{"changed connection limit", "@conn { ip daddr ct count over 15 }", "@conn { ip daddr ct count over 1500 }"},
	{"changed quota", "\t\tquota over 25 mbytes", "\t\tquota over 90 mbytes"},
	{"rule counter removed", "@last { ip daddr } counter packets 7 bytes 396", "@last { ip daddr }"},
	{"accept becomes drop", "accept comment", "drop comment"},
}

func TestDigest_RealChangesStillDiffer(t *testing.T) {
	base := Digest(fixture(t, "1.1.7", "empty"))
	full := fixture(t, "1.1.7", "full")
	for _, c := range structuralChanges {
		if !strings.Contains(full, c.old) {
			t.Fatalf("%s: the fixture has no %q", c.name, c.old)
		}
		if Digest(strings.Replace(full, c.old, c.changed, 1)) == base {
			t.Errorf("%s: NOT detected", c.name)
		}
	}
	// The order of rules is part of the structure.
	swapped := strings.Replace(full, "\t\tcounter name \"named\"\n\t\tquota name \"nq\" drop\n",
		"\t\tquota name \"nq\" drop\n\t\tcounter name \"named\"\n", 1)
	if swapped == full || Digest(swapped) == base {
		t.Error("changed rule order: NOT detected")
	}
}
