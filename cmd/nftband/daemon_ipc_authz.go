// NFTBan - per-peer IPC method authorization (three human roles, two machine identities)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="nftband_ipc_authz"
// meta:type="core"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-10-31"
// meta:description="v1.236 SEC-IPC-NFTBAN-GROUP-SERVES-ALL-METHODS-TO-SERVICE-ACCOUNTS + v1.241 row 1006 (SEC-IPC-NFTBAN-GROUP-HOLDS-ALL-WRITE-METHODS) and row 1007 (suricata). The socket admits root and members of the nftban group (validatePeerCredentials). Each admitted peer gets a role from SO_PEERCRED, never from the request: root = every method; the nftban SERVICE ACCOUNT = the read-only methods and sync (lab4 measurement, v1.236); the suricata account = no method (it is in the nftban group only to write its EVE log directory); a human member of the nftban group (the NFTBan user) = the read methods plus the write methods that a supported CLI command sends, each listed with its caller. Internal primitives that no human CLI path sends (replace_set, evict_old_bans, load_ports, apply_ruleset) are root-only. Unknown methods are refused for every non-root role."
// meta:inventory.files="/etc/passwd"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================

package main

import (
	"fmt"
	"os/user"
	"strconv"
)

// ipcRole is the authorization role of an admitted socket peer.
type ipcRole string

const (
	roleRoot     ipcRole = "root"
	roleService  ipcRole = "nftban-service-account"
	roleSuricata ipcRole = "suricata"
	roleUser     ipcRole = "nftban-user"
	// roleUnknown: the peer's account could not be resolved (NSS error, no passwd entry). It is
	// refused every method (fail closed): an unresolved machine account must never become a user.
	roleUnknown ipcRole = "unknown"
)

// serviceAccountUID and suricataUID cache the machine-account uids resolved at start; -1 when the
// account does not exist then. The uid match comes first; the per-connection name lookup in
// peerRole still catches an account created after nftband started.
var (
	serviceAccountUID = -1
	suricataUID       = -1
)

func lookupUID(name string) int {
	if u, err := user.Lookup(name); err == nil {
		if id, err := strconv.Atoi(u.Uid); err == nil {
			return id
		}
	}
	return -1
}

func init() {
	serviceAccountUID = lookupUID("nftban")
	suricataUID = lookupUID("suricata")
}

// peerUserName resolves a uid to its account name; ok is false when the lookup fails. It is
// looked up per connection, not cached at start: the suricata package can be installed after
// nftband started. Replaceable in tests.
var peerUserName = func(uid uint32) (string, bool) {
	u, err := user.LookupId(strconv.FormatUint(uint64(uid), 10))
	if err != nil || u.Username == "" {
		return "", false
	}
	return u.Username, true
}

// peerRole classifies an ADMITTED peer (root or an nftban-group member). Machine identities are
// recognised before the group rule (uid first, then name), so their nftban-group membership never
// makes them a user. A peer whose name cannot be resolved is roleUnknown (refused).
func peerRole(uid uint32) ipcRole {
	if uid == 0 {
		return roleRoot
	}
	if serviceAccountUID >= 0 && int64(uid) == int64(serviceAccountUID) {
		return roleService
	}
	if suricataUID >= 0 && int64(uid) == int64(suricataUID) {
		return roleSuricata
	}
	name, ok := peerUserName(uid)
	if !ok {
		return roleUnknown
	}
	switch name {
	case "nftban":
		return roleService
	case "suricata":
		return roleSuricata
	}
	return roleUser
}

// serviceAccountMethods are the IPC methods the nftban service account may call: methods that
// only read daemon or kernel state, plus sync, which the task queue sends for queued feeds and
// geoban tasks. Every other method, and any method not listed, is refused for that account.
var serviceAccountMethods = map[string]bool{
	"status": true, "modules": true, "check": true, "explain_ip": true, "ping": true,
	"queue_status": true, "set_counts": true, "source_index_count": true, "stats": true,
	"stats_history": true, "permanent_ban_stats": true, "get_evictable_bans": true,
	"watchdog_status": true, "watchdog_events": true, "watchdog_pressure": true,
	"sync": true,
}

// userReadMethods only read daemon or kernel state.
var userReadMethods = map[string]bool{
	"status": true, "modules": true, "check": true, "explain_ip": true, "ping": true,
	"queue_status": true, "set_counts": true, "source_index_count": true, "stats": true,
	"stats_history": true, "permanent_ban_stats": true,
	"watchdog_status": true, "watchdog_events": true, "watchdog_pressure": true,
	"get_evictable_bans": true, // nftban cleanup --stats (lab trace 2026-12-15); read-only
}

