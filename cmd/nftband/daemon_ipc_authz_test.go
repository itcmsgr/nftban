// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="nftband_ipc_authz_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.236 + v1.241 rows 1006/1007 per-peer IPC authorization. Roles come from the peer uid: root = every method; nftban service account = read-only + sync; suricata = no method; NFTBan user = read + the write methods a supported CLI command sends; internal primitives (replace_set, evict_old_bans, load_ports, apply_ruleset) and unknown methods are refused for every non-root role. Every method of the dispatcher must be classified here, so a new method cannot become reachable for humans by default."
// meta:inventory.files="cmd/nftband/daemon_dispatch.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package main

import (
	"os"
	"regexp"
	"sort"
	"testing"
)

// rootOnlyMethods are the dispatch methods no non-root role may call. Callers (lab trace
// 2026-12-16, official v1.240.0 on EL10, root + nftban user + service units + suricata cycle):
//   - replace_set: no caller (lib/nft_ipc.sh wrapper unused; the sync path owns full replaces).
//   - evict_old_bans: nftban cleanup --execute (cmd_cleanup.sh), a destructive maintenance op.
//   - load_ports: retired.
//   - apply_ruleset: raw ruleset primitive (row 1046: needs a root-owned file); root callers are
//     module enable/disable, profile apply, firewall reload, whitelist --static/--ttl, port
//     allow-panel, firewall-logs, system enable.
//   - load_cidrs: replaces the whole feed blacklist / whitelist set (row 1283); callers
//     nftban-core feeds load / trust run with uid 0 from their own units; no operator-role
//     caller in the trace.
var rootOnlyMethods = map[string]bool{
	"replace_set": true, "evict_old_bans": true,
	"load_ports": true, "apply_ruleset": true, "load_cidrs": true,
}

func dispatchMethods(t *testing.T) []string {
	t.Helper()
	src, err := os.ReadFile("daemon_dispatch.go")
	if err != nil {
		t.Fatalf("read dispatcher: %v", err)
	}
	var out []string
	for _, m := range regexp.MustCompile(`(?m)^\s*case "([a-z_]+)":`).FindAllStringSubmatch(string(src), -1) {
		out = append(out, m[1])
	}
	sort.Strings(out)
	if len(out) < 35 { // 38 dispatch methods at v1.241; a parse failure finds far fewer
		t.Fatalf("dispatcher parse found only %d methods", len(out))
	}
	return out
}

func withAccounts(t *testing.T, svcUID int, names map[uint32]string) {
	t.Helper()
	savedUID, savedSuri, savedLookup := serviceAccountUID, suricataUID, peerUserName
	t.Cleanup(func() { serviceAccountUID, suricataUID, peerUserName = savedUID, savedSuri, savedLookup })
	serviceAccountUID, suricataUID = svcUID, -1
	peerUserName = func(uid uint32) (string, bool) { n, ok := names[uid]; return n, ok }
}

func TestPeerRole(t *testing.T) {
	withAccounts(t, 4242, map[uint32]string{4242: "nftban", 993: "suricata", 1000: "alice", 4343: "nftban"})
	for uid, want := range map[uint32]ipcRole{0: roleRoot, 4242: roleService, 4343: roleService, 993: roleSuricata, 1000: roleUser, 5555: roleUnknown} {
		if got := peerRole(uid); got != want {
			t.Errorf("peerRole(%d) = %s, want %s", uid, got, want)
		}
	}
}

// The suricata account is resolved per connection: installed after the daemon started, it is
// still not a human user.
func TestPeerRole_SuricataInstalledLater(t *testing.T) {
	withAccounts(t, -1, map[uint32]string{993: "operator"})
	if peerRole(993) != roleUser {
		t.Fatal("precondition: a resolved non-machine name is a user")
	}
	peerUserName = func(uint32) (string, bool) { return "suricata", true }
	if peerRole(993) != roleSuricata {
		t.Fatal("suricata created after start was not recognised")
	}
}

// Fail closed: when the name lookup fails (NSS error / no passwd entry) the peer is unknown and
// refused every method, never a user. The uids resolved at start still match by uid.
func TestPeerRole_LookupErrorIsRefused(t *testing.T) {
	withAccounts(t, 4242, map[uint32]string{})
	suricataUID = 993
	peerUserName = func(uint32) (string, bool) { return "", false }
	if got := peerRole(5555); got != roleUnknown {
		t.Fatalf("lookup error: role %s, want %s", got, roleUnknown)
	}
	for _, m := range dispatchMethods(t) {
		if rolePermits(peerRole(5555), m) {
			t.Errorf("lookup error: method %s permitted", m)
		}
	}
	if peerRole(4242) != roleService || peerRole(993) != roleSuricata {
		t.Error("machine accounts resolved at start must match by uid even when the name lookup fails")
	}
}

