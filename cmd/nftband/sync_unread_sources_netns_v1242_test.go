// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="sync_unread_sources_netns_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.242: a full sync with a blacklist.d file, a country list, a GeoBan exception file, a source directory or a GeoBan switch file that cannot be read keeps the ranges of both families in the kernel, loads the rest and answers partial with the name of the file; a removed file and an emptied blacklist.d file still take their ranges out. The real sync handler and real nftables in a private network namespace; no traffic."
// meta:inventory.privileges="CAP_NET_ADMIN inside a private network and mount namespace"
package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/nftbackend"
	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/internal/validator"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

// One range per source and family. Routable: reserved ranges are never loaded as bans.
var unreadRanges = map[string][2]string{
	"blacklist.d/10-a.conf":         {"185.220.100.0/24", "2a0b:f4c0::/48"},
	"blacklist.d/20-b.conf":         {"45.155.205.0/24", "2a0b:f4c1::/48"},
	"geoban.d/50-ban-XX.conf":       {"91.198.174.0/24", "2a0b:f4c2::/48"},
	"geoban.d/50-ban-YY.conf":       {"23.129.64.0/24", "2a0b:f4c3::/48"},
	"geoban.d/40-whitelist-ZZ.conf": {"23.129.64.0/28", "2a0b:f4c3::/64"},
}

const unreadLate = "blacklist.d/30-late.conf" // written after the first sync

var unreadLateRange = [2]string{"193.32.162.0/24", "2a0b:f4c4::/48"}

type unreadHost struct {
	t   *testing.T
	d   *Daemon
	cfg string
}

func newUnreadHost(t *testing.T) *unreadHost {
	t.Helper()
	if os.Getenv("NFTBAN_TEST_PRIVATE_NETNS") != "1" {
		t.Skip("needs a private network namespace (NFTBAN_TEST_PRIVATE_NETNS=1); never the host firewall")
	}
	root := t.TempDir()
	h := &unreadHost{t: t, cfg: filepath.Join(root, "etc")}
	for rel, r := range unreadRanges {
		h.write(rel, r[0]+"\n"+r[1]+"\n")
	}
	h.write("whitelist.d/99-manual.conf", "9.9.9.9\n")
	h.write("conf.d/geoban/main.conf", "GEOBAN_ENABLED=\"false\"\n")
	h.write("conf.d/geoban/main.conf.local", "GEOBAN_ENABLED=\"true\"\n")
	h.write("nftban.conf", fmt.Sprintf("NFTBAN_CONFIG_DIR=%q\nNFTBAN_DATA_DIR=%q\nNFTBAN_RUN_DIR=%q\nNFTBAN_LOG_DIR=%q\nNFTBAN_FEEDS_ENABLED=\"false\"\n",
		h.cfg, filepath.Join(root, "data"), filepath.Join(root, "run"), filepath.Join(root, "log")))
	old := nftbanconf.DefaultConfigFile
	nftbanconf.DefaultConfigFile = filepath.Join(h.cfg, "nftban.conf")
	if err := nftbanconf.Reload(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		nftbanconf.DefaultConfigFile = old
		_ = nftbanconf.Reload()
	})
	stubInfra(t, validator.InfraReady, "")
	for _, fam := range []string{"ip", "ip6"} {
		_ = exec.Command("nft", "delete", "table", fam, "nftban").Run() // #nosec G204 -- fixed test values
	}
	installTestTables(t)
	h.d = newTestDaemon()
	t.Cleanup(func() { h.d.bus.Close() })
	h.d.backend = nftbackend.New()
	return h
}

func (h *unreadHost) write(rel, body string) {
	h.t.Helper()
	p := filepath.Join(h.cfg, rel)
	if err := os.MkdirAll(filepath.Dir(p), 0o750); err != nil {
		h.t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		h.t.Fatal(err)
	}
}

// block makes rel unreadable for every user, root too: a link to nothing, a plain file in place of a
// directory, a directory in place of the switch file. The returned function puts it back.
func (h *unreadHost) block(rel string) func() {
	h.t.Helper()
	p := filepath.Join(h.cfg, rel)
	st, err := os.Stat(p)
	if err == nil {
		err = os.Rename(p, p+".aside")
	}
	if err == nil && st.IsDir() {
		err = os.WriteFile(p, nil, 0o600)
	} else if err == nil && strings.HasSuffix(rel, ".local") {
		err = os.Mkdir(p, 0o750)
	} else if err == nil {
		err = os.Symlink("/nonexistent/target", p)
	}
	if err != nil {
		h.t.Fatal(err)
	}
	return func() {
		err := os.Remove(p)
		if err == nil {
			err = os.Rename(p+".aside", p)
		}
		if err != nil {
			h.t.Fatal(err)
		}
	}
}