// userWriteMethods are the state-changing methods a supported NFTBan CLI command sends. A method
// is listed only with the caller that needs it; the daemon handler keeps its own argument
// validation and anti-lockout guards, so direct IPC gets the same checks as the CLI path.
var userWriteMethods = map[string]string{
	"ban":                 "nftban ban (cmd_ban.go), DDoS/PortScan bash detectors (nft_ipc_ban)",
	"persist_ban":         "nftban ban (cmd_ban.go)",
	"unban":               "nftban unban (cmd_unban.go)",
	"unpersist_ban":       "nftban unban (cmd_unban.go)",
	"sync":                "nftban sync (cmd_sync.go), feeds (nft_ipc_sync)",
	"add_element":         "whitelist add, port, flush (nft_ipc_add_element)",
	"delete_element":      "whitelist remove, port remove (nft_ipc_delete_element)",
	"flush_set":           "nftban flush, port allow flush, botscan disable (nft_ipc_flush_set)",
	"add_port_element":    "nftban port add (nft_ipc_add_port)",
	"delete_port_element": "nftban port remove (nft_ipc_delete_port)",
	"access_allow":        "nftban port allow add (cmd_port.sh)",
	"access_revoke":       "nftban port allow remove (cmd_port.sh)",
	"protect_ban":         "nftban protect (cmd_protect.sh)",
	"unprotect_ban":       "nftban unprotect (cmd_unprotect.sh)",
	"reconcile":           "nftban blacklist (cmd_blacklist.sh)",
	"reload":              "nftban config reload (nft_ipc_reload)",
	"flush_source":        "nftban feeds disable (nftban_feeds.sh)",
	"snapshot_profile":    "nftban watchdog snapshot (cmd_watchdog.sh)",
	// load_cidrs is NOT listed (root-only): it REPLACES the whole feed blacklist (or whitelist)
	// set, and a list whose entries are all filtered out empties it (row 1283). No user caller
	// in the lab trace; its callers (nftban-core feeds load / trust) run with uid 0 from their own
	// units, never in the nftban operator role.
}

// rolePermits reports whether role may call method. Root may call every method (an unknown
// method is then refused by the dispatcher). Every other role is default-deny.
func rolePermits(role ipcRole, method string) bool {
	switch role {
	case roleRoot:
		return true
	case roleService:
		return serviceAccountMethods[method]
	case roleUser:
		if userReadMethods[method] {
			return true
		}
		_, ok := userWriteMethods[method]
		return ok
	}
	return false // roleSuricata and anything unknown
}

// operatorAuditLine is the journal line for a state-changing request of an NFTBan operator (v1.241):
// uid and name come from SO_PEERCRED, not from the request. "" for reads and for other roles. Values
// from the request are quoted and cut, so they cannot forge a second line.
func operatorAuditLine(role ipcRole, uid uint32, req SocketRequest, ok bool) string {
	if _, write := userWriteMethods[req.Method]; role != roleUser || !write {
		return ""
	}
	name, found := peerUserName(uid)
	if !found {
		name = "unknown"
	}
	line := fmt.Sprintf("[OPERATOR] uid=%d user=%q method=%s success=%v", uid, name, req.Method, ok)
	for _, key := range []string{"ip", "set", "element", "port", "source"} {
		if v, present := req.Params[key]; present {
			s := fmt.Sprint(v)
			if len(s) > 64 {
				s = s[:64]
			}
			line += fmt.Sprintf(" %s=%q", key, s)
		}
	}
	return line
}

// whitelistSets hold the lockout-critical allow entries (system, session and management
// whitelists all load into them).
var whitelistSets = map[string]bool{"whitelist_ipv4": true, "whitelist_ipv6": true}

// roleRequestRefusal refuses, for the NFTBan user role, requests that remove whitelist entries:
// flush_set / delete_element on a whitelist set (load_cidrs, which replaces the whitelist sets, is
// root-only for every non-root role). Root is unchanged; there is no restore logic (lead decision
// 2026-12-16, row 1006 RC1). Returns "" when the request may proceed.
func roleRequestRefusal(role ipcRole, method string, params map[string]any) string {
	if role != roleUser {
		return ""
	}
	switch method {
	case "flush_set", "delete_element":
		if set, _ := params["set"].(string); whitelistSets[set] {
			return "refused: " + method + " on " + set + " removes whitelist entries; not permitted for the nftban operator role as of v1.241"
		}
	}
	return ""
}