// Row 1006 RC1: the NFTBan user may not remove whitelist entries; root is unchanged.
func TestRoleRequestRefusal_Whitelist(t *testing.T) {
	cases := []struct {
		method string
		params map[string]any
		user   bool // refused for roleUser
	}{
		{"flush_set", map[string]any{"table": "ip nftban", "set": "whitelist_ipv4"}, true},
		{"flush_set", map[string]any{"table": "ip6 nftban", "set": "whitelist_ipv6"}, true},
		{"delete_element", map[string]any{"table": "ip nftban", "set": "whitelist_ipv4", "element": "192.0.2.10"}, true},
		{"flush_set", map[string]any{"table": "ip nftban", "set": "blacklist_ipv4"}, false},
		{"delete_element", map[string]any{"table": "ip nftban", "set": "blacklist_manual_ipv4", "element": "192.0.2.10"}, false},
		{"add_element", map[string]any{"table": "ip nftban", "set": "whitelist_ipv4", "element": "192.0.2.10"}, false},
	}
	// load_cidrs (either set type) is refused for the user role before this rule (row 1283).
	if rolePermits(roleUser, "load_cidrs") {
		t.Error("user may call load_cidrs: it replaces the whole blacklist/whitelist set")
	}
	for _, c := range cases {
		if got := roleRequestRefusal(roleUser, c.method, c.params) != ""; got != c.user {
			t.Errorf("user %s %v: refused=%v want %v", c.method, c.params, got, c.user)
		}
		for _, r := range []ipcRole{roleRoot, roleService} {
			if msg := roleRequestRefusal(r, c.method, c.params); msg != "" {
				t.Errorf("%s %s %v refused: %s", r, c.method, c.params, msg)
			}
		}
	}
}

func TestRolePermits_EveryDispatchMethodIsClassified(t *testing.T) {
	for _, m := range dispatchMethods(t) {
		_, w := userWriteMethods[m]
		n := 0
		for _, in := range []bool{userReadMethods[m], w, rootOnlyMethods[m]} {
			if in {
				n++
			}
		}
		if n != 1 {
			t.Errorf("dispatch method %q must be in exactly one of userReadMethods/userWriteMethods/rootOnlyMethods (found %d)", m, n)
		}
	}
}

func TestRolePermits_Root(t *testing.T) {
	for _, m := range dispatchMethods(t) {
		if !rolePermits(roleRoot, m) {
			t.Errorf("root refused %q", m)
		}
	}
}

func TestRolePermits_User(t *testing.T) {
	for _, m := range dispatchMethods(t) {
		if got, want := rolePermits(roleUser, m), !rootOnlyMethods[m]; got != want {
			t.Errorf("user %q: permitted=%v want %v", m, got, want)
		}
	}
	for _, m := range []string{"no_such_method", ""} {
		if rolePermits(roleUser, m) {
			t.Errorf("user permitted unknown method %q", m)
		}
	}
	for m, caller := range userWriteMethods {
		if caller == "" {
			t.Errorf("user write method %q has no named caller", m)
		}
	}
}

func TestRolePermits_Suricata(t *testing.T) {
	for _, m := range dispatchMethods(t) {
		if rolePermits(roleSuricata, m) {
			t.Errorf("suricata permitted %q (row 1007: no IPC method)", m)
		}
	}
}

func TestRolePermits_ServiceAccount(t *testing.T) {
	for _, m := range []string{"status", "stats", "set_counts", "ping", "queue_status", "watchdog_pressure", "sync"} {
		if !rolePermits(roleService, m) {
			t.Errorf("service account refused the read-only/needed method %q", m)
		}
	}
	refused := []string{"persist_ban", "unpersist_ban", "protect_ban", "unprotect_ban", "reconcile",
		"load_ports", "snapshot_profile", "no_such_method"}
	for m := range setWriteMethods {
		if m != "sync" {
			refused = append(refused, m)
		}
	}
	for _, m := range refused {
		if rolePermits(roleService, m) {
			t.Errorf("service account was permitted %q", m)
		}
	}
}

// Every service-account and user-read method must be a real dispatch method that does not change
// state (sync excepted for the service account).
func TestReadMethods_AreReadOnly(t *testing.T) {
	known := map[string]bool{}
	for _, m := range dispatchMethods(t) {
		known[m] = true
	}
	for m := range serviceAccountMethods {
		if !known[m] || (setWriteMethods[m] && m != "sync") {
			t.Errorf("service-account method %q is unknown or changes set contents", m)
		}
	}
	for m := range userReadMethods {
		if !known[m] || setWriteMethods[m] {
			t.Errorf("user read method %q is unknown or changes set contents", m)
		}
	}
	for m := range userWriteMethods {
		if !known[m] {
			t.Errorf("user write method %q is not a dispatch method", m)
		}
	}
}
