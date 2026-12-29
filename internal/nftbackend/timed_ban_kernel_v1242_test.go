// =============================================================================
// NFTBan v1.242 - a timed ban never becomes permanent
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftbackend/timed_ban_kernel_v1242_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="v1.242: nftband makes the missing sets of a loaded table, and a timed ban of an address or a network has its time in the kernel, ends by itself, is extended but not shortened, and leaves a permanent ban and a permanent network around it in force. In a set without the timeout flag a timed ban is an error and nothing is written. IPv4 and IPv6, real kernel. Runs only with NFTBAN_TEST_PRIVATE_NETNS=1 in a private network namespace."
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars="NFTBAN_TEST_PRIVATE_NETNS"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="CAP_NET_ADMIN inside a private network namespace"
// =============================================================================

package nftbackend

import (
	"context"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

type timedFam struct{ fam, sfx, addr, perm, network, wide, inWide string }

var timedFams = []timedFam{
	{"ip", "ipv4", "11.50.0.1", "11.50.0.2", "11.51.0.0/24", "11.52.0.0/16", "11.52.7.0/24"},
	{"ip6", "ipv6", "2a0b:50::1", "2a0b:50::2", "2a0b:51::/48", "2a0b:52::/32", "2a0b:52:7::/48"},
}

func nftRun(t *testing.T, args ...string) string {
	t.Helper()
	out, err := exec.Command("nft", args...).CombinedOutput() // #nosec G204 -- fixed test values
	if err != nil {
		t.Fatalf("nft %v: %v %s", args, err, out)
	}
	return string(out)
}

// emptyTables loads both tables without any set; decl is added to the sets of single addresses if given.
func emptyTables(t *testing.T, decl string) {
	t.Helper()
	if os.Getenv("NFTBAN_TEST_PRIVATE_NETNS") != "1" {
		t.Skip("needs a private network namespace (NFTBAN_TEST_PRIVATE_NETNS=1); never the host firewall")
	}
	for _, f := range timedFams {
		_ = exec.Command("nft", "delete", "table", f.fam, "nftban").Run() // #nosec G204 -- fixed test values
		nftRun(t, "add", "table", f.fam, "nftban")
		t.Cleanup(func() { _ = exec.Command("nft", "delete", "table", f.fam, "nftban").Run() }) // #nosec G204 -- fixed test values
		if decl != "" {
			nftRun(t, "add", "set", f.fam, "nftban", "blacklist_manual_"+f.sfx, "{ type "+f.sfx+"_addr; "+decl+"}")
		}
	}
}

// inKernel is what nft shows for one element: "" when it is not in the set.
func inKernel(f timedFam, set, el string) string {
	out, err := exec.Command("nft", "get", "element", f.fam, "nftban", set+f.sfx, "{ "+el+" }").Output() // #nosec G204 -- fixed test values
	if err != nil {
		return ""
	}
	_, els, _ := strings.Cut(string(out), "elements = {")
	return els
}

func timed(shown string) bool { return strings.Contains(shown, "expires") }

func TestTimedBanInASetThatNftbandMade(t *testing.T) {
	emptyTables(t, "")
	b := New()
	ban := func(ip string, seconds int) {
		t.Helper()
		if res, err := b.Ban(context.Background(), BanRequest{IP: ip, Timeout: seconds, Source: "loginmon"}); err != nil || !res.Success || res.Exempt {
			t.Fatalf("ban %s: %+v %v", ip, res, err)
		}
	}
	const hash, ranges = "blacklist_manual_", "blacklist_"
	for _, f := range timedFams {
		ban(f.addr, 4)
		ban(f.perm, 0)
		ban(f.network, 4)
		ban(f.wide, 0)
		ban(f.inWide, 4) // the permanent network around it stays whole
		for _, x := range [][2]string{{hash, f.addr}, {ranges, f.network}} {
			if s := inKernel(f, x[0], x[1]); !timed(s) {
				t.Errorf("%s for 4 s: the kernel shows %q, want an element with its time", x[1], s)
			}
		}
	}
	time.Sleep(6 * time.Second)
	for _, f := range timedFams {
		for _, x := range [][2]string{{hash, f.addr}, {ranges, f.network}} {
			if s := inKernel(f, x[0], x[1]); s != "" {
				t.Errorf("%s: still in force after its time: %q", x[1], s)
			}
		}
		for _, x := range [][2]string{{hash, f.perm}, {ranges, f.wide}} {
			if s := inKernel(f, x[0], x[1]); s == "" || timed(s) {
				t.Errorf("%s: permanent ban: the kernel shows %q", x[1], s)
			}
		}
		// the later expiry wins, permanent wins over both, and an unban lifts it
		for _, step := range []struct {
			seconds int
			want    string
		}{{600, "timeout 10m"}, {60, "timeout 10m"}, {7200, "timeout 2h"}, {0, ""}, {60, ""}} {
			ban(f.addr, step.seconds)
			s := inKernel(f, hash, f.addr)
			if s == "" || timed(s) != (step.want != "") || !strings.Contains(s, step.want) {
				t.Errorf("%s after a ban of %d s: %q, want %q", f.addr, step.seconds, s, step.want)
			}
		}
		if res, err := b.Unban(context.Background(), UnbanRequest{IP: f.addr}); err != nil || !res.Removed || inKernel(f, hash, f.addr) != "" {
			t.Errorf("unban %s: %+v %v", f.addr, res, err)
		}
	}
}

func TestTimedBanInASetWithoutTimeoutFlagIsAnError(t *testing.T) {
	emptyTables(t, " ")
	b := New()
	for _, f := range timedFams {
		if _, err := b.Ban(context.Background(), BanRequest{IP: f.perm, Source: "loginmon"}); err != nil {
			t.Errorf("permanent ban %s: %v", f.perm, err)
		}
		_, err := b.Ban(context.Background(), BanRequest{IP: f.addr, Timeout: 60, Source: "loginmon"})
		if err == nil || !strings.Contains(err.Error(), "no timeout support") {
			t.Errorf("timed ban %s: error %v, want: no timeout support", f.addr, err)
		}
		if s := inKernel(f, "blacklist_manual_", f.addr); s != "" {
			t.Errorf("%s was written: %q", f.addr, s)
		}
		if s := inKernel(f, "blacklist_manual_", f.perm); s == "" {
			t.Errorf("%s: permanent ban lost", f.perm)
		}
		// A rebuild loads the sets of the present schema; the same process then bans for a time.
		nftRun(t, "delete", "set", f.fam, "nftban", "blacklist_manual_"+f.sfx)
		nftRun(t, "add", "set", f.fam, "nftban", "blacklist_manual_"+f.sfx, "{ type "+f.sfx+"_addr; flags timeout; }")
		if _, err := b.Ban(context.Background(), BanRequest{IP: f.addr, Timeout: 60, Source: "loginmon"}); err != nil {
			t.Errorf("timed ban %s after the rebuild: %v", f.addr, err)
		}
		if s := inKernel(f, "blacklist_manual_", f.addr); !timed(s) {
			t.Errorf("%s after the rebuild: %q, want an element with its time", f.addr, s)
		}
	}
}
