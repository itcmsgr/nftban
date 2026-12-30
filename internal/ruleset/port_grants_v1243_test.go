// =============================================================================
// NFTBan v1.243 - stored port grants in the ruleset content
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="port-grants-v1243-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-30"
// meta:description="The grants of nftban port allow are in the content of a boot (empty kernel); expired, damaged and unreadable grants are not, and never break the script"
// meta:inventory.privileges="none"
// =============================================================================

package ruleset

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestStoredPortGrantsAreLoadedAtBoot(t *testing.T) {
	opts := fixture(t)
	ago := func(d time.Duration) string { return time.Now().UTC().Add(-d).Format("2006-01-02T15:04:05Z") }
	write(t, filepath.Join(opts.ConfigDir, "access.d", "port_allow.conf"), strings.Join([]string{
		"# a comment",
		"8383|192.0.2.10|tcp|0|office|" + ago(time.Hour),
		"8384|192.0.2.11|TCP|7200||" + ago(time.Hour),
		"8385|192.0.2.12|udp|0||" + ago(time.Hour),
		"8386|2001:db8:0::5|tcp|0||" + ago(time.Hour),
		"8387|192.0.2.13|tcp|60||" + ago(time.Hour),            // expired
		"8388|192.0.2.14|tcp|600||yesterday",                   // unknown start: never permanent
		"8389|192.0.2.15 }; flush ruleset; {|tcp|0||" + ago(0), // never reaches nft
		"8390|192.0.2.0/24|tcp|0||" + ago(0),                   // the set holds addresses
		"99999|192.0.2.16|tcp|0||" + ago(0),
		"8391|192.0.2.17|tcp|600||" + ago(-24*time.Hour), // the clock is behind: not longer than given
		"broken",
	}, "\n")+"\n")
	res, err := Render(opts, reader(nil), fakeExempt{})
	if err != nil {
		t.Fatal(err)
	}
	tcp4 := line(res.Script, "port_allow_tcp_ipv4")
	for _, want := range []string{"192.0.2.10 . 8383,", "192.0.2.11 . 8384 timeout 359", "192.0.2.17 . 8391 timeout 595s"} {
		if !strings.Contains(tcp4, want) {
			t.Errorf("missing %q: %s", want, tcp4)
		}
	}
	if l := line(res.Script, "port_allow_udp_ipv4"); !strings.Contains(l, "{ 192.0.2.12 . 8385 }") {
		t.Errorf("udp: %s", l)
	}
	if l := line(res.Script, "port_allow_tcp_ipv6"); !strings.Contains(l, "{ 2001:db8::5 . 8386 }") {
		t.Errorf("ipv6: %s", l)
	}
	for _, not := range []string{"8387", "8388", "8389", "8390", "99999", "flush"} {
		if strings.Contains(res.Script, not) {
			t.Errorf("%s must not be rendered:\n%s", not, res.Script)
		}
	}
	if res.GrantsInvalid != 5 || res.Expired != 1 || res.GrantsUnread != nil {
		t.Errorf("invalid=%d expired=%d unread=%v", res.GrantsInvalid, res.Expired, res.GrantsUnread)
	}

	// Reload: the stored grant and the same kernel element are one; another kernel element stays.
	res, err = Render(opts, reader(map[string][]Element{"ip/port_allow_tcp_ipv4": {
		{Key: "192.0.2.10 . 8383"}, {Key: "192.0.2.99 . 22", HasTimeout: true, Remaining: time.Hour}}}), fakeExempt{})
	if err != nil {
		t.Fatal(err)
	}
	tcp4 = line(res.Script, "port_allow_tcp_ipv4")
	if strings.Count(tcp4, "192.0.2.10 . 8383") != 1 || !strings.Contains(tcp4, "192.0.2.99 . 22 timeout 3595s") {
		t.Errorf("reload: %s", tcp4)
	}
}

func TestUnreadablePortGrantsAreReportedAndNotLoaded(t *testing.T) {
	opts := fixture(t)
	if err := os.MkdirAll(filepath.Join(opts.ConfigDir, "access.d", "port_allow.conf"), 0o755); err != nil {
		t.Fatal(err)
	}
	res, err := Render(opts, reader(nil), fakeExempt{})
	if err != nil {
		t.Fatalf("the bans must still be loaded: %v", err)
	}
	if res.GrantsUnread == nil || line(res.Script, "port_allow_tcp_ipv4") != "" || line(res.Script, "blacklist_manual_ipv4") == "" {
		t.Fatalf("unread=%v\n%s", res.GrantsUnread, res.Script)
	}
}
