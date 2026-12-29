// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="feeds_list_content_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.242: what is an address list is decided by its content and not by its size, and an enabled feed whose stored list is damaged or incomplete is reported instead of treated as switched off. Temp dirs only."
// meta:inventory.privileges="none"
package feeds

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestCheckListByContent(t *testing.T) {
	ips := func(n int) string { return strings.Repeat("11.0.0.1\n", n) }
	for _, c := range []struct {
		name, body, want string // want: part of the error, "" = accepted
		expected         int
		usable           bool
	}{
		{name: "one entry", body: "11.0.0.1\n"},
		{name: "small list with comments", body: "# list\n; note\n\n11.0.0.0/24 ; SBL1\n2a00::/32\r\n"},
		{name: "heading without comment sign", body: "Start End Mask\n11.0.0.0\t11.0.0.255\t24\n11.0.1.0\t11.0.1.255\t24\n"},
		{name: "one line in ten", body: ips(90) + strings.Repeat("host.example\n", 10)},
		{name: "longer than recorded", body: ips(9), expected: 5},
		{name: "empty", body: "", want: "no valid IPs"},
		{name: "comments only", body: "# list\n", want: "no valid IPs"},
		{name: "no address in range", body: "999.1.1.1\n11.0.0.0/99\n", want: "no valid IPs"},
		{name: "json error", body: "{\"error\":\"limit\"}\n", want: "no valid IPs"},
		{name: "web page with addresses", body: "<!DOCTYPE html>\n" + ips(500), want: "web page"},
		{name: "web page in a comment block", body: ips(500) + "  <html>\n", want: "web page"},
		{name: "binary with addresses", body: ips(500) + "\x00\x01\n", want: "binary"},
		{name: "mostly garbage", body: ips(8) + strings.Repeat("x;y\n", 60), want: "60 of 68 lines"},
		{name: "more than one in ten", body: ips(80) + strings.Repeat("zz\n", 20), want: "20 of 100 lines"},
		{name: "line without end", body: ips(3) + strings.Repeat("a", 70000), want: "too long"},
		{name: "incomplete", body: ips(5), expected: 6, want: "5 of 6", usable: true},
		{name: "declared in the file", body: "# IP Ranges: 7\n" + ips(5), want: "5 of 7", usable: true},
	} {
		err := CheckList(strings.NewReader(c.body), c.expected, "# IP Ranges:")
		var bad *DamagedList
		switch {
		case c.want == "" && err != nil:
			t.Errorf("%s: refused: %v", c.name, err)
		case c.want != "" && (!errors.As(err, &bad) || !strings.Contains(err.Error(), c.want) || bad.Usable != c.usable):
			t.Errorf("%s: %v; want %q, usable %v", c.name, err, c.want, c.usable)
		}
	}
}

func TestOwnFileRule(t *testing.T) {
	for _, c := range []struct {
		lines string
		ok    bool
	}{
		{"", true}, {"# all removed\n", true}, {"11.0.0.1\ntypo\n", true},
		{"typo\n", false}, {"11.0.0.1\na\nb\n", false}, {"11.0.0.1\n11.0.0.2\n\x00\n", false}, {"<html>\n11.0.0.1\n", false},
	} {
		var check ListCheck
		for _, l := range strings.Split(c.lines, "\n") {
			check.Line(l, ParseFeedLineSilent(l) != nil)
		}
		if err := check.OwnFileErr(); (err == nil) != c.ok {
			t.Errorf("%q: %v, want ok=%v", c.lines, err, c.ok)
		}
	}
}

func TestEvaluateReportsDamagedFeeds(t *testing.T) {
	const good = "192.0.2.1\n192.0.2.2\n192.0.2.3\n"
	for _, c := range []struct {
		name, body, conf string
		master, recorded bool // recorded: the last refresh had 3 entries
		damaged, loaded  bool
	}{
		{name: "good", body: good, conf: twoFeeds, master: true, recorded: true, loaded: true},
		{name: "good, no record", body: "192.0.2.1\n", conf: twoFeeds, master: true, loaded: true},
		{name: "empty", body: "", conf: twoFeeds, master: true, recorded: true, damaged: true},
		{name: "web page", body: "<html>\n192.0.2.1\n", conf: twoFeeds, master: true, damaged: true},
		{name: "cut", body: "192.0.2.1\n192.0.2.2\n", conf: twoFeeds, master: true, recorded: true, damaged: true, loaded: true},
		{name: "feed disabled", body: "", conf: "FEED_ABUSEIPDB_ENABLED=\"false\"\nFEED_SPAMHAUS_DROP_ENABLED=\"true\"\n", master: true, recorded: true},
		{name: "feeds disabled", body: "", conf: "", recorded: true},
	} {
		t.Run(c.name, func(t *testing.T) {
			cfg, data := expirySandbox(t, c.conf, "")
			dir := filepath.Join(data, "feeds")
			if err := os.WriteFile(filepath.Join(dir, "abuseipdb.txt"), []byte(c.body), 0o640); err != nil {
				t.Fatal(err)
			}
			if c.recorded {
				if _, err := RecordSuccess(dir, "ABUSEIPDB", 3, "", nil, time.Now()); err != nil {
					t.Fatal(err)
				}
			}
			d, err := Evaluate(cfg, data, c.master)
			if err != nil {
				t.Fatal(err)
			}
			has := func(l []string) bool { return strings.Contains(","+strings.Join(l, ",")+",", ",abuseipdb,") }
			if has(d.Enforced) != c.loaded || has(d.Damaged) != c.damaged || (d.DamagedErr != nil) != c.damaged {
				t.Fatalf("enforced %v damaged %v (%v); want loaded %v damaged %v", d.Enforced, d.Damaged, d.DamagedErr, c.loaded, c.damaged)
			}
			if c.damaged && (!strings.Contains(d.DamagedErr.Error(), "abuseipdb.txt") || !strings.Contains(strings.Join(d.Reasons, ","), ReasonFileDamaged)) {
				t.Fatalf("not named: %v %v", d.DamagedErr, d.Reasons)
			}
			if c.master && !strings.Contains(strings.Join(d.Enforced, ","), "spamhaus_drop") {
				t.Fatalf("the other feed is not enforced: %v", d.Enforced)
			}
		})
	}
	// an expired feed goes away, damaged or not
	cfg, data := expirySandbox(t, twoFeeds, "")
	if err := os.WriteFile(filepath.Join(data, "feeds", "abuseipdb.txt"), nil, 0o640); err != nil {
		t.Fatal(err)
	}
	age(t, data, "abuseipdb", 100*time.Hour, time.Now())
	if d, err := Evaluate(cfg, data, true); err != nil || len(d.Damaged) != 0 {
		t.Fatalf("expired feed reported as damaged: %v %v", d.Damaged, err)
	}
}