func (h *unreadHost) sync() (effect, reasons string) {
	h.t.Helper()
	resp := h.d.runSync(false)
	data, _ := resp.Data.(map[string]any)
	if !resp.Success {
		h.t.Fatalf("sync failed: %+v", resp)
	}
	pr, _ := data["partial_reasons"].([]string)
	effect, _ = data[ipc.KeyEffect].(string)
	return effect, strings.Join(pr, "\n")
}

// want checks one range per family in the kernel.
func (h *unreadHost) want(what string, r [2]string, present bool) {
	h.t.Helper()
	for i, set := range [][2]string{{"ip", "blacklist_ipv4"}, {"ip6", "blacklist_ipv6"}} {
		got := exec.Command("nft", "get", "element", set[0], "nftban", set[1], "{ "+r[i]+" }").Run() == nil // #nosec G204 -- fixed test values
		if got != present {
			h.t.Errorf("%s: %s in %s = %v, want %v", what, r[i], set[1], got, present)
		}
	}
}

func TestFullSyncKeepsRangesOfUnreadableSource(t *testing.T) {
	countryX := unreadRanges["geoban.d/50-ban-XX.conf"]
	// outside the exception, so it must be blocked; the exception itself must stay open
	countryY := [2]string{"23.129.64.128/25", "2a0b:f4c3:0:8000::/49"}
	exception := unreadRanges["geoban.d/40-whitelist-ZZ.conf"]
	for _, rel := range []string{
		"blacklist.d/10-a.conf", "geoban.d/50-ban-XX.conf", "geoban.d/40-whitelist-ZZ.conf",
		"blacklist.d", "geoban.d", "conf.d/geoban/main.conf.local",
	} {
		t.Run(strings.ReplaceAll(rel, "/", "_"), func(t *testing.T) {
			h := newUnreadHost(t)
			if effect, why := h.sync(); effect != string(ipc.EffectApplied) {
				t.Fatalf("all readable: effect %s (%s)", effect, why)
			}
			all := func(when string) {
				t.Helper()
				h.want(when, unreadRanges["blacklist.d/10-a.conf"], true)
				h.want(when, unreadRanges["blacklist.d/20-b.conf"], true)
				h.want(when, countryX, true)
				h.want(when, countryY, true)
				h.want(when, exception, false)
			}
			all("all readable")

			restore := h.block(rel)
			late := rel != "blacklist.d"
			if late {
				h.write(unreadLate, unreadLateRange[0]+"\n"+unreadLateRange[1]+"\n")
			}
			// a quick sync does not write these sets: not partial, or firewall rebuild and the installer fail
			quick := h.d.runSync(true)
			if data, _ := quick.Data.(map[string]any); !quick.Success || data[ipc.KeyEffect] == string(ipc.EffectPartial) {
				t.Errorf("quick sync: %+v; want success and not partial", quick)
			}
			for _, round := range []string{"unreadable", "unreadable, second sync"} {
				effect, why := h.sync()
				if effect != string(ipc.EffectPartial) || !strings.Contains(why, filepath.Join(h.cfg, rel)) ||
					!strings.Contains(why, "blacklist_ipv4_") || !strings.Contains(why, "blacklist_ipv6_") {
					t.Errorf("%s: effect %q, reasons %q; want partial, both sets and the file name", round, effect, why)
				}
				all(round)
				h.want(round+", readable source", unreadLateRange, late)
			}

			restore()
			if effect, why := h.sync(); effect != string(ipc.EffectApplied) {
				t.Errorf("readable again: effect %s (%s)", effect, why)
			}
			all("readable again")
		})
	}
}

func TestFullSyncTakesOutRangesOfRemovedOrEmptiedFile(t *testing.T) {
	h := newUnreadHost(t)
	h.sync()
	if err := os.Remove(filepath.Join(h.cfg, "blacklist.d/10-a.conf")); err != nil {
		t.Fatal(err)
	}
	h.write("blacklist.d/20-b.conf", "# empty\n")
	if err := os.Remove(filepath.Join(h.cfg, "geoban.d/50-ban-XX.conf")); err != nil {
		t.Fatal(err)
	}
	// v1.242: an emptied country file is damaged, not switched off (sync_damaged_lists_netns_v1242_test.go)
	if err := os.Remove(filepath.Join(h.cfg, "geoban.d/50-ban-YY.conf")); err != nil {
		t.Fatal(err)
	}
	if effect, why := h.sync(); effect != string(ipc.EffectApplied) {
		t.Errorf("effect %s (%s)", effect, why)
	}
	for rel, r := range unreadRanges {
		h.want("removed or emptied "+rel, r, false)
	}
}
