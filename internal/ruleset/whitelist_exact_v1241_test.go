// =============================================================================
// NFTBan v1.241 - whitelist_exact_v1241_test
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="whitelist_exact_v1241_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-23"
// meta:description="The whitelist part of a loaded content is written once more exactly: parsing of the rendered statements, and against a real kernel (IPv4 and IPv6) a stored entry next to a timed one keeps its place after the timed one expires, with the text load alone as the control. The kernel arm runs only as root with NFTBAN_NETNS_KERNEL_TEST=1 in a throwaway network namespace."
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars="NFTBAN_NETNS_KERNEL_TEST"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root for the kernel arm (inside a throwaway network namespace)"
// =============================================================================

package ruleset

import (
	"os"
	"os/exec"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestWhitelistEntries(t *testing.T) {
	at := time.Unix(1700000000, 0)
	var b strings.Builder
	writeAdds(&b, "ip", "whitelist_ipv4", []string{"192.0.2.81", withTimeout("192.0.2.80", 90*time.Second), "198.51.100.0/24"})
	writeAdds(&b, "ip", "blacklist_ipv4", []string{"203.0.113.0/24"})
	writeAdds(&b, "ip6", "whitelist_ipv6", []string{"2001:db8::81", withTimeout("2001:db8::80-2001:db8::83", time.Hour)})
	got, exp, err := WhitelistEntries(strings.NewReader("table ip nftban {\n}\n"+b.String()), at)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string][]string{
		"ip":  {"192.0.2.81", "192.0.2.80", "198.51.100.0/24"},
		"ip6": {"2001:db8::81", "2001:db8::80-2001:db8::83"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("entries %v, want %v", got, want)
	}
	if len(exp) != 2 || !exp["192.0.2.80"].Equal(at.Add(90*time.Second)) || !exp["2001:db8::80-2001:db8::83"].Equal(at.Add(time.Hour)) {
		t.Fatalf("expiry %v", exp)
	}
	for _, bad := range []string{
		"add element ip nftban whitelist_ipv4 { 192.0.2.81",
		"add element ip nftban whitelist_ipv4 { 192.0.2.81 timeout soon }\n",
		"add element ip nftban whitelist_ipv4 { 192.0.2.81 timeout 0s }\n",
	} {
		if _, _, err := WhitelistEntries(strings.NewReader(bad), at); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
	if got, _, err := WhitelistEntries(strings.NewReader("add element ip nftban blacklist_ipv4 { 203.0.113.0/24 }\n"), at); err != nil || len(got) != 0 {
		t.Fatalf("no whitelist statement: %v %v", got, err)
	}
}

func TestWriteWhitelistExact_Kernel(t *testing.T) {
	if os.Getenv("NFTBAN_NETNS_KERNEL_TEST") != "1" || os.Geteuid() != 0 {
		t.Skip("kernel arm: root + NFTBAN_NETNS_KERNEL_TEST=1 inside a throwaway network namespace only")
	}
	type fam struct{ name, set, typ, stored, timed, carried string }
	fams := []fam{
		{"ip", "whitelist_ipv4", "ipv4_addr", "192.0.2.81", "192.0.2.80", "198.51.100.0/24"},
		{"ip6", "whitelist_ipv6", "ipv6_addr", "2001:db8::81", "2001:db8::80", "2001:db8:1::/64"},
	}
	nft := func(in string, args ...string) (string, error) {
		c := exec.Command("nft", args...)
		c.Stdin = strings.NewReader(in)
		out, err := c.CombinedOutput()
		return string(out), err
	}
	has := func(f fam, ip string) bool {
		_, err := nft("", "get", "element", f.name, "nftban", f.set, "{ "+ip+" }")
		return err == nil
	}
	for _, f := range fams {
		if _, err := nft("", "list", "table", f.name, "nftban"); err == nil {
			t.Fatalf("a %s nftban table already exists: refusing (run inside a fresh network namespace)", f.name)
		}
	}
	// load puts fresh tables and the content in the kernel the way boot, reload and rebuild do.
	load := func(life time.Duration) (string, time.Time) {
		t.Helper()
		var schema, content strings.Builder
		for _, f := range fams {
			schema.WriteString("add table " + f.name + " nftban\ndelete table " + f.name + " nftban\nadd table " + f.name + " nftban\n" +
				"add set " + f.name + " nftban " + f.set + " { type " + f.typ + "; flags interval,timeout; auto-merge; }\n")
			writeAdds(&content, f.name, f.set, []string{f.stored, withTimeout(f.timed, life), f.carried})
		}
		at := time.Now()
		if out, err := nft(schema.String()+content.String(), "-f", "-"); err != nil {
			t.Fatalf("load: %v %s", err, out)
		}
		return content.String(), at
	}
	t.Cleanup(func() {
		for _, f := range fams {
			_, _ = nft("", "delete", "table", f.name, "nftban")
		}
	})

	// Control: the text load alone. If nft stops joining the two entries, this arm fails and the
	// second write is no longer needed.
	load(2 * time.Second)
	time.Sleep(3 * time.Second)
	for _, f := range fams {
		if has(f, f.stored) {
			t.Errorf("control %s: the stored entry survived the text load alone; the premise of this test is gone", f.name)
		}
	}

	content, at := load(4 * time.Second)
	summary, err := WriteWhitelistExact(strings.NewReader(content), at)
	if err != nil {
		t.Fatal(err)
	}
	t.Log(summary)
	for _, f := range fams {
		for _, ip := range []string{f.stored, f.timed, f.carried} {
			if !has(f, ip) {
				t.Fatalf("%s: %s is not in the kernel after the exact write", f.name, ip)
			}
		}
	}
	time.Sleep(5 * time.Second)
	for _, f := range fams {
		if !has(f, f.stored) || !has(f, f.carried) {
			out, _ := nft("", "list", "set", f.name, "nftban", f.set)
			t.Fatalf("%s: a stored entry left the kernel with the timed one:\n%s", f.name, out)
		}
		if has(f, f.timed) {
			t.Fatalf("%s: the timed entry outlived its lifetime", f.name)
		}
	}

	// Rollback: the same load, then the stored whitelist from whitelist.d.
	dir := t.TempDir()
	if err := os.MkdirAll(dir+"/whitelist.d", 0o750); err != nil {
		t.Fatal(err)
	}
	load(4 * time.Second)
	end := time.Now().Add(4 * time.Second).UTC().Format(time.RFC3339)
	gone := map[string]string{"ip": "192.0.2.99", "ip6": "2001:db8::99"} // ended before the write
	past := time.Now().Add(-time.Minute).UTC().Format(time.RFC3339)
	body := ""
	for _, f := range fams {
		body += f.stored + " # stored\n" + f.carried + " # stored\n" + f.timed + " # Session EXPIRES_AT=" + end + "\n" + gone[f.name] + " # Session EXPIRES_AT=" + past + "\n"
	}
	if err := os.WriteFile(dir+"/whitelist.d/99-manual.conf", []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := WriteStoredWhitelistExact(dir); err != nil {
		t.Fatal(err)
	}
	for _, f := range fams {
		if !has(f, f.timed) {
			t.Fatalf("%s: stored write left the timed entry out", f.name)
		}
		if has(f, gone[f.name]) {
			t.Fatalf("%s: an entry that had ended came back", f.name)
		}
	}
	time.Sleep(6 * time.Second)
	for _, f := range fams {
		if !has(f, f.stored) || !has(f, f.carried) || has(f, f.timed) {
			t.Fatalf("%s: stored write: stored=%v carried=%v timed=%v, want true true false", f.name, has(f, f.stored), has(f, f.carried), has(f, f.timed))
		}
	}

	// A lifetime is counted from the render, not from this write.
	content, _ = load(time.Hour)
	if _, err := WriteWhitelistExact(strings.NewReader(content), time.Now().Add(-59*time.Minute-55*time.Second)); err != nil {
		t.Fatal(err)
	}
	time.Sleep(6 * time.Second)
	for _, f := range fams {
		if has(f, f.timed) || !has(f, f.stored) {
			t.Fatalf("%s: stored=%v timed=%v, want true false", f.name, has(f, f.stored), has(f, f.timed))
		}
	}
}
