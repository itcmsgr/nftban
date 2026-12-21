// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="daemon_feed_class_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.241 row 1297: a feed holding 10.0.0.0/8, fd00::/8, 8.0.0.0/5 (contains 10/8), a private single address and public entries loads only the public entries, and the refusals are logged against that feed with their reasons; the geoban filter does the same for its slices. Temp feed directory; no traffic or firewall change."
package main

import (
	"bytes"
	"log"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func keys(m map[string]bool) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	return out
}

func TestLoadEnforcedFeedsPublic(t *testing.T) {
	dir := t.TempDir()
	feed := "10.0.0.0/8\nfd00::/8\n8.0.0.0/5\n10.1.2.3\n185.199.108.0/24\n185.199.108.9\n2600:1f00::/24\n"
	if err := os.WriteFile(filepath.Join(dir, "testfeed.txt"), []byte(feed), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "clean.txt"), []byte("185.199.109.0/24\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	var buf bytes.Buffer
	log.SetOutput(&buf)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })

	v4, v6, c4, c6, err := loadEnforcedFeedsPublic(dir, []string{"testfeed", "clean"})
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(keys(v4), []string{"185.199.108.9"}) || len(v6) != 0 {
		t.Errorf("single addresses: v4=%v v6=%v", keys(v4), keys(v6))
	}
	if len(c4) != 2 || !c4["185.199.108.0/24"] || !c4["185.199.109.0/24"] {
		t.Errorf("IPv4 prefixes: %v (want only the two public /24)", keys(c4))
	}
	if !reflect.DeepEqual(keys(c6), []string{"2600:1f00::/24"}) {
		t.Errorf("IPv6 prefixes: %v (want only the public one)", keys(c6))
	}
	out := buf.String()
	for _, want := range []string{"Feed testfeed: 4 entries refused", "private-or-ula=3", "contains private-or-ula=1"} {
		if !strings.Contains(out, want) {
			t.Errorf("log lacks %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, "Feed clean:") {
		t.Errorf("a clean feed must log no refusal:\n%s", out)
	}

	if _, _, _, _, err := loadEnforcedFeedsPublic(dir, []string{"missing"}); err == nil {
		t.Error("an unreadable listed feed must stay an error")
	}
}

func TestAdmitPublicGeoban(t *testing.T) {
	refused := classRefusals{}
	got := admitPublic([]string{"185.199.108.0/24", "192.168.0.0/16", "2600:1f00::/24", "fe80::/10"}, refused)
	if !reflect.DeepEqual(got, []string{"185.199.108.0/24", "2600:1f00::/24"}) {
		t.Errorf("kept %v", got)
	}
	if refused.total() != 2 || refused["private-or-ula"] != 1 || refused["link-local"] != 1 {
		t.Errorf("refused %v", refused)
	}
}
