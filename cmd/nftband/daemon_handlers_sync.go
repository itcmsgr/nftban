// =============================================================================
// NFTBan v1.0 - nftband Daemon - Feed, whitelist, and geoban sync handlers
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftband"
// meta:type="cmd"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Feed, whitelist, and geoban sync handlers"
//
// meta:inventory.files="/usr/lib/nftban/bin/nftband"
// meta:inventory.binaries="nftband"
// meta:inventory.env_vars="NFTBAN_CONFIG_DIR, NFTBAN_LOG_DIR"
// meta:inventory.config_files="/etc/nftban/nftban.conf"
// meta:inventory.systemd_units="nftband.service, nftband.socket"
// meta:inventory.network="9580/tcp (HTTP API), /run/nftban/nftband.sock (Unix)"
// meta:inventory.privileges="root"
// =============================================================================

package main

import (
	"errors"
	"fmt"
	"log"
	"net/netip"
	"os"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"time"

	"github.com/google/nftables"
	"github.com/itcmsgr/nftban/internal/feeds"
	"github.com/itcmsgr/nftban/internal/metrics"
	"github.com/itcmsgr/nftban/internal/netutil"
	"github.com/itcmsgr/nftban/internal/nftbackend"
	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/internal/opqueue"
	"github.com/itcmsgr/nftban/internal/ports"
	"github.com/itcmsgr/nftban/internal/ruleset"
	"github.com/itcmsgr/nftban/internal/runtime"
	"github.com/itcmsgr/nftban/internal/safety"
	nftsync "github.com/itcmsgr/nftban/internal/setsync"
	"github.com/itcmsgr/nftban/internal/util"
	"github.com/itcmsgr/nftban/pkg/ipc"
)

// runSync performs a full differential sync of whitelists/blacklists.
// quickMode skips feeds and geoban loading (for fast postinst sync).
//
// v1.236: called only by the sync coordinator (daemon_sync_coord.go), which owns
// request joining and the two-part result. runSync reports the EFFECT in
// respData["effect"]: "applied", "partial" (with "partial_reasons") or, when the
// firewall authority refuses every write, "refused" with Success=false.
func (d *Daemon) runSync(quickMode bool) SocketResponse {
	// Prevent concurrent sync operations from racing (the full-sync record is written under
	// the same lock, so records follow the order of the syncs).
	syncMutex.Lock()
	defer syncMutex.Unlock()
	resp := d.runSyncLocked(quickMode)
	if !quickMode {
		_, _, dataDir, _ := getDaemonPaths()
		recordFullSync(filepath.Join(dataDir, "feeds"), resp, time.Now())
	}
	return resp
}

// recordFullSync writes the daemon's full-sync record (v1.238 part B): the outcome of THIS sync
// for the feed sets, kept apart from the download outcomes. The feed sets count as applied when
// the sync succeeded and feeds were not skipped (a partial sync for other reasons still applied
// them; its reasons are recorded). Newly expired feeds are logged once.
func recordFullSync(feedsDir string, resp SocketResponse, now time.Time) {
	rec := feeds.SyncRecord{At: now, Effect: "failed", Reason: resp.Error}
	if data, ok := resp.Data.(map[string]any); ok {
		if e, ok := data[ipc.KeyEffect].(string); ok && e != "" {
			rec.Effect = e
		}
		rec.Enforced, _ = data["feeds_enforced"].([]string)
		rec.Expired, _ = data["feeds_expired"].([]string)
		rec.FeedsSkipped, _ = data["feeds_skipped"].(bool)
		rec.Refused, _ = data["feeds_refused_detail"].(*feeds.RefusedFeeds)
		if pr, ok := data["partial_reasons"].([]string); ok && rec.Reason == "" {
			rec.Reason = strings.Join(pr, ",")
		}
	}
	// v1.240 (BUG-FEEDS-ENABLE-REPORTS-APPLIED-WHILE-SET-REPLACE-TIMED-OUT): a partial sync counts as
	// applied for the feed sets only when none of its reasons concerns them (feeds.FeedSetsApplied);
	// a timed-out or skipped blacklist replace, or a refused feed part, is not "applied".
	var reasons []string
	if data, ok := resp.Data.(map[string]any); ok {
		reasons, _ = data["partial_reasons"].([]string)
	}
	rec.OK = resp.Success && !rec.FeedsSkipped && feeds.FeedSetsApplied(rec.Effect, reasons)
	if rec.FeedsSkipped && rec.Reason == "" {
		rec.Reason = "feeds_skipped_memory"
	}
	newly, err := feeds.WriteSync(feedsDir, rec)
	if err != nil {
		log.Printf("[SYNC] feeds: could not write the full-sync record: %v", err)
		// v1.239: leave a note so `feeds status` does not present the previous record as this sync.
		if nerr := feeds.WriteSyncUnsaved(feedsDir, rec, err); nerr != nil {
			log.Printf("[SYNC] feeds: could not write the unsaved-record note either: %v", nerr)
		}
	} else if prev, removed, cerr := feeds.ClearSyncUnsaved(feedsDir); cerr != nil {
		log.Printf("[SYNC] feeds: full-sync record saved; could not remove %s: %v", feeds.SyncUnsavedName, cerr)
	} else if removed {
		log.Printf("[SYNC] feeds: full-sync record saved again (recovered; the last failed write was for the sync at %s)", prev.At.Format(time.RFC3339))
	}
	for _, f := range newly {
		if rec.OK {
			log.Printf("[FEEDS] FEED-TRANSITION feed=%s state=expired: past its MAX_AGE, excluded by the feed authority; contribution excluded from this successful full sync (snapshot kept)", f)
		} else {
			log.Printf("[FEEDS] FEED-TRANSITION feed=%s state=expired: past its MAX_AGE, excluded by the feed authority; this full sync did not complete: expired; removal has not yet been confirmed by a successful full sync", f)
		}
	}
}

func (d *Daemon) runSyncLocked(quickMode bool) SocketResponse {

	// No authority, no write: refused before any work (completed, no effect), instead
	// of failing halfway at the first kernel write.
	if nftsync.WriteGate != nil {
		if err := nftsync.WriteGate(); err != nil {
			return SocketResponse{Success: false, Error: err.Error(), Data: map[string]any{ipc.KeyEffect: string(ipc.EffectRefused)}}
		}
	}

	// v1.241 (BOOT-RULESET-LOAD-FAILURE): a sync fills sets of an installed ruleset; it never
	// creates the infrastructure. Checked after syncMutex, so a sync that waited behind a
	// rebuild sees the rebuilt ruleset.
	if refusal := refuseWithoutInfrastructure("sync"); refusal != nil {
		return *refusal
	}

	// Components that did not commit what was requested (effect "partial").
	var partialReasons []string
	// v1.242: ban sources (blacklist.d, country lists, GeoBan switch) that exist and cannot be read.
	// Their ranges are unknown, not removed: the replace of blacklist_ipv4/_ipv6 then also carries the
	// permanent ranges the kernel holds, and the sync answers "partial" with the name of the file.
	var unreadSources []error

	_, configDir, _, _ := getDaemonPaths()

	// Network bans and unbans from here on are not in the lists read below; replaceBanRanges adds them.
	banChanges := nftsync.BeginBanRangeSync()
	defer banChanges.End()

	// Initialize RuntimeState
	state := runtime.NewRuntimeState(configDir)

	if err := state.LoadWhitelists(); err != nil {
		return SocketResponse{Success: false, Error: "failed to load whitelists: " + err.Error()}
	}

	if err := state.LoadBlacklists(); err != nil {
		return SocketResponse{Success: false, Error: "failed to load blacklists: " + err.Error()}
	}
	if err := state.BlacklistReadError(); err != nil {
		unreadSources = append(unreadSources, err)
	}

	// Load ports from ALL sources
	allPorts, err := ports.LoadAllPorts(configDir)
	if err != nil {
		return SocketResponse{Success: false, Error: "failed to load ports: " + err.Error()}
	}

	// Use backend's shared nftables manager
	nft := d.backend.GetNFTManager()
	if nft == nil {
		return SocketResponse{Success: false, Error: "nftables backend not initialized"}
	}

	// Get or create tables
	tableIPv4, err := nft.GetOrCreateTable(nftables.TableFamilyIPv4)
	if err != nil {
		return SocketResponse{Success: false, Error: "failed to get/create IPv4 table: " + err.Error()}
	}

	tableIPv6, err := nft.GetOrCreateTable(nftables.TableFamilyIPv6)
	if err != nil {
		return SocketResponse{Success: false, Error: "failed to get/create IPv6 table: " + err.Error()}
	}

	// Create sets
	whitelistIPv4Set, err := nft.GetOrCreateIntervalSet(tableIPv4, "whitelist_ipv4", true)
	if err != nil {
		return SocketResponse{Success: false, Error: "failed to get/create whitelist_ipv4 set: " + err.Error()}
	}

	whitelistIPv6Set, err := nft.GetOrCreateIntervalSet(tableIPv6, "whitelist_ipv6", false)
	if err != nil {
		return SocketResponse{Success: false, Error: "failed to get/create whitelist_ipv6 set: " + err.Error()}
	}

	blacklistIPv4Set, err := nft.GetOrCreateSet(tableIPv4, "blacklist_ipv4", true)
	if err != nil {
		return SocketResponse{Success: false, Error: "failed to get/create blacklist_ipv4 set: " + err.Error()}
	}

	blacklistIPv6Set, err := nft.GetOrCreateSet(tableIPv6, "blacklist_ipv6", false)
	if err != nil {
		return SocketResponse{Success: false, Error: "failed to get/create blacklist_ipv6 set: " + err.Error()}
	}

	// Create and populate port sets if we have ports
	if len(allPorts.AllRules) > 0 {
		// Directional port sets (v2.1 schema - NO legacy sets)
		tcpInSetV4, err := nft.GetOrCreatePortSet(tableIPv4, "tcp_ports_in")
		if err != nil {
			return SocketResponse{Success: false, Error: "failed to create IPv4 tcp_ports_in set: " + err.Error()}
		}
		tcpInSetV6, err := nft.GetOrCreatePortSet(tableIPv6, "tcp_ports_in")
		if err != nil {
			return SocketResponse{Success: false, Error: "failed to create IPv6 tcp_ports_in set: " + err.Error()}
		}
		tcpOutSetV4, err := nft.GetOrCreatePortSet(tableIPv4, "tcp_ports_out")
		if err != nil {
			return SocketResponse{Success: false, Error: "failed to create IPv4 tcp_ports_out set: " + err.Error()}
		}
		tcpOutSetV6, err := nft.GetOrCreatePortSet(tableIPv6, "tcp_ports_out")
		if err != nil {
			return SocketResponse{Success: false, Error: "failed to create IPv6 tcp_ports_out set: " + err.Error()}
		}
		udpInSetV4, err := nft.GetOrCreatePortSet(tableIPv4, "udp_ports_in")
		if err != nil {
			return SocketResponse{Success: false, Error: "failed to create IPv4 udp_ports_in set: " + err.Error()}
		}
		udpInSetV6, err := nft.GetOrCreatePortSet(tableIPv6, "udp_ports_in")
		if err != nil {
			return SocketResponse{Success: false, Error: "failed to create IPv6 udp_ports_in set: " + err.Error()}
		}
		udpOutSetV4, err := nft.GetOrCreatePortSet(tableIPv4, "udp_ports_out")
		if err != nil {
			return SocketResponse{Success: false, Error: "failed to create IPv4 udp_ports_out set: " + err.Error()}
		}
		udpOutSetV6, err := nft.GetOrCreatePortSet(tableIPv6, "udp_ports_out")
		if err != nil {
			return SocketResponse{Success: false, Error: "failed to create IPv6 udp_ports_out set: " + err.Error()}
		}

		// Load directional port sets
		if len(allPorts.TCPPortsIn) > 0 {
			if err := nft.AddPortElements(tcpInSetV4, allPorts.TCPPortsIn); err != nil {
				return SocketResponse{Success: false, Error: "failed to add IPv4 TCP input ports: " + err.Error()}
			}
			if err := nft.AddPortElements(tcpInSetV6, allPorts.TCPPortsIn); err != nil {
				return SocketResponse{Success: false, Error: "failed to add IPv6 TCP input ports: " + err.Error()}
			}
		}
		if len(allPorts.TCPPortsOut) > 0 {
			if err := nft.AddPortElements(tcpOutSetV4, allPorts.TCPPortsOut); err != nil {
				return SocketResponse{Success: false, Error: "failed to add IPv4 TCP output ports: " + err.Error()}
			}
			if err := nft.AddPortElements(tcpOutSetV6, allPorts.TCPPortsOut); err != nil {
				return SocketResponse{Success: false, Error: "failed to add IPv6 TCP output ports: " + err.Error()}
			}
		}
		if len(allPorts.UDPPortsIn) > 0 {
			if err := nft.AddPortElements(udpInSetV4, allPorts.UDPPortsIn); err != nil {
				return SocketResponse{Success: false, Error: "failed to add IPv4 UDP input ports: " + err.Error()}
			}
			if err := nft.AddPortElements(udpInSetV6, allPorts.UDPPortsIn); err != nil {
				return SocketResponse{Success: false, Error: "failed to add IPv6 UDP input ports: " + err.Error()}
			}
		}
		if len(allPorts.UDPPortsOut) > 0 {
			if err := nft.AddPortElements(udpOutSetV4, allPorts.UDPPortsOut); err != nil {
				return SocketResponse{Success: false, Error: "failed to add IPv4 UDP output ports: " + err.Error()}
			}
			if err := nft.AddPortElements(udpOutSetV6, allPorts.UDPPortsOut); err != nil {
				return SocketResponse{Success: false, Error: "failed to add IPv6 UDP output ports: " + err.Error()}
			}
		}
	}

	// Get snapshots from runtime state.
	// v1.168 (CLI-BUG-2): the whitelist snapshot carries per-IP absolute
	// expiry so FullSync can apply kernel timeouts to timed entries instead
	// of repopulating them as permanent.
	whitelistIPv4, whitelistIPv6, whitelistExpiry := state.GetWhitelistSnapshotWithExpiry()
	blacklistIPv4, blacklistIPv6 := state.GetBlacklistSnapshot()

	// INC2 (BLACKLIST_TOPOLOGY_CLEANUP): blacklist.d single-IP entries belong in the
	// manual HASH sets (blacklist_manual_*), NOT the feed/geoban-owned interval sets.
	// Previously they were string-diffed into blacklist_ipv4/_ipv6 via FullSync, then
	// silently WIPED by the feed/geoban flush-first replace — a fail-open where
	// file-backed (operator hand-edited / persist-only) bans stop being enforced once
	// feeds load (BUG-BLACKLIST-FILE-ENTRY-FAIL-OPEN-ON-FEED-RELOAD). Add single IPs
	// (add-only, permanent) to the hash sets — the feed replace never touches hash
	// sets, so these survive feed reload. The hash entries are OWNED by this sync/load
	// routing (re-added every sync); removal is owned by `nftban unban` (UnpersistBan +
	// kernel delete) or explicit blacklist.d file-removal handling — NOT by passive
	// reconciliation (which is record-only and never prunes the kernel set). A removed
	// file-edit therefore persists until unban (over-ban / fail-closed). Only CIDR
	// blacklist.d entries continue to the interval path (folded into the unified
	// replace below). IPv4+IPv6.
	blacklistIPv4Single, blacklistIPv4CIDR := partitionCIDRTokens(blacklistIPv4)
	blacklistIPv6Single, blacklistIPv6CIDR := partitionCIDRTokens(blacklistIPv6)
	manualV4Set, err := nft.GetOrCreateHashSet(tableIPv4, "blacklist_manual_ipv4", true)
	if err != nil {
		return SocketResponse{Success: false, Error: "failed to get/create blacklist_manual_ipv4 set: " + err.Error()}
	}
	manualV6Set, err := nft.GetOrCreateHashSet(tableIPv6, "blacklist_manual_ipv6", false)
	if err != nil {
		return SocketResponse{Success: false, Error: "failed to get/create blacklist_manual_ipv6 set: " + err.Error()}
	}
	// v1.220.2 F1: the file->kernel full-sync previously inserted every blacklist.d
	// entry via raw nft.AddIPWithTimeout, bypassing the never-ban invariant enforced on
	// backend.Ban/AddElement. Apply the SAME guards here so a persisted loopback/self/
	// non-public address (e.g. from an older release, or a hand-edited blacklist.d) can
	// never be re-materialized into a drop set: absolute address-class reject, then the
	// membership exemption (whitelist/system/live-SSH/host-owned).
	//
	// v1.236 safety lane stage 1: the surviving IPs are then applied in ONE call per family
	// (setsync.UpsertPermanentElements: additive, one read, one atomic transaction per plan, the
	// same per-element semantics as AddIPWithTimeout(ip, 0) incl. the H11 timed->permanent replace)
	// instead of 2-3 netlink transactions per IP, which made a ~3200-ban sync take 15-30 s.
	//
	// v1.241 row 1305 (sync limb, owner FINAL 2026-12-16): after the exemption, the internal-
	// interface decision Backend.Ban applies (the same function, classification read once per
	// family), so an entry for an internal address written before that decision or hand-edited
	// does not re-apply at reload/boot. The entry stays in the file; UNKNOWN admits, as in Ban.
	bannable := func(family string, ips []string) []string {
		if len(ips) == 0 {
			return nil
		}
		return manualBannable(family, ips, netutil.EnforcementClassReject, d.backend.IsExempt, d.backend.InternalIfaceSyncFilter(family == "IPv6"))
	}
	var manualAdded, manualReplaced int
	applyPermanent := func(family string, set *nftables.Set, ips []string) {
		if len(ips) == 0 {
			return
		}
		st, err := nft.UpsertPermanentElements(set, ips)
		manualAdded += st.IPsAdded
		manualReplaced += st.IPsReplaced
		if err == nil {
			log.Printf("[SYNC] blacklist.d %s -> manual set: %d added, %d timed->permanent, %d already permanent, %d invalid, converged=%t (%v)",
				family, st.IPsAdded, st.IPsReplaced, st.IPsUnchanged, st.IPsInvalid, st.Converged, st.Duration)
			if !st.Converged {
				partialReasons = append(partialReasons, "blacklist_manual_"+strings.ToLower(family)+"_not_verified_converged")
			}
			return
		}
		partialReasons = append(partialReasons, "blacklist_manual_"+strings.ToLower(family)+"_per_ip_fallback_uncounted")
		// Upsert failed (nothing beyond the acknowledged counts was applied): keep the previous
		// behaviour, each IP tried with AddIPWithTimeout (its own H11 delete+add transaction), each
		// failure logged, so one bad element never drops the rest. Effect of this path: not counted.
		log.Printf("[SYNC] Warning: blacklist.d %s upsert failed after %d added / %d timed->permanent (%v); applying per IP, effect not counted",
			family, st.IPsAdded, st.IPsReplaced, err)
		for _, ip := range ips {
			if err := nft.AddIPWithTimeout(set, ip, 0); err != nil {
				log.Printf("[SYNC] Warning: blacklist.d %s %s -> manual hash set: %v", family, ip, err)
			}
		}
	}
	applyPermanent("IPv4", manualV4Set, bannable("IPv4", blacklistIPv4Single))
	applyPermanent("IPv6", manualV6Set, bannable("IPv6", blacklistIPv6Single))
	// INC3 (BLACKLIST_TOPOLOGY_CLEANUP, Option A): blacklist.d CIDRs are folded into the
	// SAME canonical replace as feeds + geoban (below) so the flush-first replace OWNS
	// them and they survive feed reload. The interval blacklist sets are therefore NOT
	// synced via FullSync's string diff anymore (nil below) — replaceSetElementsViaFile
	// is the canonical writer of blacklist_ipv4/_ipv6 from the durable sources (feeds
	// *.txt + geoban.d + blacklist.d CIDRs). Combining all CIDR sources into ONE replace
	// also closes a pre-existing feed-vs-geoban clobber (two sequential pure replaces →
	// last source wins). Single IPs were already repointed to the hash sets above.
	// IPv4+IPv6.
	//
	// v1.213.0 SET_APPLY_SINGLE_WRITER (Design A) — phased writer contract:
	//   - v1.213.0 shell (feeds/geoban/trust) writes its durable source then triggers a
	//     FULL sync (this handler) instead of pushing an additive add/delete element, so
	//     this replace is the effective NORMAL-PATH sole writer of the interval sets.
	//   - For mixed-version rollout safety the daemon STILL ACCEPTS the legacy additive
	//     apply_ruleset path (handleApplyRulesetRequest); there is intentionally NO hard
	//     reject-guard here yet. The reject-guard that makes single-writer *enforced* is
	//     DEFERRED to a phased follow-up after the fleet has fully converged onto the
	//     v1.213.0 shell. So "sole writer" describes the v1.213 normal path + the target
	//     end state, not an enforced invariant in this release.
	_ = blacklistIPv4 // single IPs handled above; CIDRs flow through the unified replace
	_ = blacklistIPv6
	// v1.241 row 1305 (sync limb, CIDR): the same internal-interface decision as Ban for a
	// blacklist.d prefix (refused when wholly inside an internal subnet, a wider covering prefix
	// admitted). Skipped entries stay in the file; UNKNOWN admits.
	unifiedBlacklistV4, unifiedBlacklistV6 := []string(nil), []string(nil)
	if len(blacklistIPv4CIDR) > 0 {
		unifiedBlacklistV4 = blacklistCIDRAdmitted("IPv4", blacklistIPv4CIDR, d.backend.InternalIfaceSyncFilter(false))
	}
	if len(blacklistIPv6CIDR) > 0 {
		unifiedBlacklistV6 = blacklistCIDRAdmitted("IPv6", blacklistIPv6CIDR, d.backend.InternalIfaceSyncFilter(true))
	}

	// Perform full sync — WHITELIST ONLY here. The interval blacklist sets are owned by
	// the unified CIDR replace below; the manual hash sets by AddIPWithTimeout above.
	result, err := nftsync.FullSync(
		nft,
		whitelistIPv4Set, whitelistIPv6Set,
		nil, nil,
		whitelistIPv4, whitelistIPv6,
		nil, nil,
		whitelistExpiry,
	)

	if err != nil {
		return SocketResponse{Success: false, Error: "sync failed: " + err.Error()}
	}

	// Update counters
	state.IncrementSyncCounter(result.Success)

	// ==========================================================================
	// FEEDS LOADING - Load threat feeds into blacklist sets if enabled
	// Skip in quick mode (postinst sync) to avoid 3-5 minute delay
	// ==========================================================================
	var feedsIPv4Loaded, feedsIPv6Loaded int
	var feedsSkipped, geobanSkipped bool
	// v1.240 (BUG-FEEDS-OVERSIZE-SYNC-WIPES-IPV6-SET-STATUS-SAYS-APPLIED): the selected feeds hold
	// more than feeds.MaxFeedEntries; the feed part is refused for BOTH families and the unified
	// replace is not run, so the previous IPv4 and IPv6 sets stay as they are.
	var feedsRefusedOversize bool
	var feedsRefusedCount int
	var feedsRefusedDetail *feeds.RefusedFeeds
	var feedDecision feeds.Decision
	var feedsCIDRCount, geobanCIDRCount int
	var feedsMemNeeded, geobanMemNeeded int64
	if !quickMode {
		// Check memory pressure before loading feeds
		if safety.ShouldSkipFeeds() {
			log.Printf("[SYNC] Memory pressure %s: skipping feeds", safety.GetMemoryPressureLevel())
			feedsSkipped = true
		} else {
			fcfg := nftbanconf.MustLoad()
			feedsDir := fcfg.DataDir + "/feeds"

			// v1.236 (design §7): ONE feed authority decides which feed files are enforced
			// (until v1.236 every .txt was, whatever NFTBAN_FEEDS_ENABLED said). If it cannot
			// be decided, or an enforced file cannot be read, the sync is REFUSED before the
			// unified replace: the replace would otherwise drop the live feed protection.
			// v1.238 D-1: the feeds master switch as configured NOW (cached Load is from daemon
			// start). Unreadable configuration is unknown, never "feeds disabled": refuse before
			// the unified replace, so the existing feed protection is kept.
			eff, eerr := nftbanconf.LoadEffective()
			if eerr != nil {
				return SocketResponse{Success: false, Error: "feed configuration unreadable, sync refused (existing feed protection kept): " + eerr.Error(),
					Data: map[string]any{ipc.KeyEffect: string(ipc.EffectRefused)}}
			}
			fd, ferr := feeds.Evaluate(fcfg.ConfigDir, fcfg.DataDir, eff.FeedsEnabled)
			if ferr != nil {
				return SocketResponse{Success: false, Error: "feed authority undecidable, sync refused (existing feed protection kept): " + ferr.Error(),
					Data: map[string]any{ipc.KeyEffect: string(ipc.EffectRefused)}}
			}
			feedDecision = fd
			if fd.DamagedErr != nil {
				// v1.242: a damaged list is unknown, not switched off (see unreadSources).
				unreadSources = append(unreadSources, fmt.Errorf("feed lists: %w", fd.DamagedErr))
			}
			if fd.NeedsRecord {
				reason := ""
				if len(fd.Reasons) > 0 {
					reason = fd.Reasons[0]
				}
				if werr := feeds.WriteState(fcfg.DataDir, fd.State, reason, time.Now()); werr != nil {
					log.Printf("[SYNC] feed authority: could not record state %s: %v", fd.State, werr)
				} else {
					log.Printf("[SYNC] feed authority: recorded %s (enforced feeds: %v)", fd.State, fd.Enforced)
				}
			}
			// v1.240 (owner 2026-12-07): the size is checked BEFORE anything is loaded (snapshot line
			// counts, no per-entry allocation), against the limit in force on this host: the smaller
			// of the total limit and the resource-profile cap (feeds.EffectiveFeedLimit).
			feedLimit := feeds.EffectiveFeedLimit()
			if len(fd.Enforced) > 0 {
				ref, serr := feeds.CheckEnforcedSize(feedsDir, fd.Enforced, feedLimit)
				if serr != nil {
					return SocketResponse{Success: false, Error: "enforced feed unreadable, sync refused (existing feed protection kept): " + serr.Error(),
						Data: map[string]any{ipc.KeyEffect: string(ipc.EffectRefused)}}
				}
				if ref != nil {
					log.Printf("[SYNC] Feeds REFUSED before loading: %s", ref.Text())
					feedsRefusedOversize = true
					feedsRefusedCount = ref.Entries
					feedsRefusedDetail = ref
				}
			}
			if len(fd.Enforced) > 0 && !feedsRefusedOversize {
				// v1.241 row 1297: public address classes only, refusals counted and logged per feed.
				ipv4Set, ipv6Set, ipv4CIDRSet, ipv6CIDRSet, feedErr := loadEnforcedFeedsPublic(feedsDir, fd.Enforced)
				if feedErr != nil {
					return SocketResponse{Success: false, Error: "enforced feed unreadable, sync refused (existing feed protection kept): " + feedErr.Error(),
						Data: map[string]any{ipc.KeyEffect: string(ipc.EffectRefused)}}
				}
				if feedErr == nil {
					// Pre-allocate slices with exact capacity to avoid reallocation overhead
					// With 15,000+ CIDRs, this prevents ~14 slice doublings
					ipv4CIDRs := make([]string, 0, len(ipv4Set)+len(ipv4CIDRSet))
					ipv6CIDRs := make([]string, 0, len(ipv6Set)+len(ipv6CIDRSet))
					for ip := range ipv4Set {
						ipv4CIDRs = append(ipv4CIDRs, ip+"/32")
					}
					for cidr := range ipv4CIDRSet {
						ipv4CIDRs = append(ipv4CIDRs, cidr)
					}
					for ip := range ipv6Set {
						ipv6CIDRs = append(ipv6CIDRs, ip+"/128")
					}
					for cidr := range ipv6CIDRSet {
						ipv6CIDRs = append(ipv6CIDRs, cidr)
					}

					// v1.240: one measured limit (feeds.MaxFeedEntries) for IPv4 + IPv6 together. Above
					// it the feed part is REFUSED, never truncated: the v1.35 cap kept the first 1 M
					// IPv4 entries and gave IPv6 what was left (nothing), so the IPv6 replace removed
					// the live IPv6 feed entries while the IPv4 replace timed out (lab 2026-12-06).
					totalFeedCIDRs := len(ipv4CIDRs) + len(ipv6CIDRs)
					// Memory safety check before loading feeds into nftables
					// CIDR merging can use 3x memory temporarily
					const bytesPerCIDR = 300 // conservative estimate
					estimatedFeedBytes := int64(totalFeedCIDRs) * bytesPerCIDR
					if totalFeedCIDRs > feedLimit.Limit { // the line count above already passed; kept as a second guard
						log.Printf("[SYNC] Feeds REFUSED: %d entries (IPv4 %d + IPv6 %d) exceed %s; feed part not applied, previous IPv4 and IPv6 feed sets kept",
							totalFeedCIDRs, len(ipv4CIDRs), len(ipv6CIDRs), feedLimit)
						feedsRefusedOversize = true
						feedsRefusedCount = totalFeedCIDRs
						feedsRefusedDetail = &feeds.RefusedFeeds{Entries: totalFeedCIDRs, Limit: feedLimit, Feeds: map[string]int{}}
					} else if !safety.CanAllocate(estimatedFeedBytes) {
						log.Printf("[SYNC] Warning: Skipping feeds - insufficient memory for %d CIDRs (need ~%s)",
							totalFeedCIDRs, safety.FormatBytes(estimatedFeedBytes))
						// Track protection trigger for visibility
						feedsSkipped = true
						feedsCIDRCount = totalFeedCIDRs
						feedsMemNeeded = estimatedFeedBytes
						// Skip feeds but continue with sync - don't fail entirely
					} else {
						// INC3: queue feed CIDRs for the unified canonical replace (feeds + geoban +
						// blacklist.d CIDRs in ONE flush-first replace; replaceSetElementsViaFile is
						// the sole writer of the shared blacklist_ipv4/_ipv6 interval sets).
						if len(ipv4CIDRs) > 0 {
							unifiedBlacklistV4 = append(unifiedBlacklistV4, ipv4CIDRs...)
							feedsIPv4Loaded = len(ipv4CIDRs)
							log.Printf("[SYNC] Feeds IPv4: %d input CIDRs queued for unified replace", len(ipv4CIDRs))
						}

						// IPv6 feeds → unified replace
						if len(ipv6CIDRs) > 0 {
							unifiedBlacklistV6 = append(unifiedBlacklistV6, ipv6CIDRs...)
							feedsIPv6Loaded = len(ipv6CIDRs)
							log.Printf("[SYNC] Feeds IPv6: %d input CIDRs queued for unified replace", len(ipv6CIDRs))
						}
						// Memory cleanup: clear CIDR slices after loading to nftables
						// These slices can hold 100-200MB that's no longer needed
						ipv4CIDRs = nil
						ipv6CIDRs = nil
					} // end else CanAllocate
					// Memory cleanup: clear feed maps to allow garbage collection
					// These maps can hold 400-800MB and are no longer needed after conversion
					ipv4Set = nil
					ipv6Set = nil
					ipv4CIDRSet = nil
					ipv6CIDRSet = nil
				}
			}
		} // end else ShouldSkipFeeds
	} // end if !quickMode (feeds)

	// ==========================================================================
	// GEOBAN LOADING - Load geoban CIDRs if any ban files exist
	// Skip in quick mode (postinst sync) to avoid 3-5 minute delay
	// ==========================================================================
	var geobanIPv4Loaded, geobanIPv6Loaded int
	if !quickMode {
		// v1.241: the switch comes first. Switched off = no country prefixes in the union, so the
		// replace below removes them from the kernel; the country files stay on disk.
		if off, serr := util.GeobanSwitch(configDir); off && serr != nil {
			// "off" may be wrong without that file (v1.242)
			unreadSources = append(unreadSources, fmt.Errorf("geoban switch: %w", serr))
		} else if off {
			log.Printf("[SYNC] Geoban: switched off (GEOBAN_ENABLED); no country is blocked")
		} else if safety.ShouldSkipGeoban() { // memory pressure
			log.Printf("[SYNC] Memory pressure %s: skipping geoban", safety.GetMemoryPressureLevel())
			geobanSkipped = true
		} else {
			// v1.242: a list that cannot be read is unknown, not removed (see unreadSources).
			geobanData, geoErr := ruleset.CountryBans(configDir + "/geoban.d")
			if geoErr != nil {
				unreadSources = append(unreadSources, geoErr)
			}
			if geobanData != nil {
				// Memory safety check before loading geoban into nftables
				// Geoban can have 20K+ CIDRs per country (CN, RU, etc.)
				const bytesPerCIDR = 300 // conservative estimate
				totalGeoCIDRs := len(geobanData.IPv4) + len(geobanData.IPv6)
				estimatedGeoBytes := int64(totalGeoCIDRs) * bytesPerCIDR
				if !safety.CanAllocate(estimatedGeoBytes) {
					log.Printf("[SYNC] Warning: Skipping geoban - insufficient memory for %d CIDRs (need ~%s)",
						totalGeoCIDRs, safety.FormatBytes(estimatedGeoBytes))
					// Track protection trigger for visibility
					geobanSkipped = true
					geobanCIDRCount = totalGeoCIDRs
					geobanMemNeeded = estimatedGeoBytes
					// Skip geoban but continue with sync - don't fail entirely
				} else {
					// v1.241 row 1297: public address classes only, refusals counted and logged.
					geoRefused := classRefusals{}
					geobanData.IPv4 = admitPublic(geobanData.IPv4, geoRefused)
					geobanData.IPv6 = admitPublic(geobanData.IPv6, geoRefused)
					if t := geoRefused.total(); t > 0 {
						log.Printf("[SYNC] Geoban: %d entries refused, not a public address class (%s)", t, geoRefused)
					}
					// INC3: queue geoban CIDRs for the unified canonical replace (feeds +
					// geoban + blacklist.d CIDRs in ONE flush-first replace — closes the
					// pre-existing feed-vs-geoban clobber where the second replace wiped the
					// first). All ban sources share blacklist_ipv4/_ipv6.
					if len(geobanData.IPv4) > 0 {
						unifiedBlacklistV4 = append(unifiedBlacklistV4, geobanData.IPv4...)
						geobanIPv4Loaded = len(geobanData.IPv4)
						log.Printf("[SYNC] Geoban IPv4: %d input CIDRs queued for unified replace", len(geobanData.IPv4))
					}

					// IPv6 geoban → unified replace
					if len(geobanData.IPv6) > 0 {
						unifiedBlacklistV6 = append(unifiedBlacklistV6, geobanData.IPv6...)
						geobanIPv6Loaded = len(geobanData.IPv6)
						log.Printf("[SYNC] Geoban IPv6: %d input CIDRs queued for unified replace", len(geobanData.IPv6))
					}
					// Memory cleanup: clear geoban data to allow garbage collection
					// Geoban can hold 200-400MB that's no longer needed after loading
					geobanData.IPv4 = nil
					geobanData.IPv6 = nil
					geobanData = nil
				} // end else CanAllocate
			}
		} // end else ShouldSkipGeoban
	} // end if !quickMode (geoban)

	for _, err := range unreadSources {
		log.Printf("[SYNC] Warning: ban source unreadable: %v; its entries are not loaded, the ranges already in blacklist_ipv4 and blacklist_ipv6 are kept", err)
		if quickMode {
			continue // a quick sync does not write these two sets: nothing it was asked for is missing
		}
		for _, set := range []string{"blacklist_ipv4", "blacklist_ipv6"} {
			partialReasons = append(partialReasons, fmt.Sprintf("%s_source_unreadable (%v)", set, err))
		}
	}

	// INC3: ONE canonical replace of the interval blacklist sets with the UNION of
	// feeds + geoban + blacklist.d CIDRs. AddCIDRElementsWithStats →
	// replaceSetElementsViaFile (flush+add in a single nft -f) is the SOLE writer of
	// blacklist_ipv4/_ipv6 → no feed/geoban/blacklist.d clobber, no string-diff churn,
	// blacklist.d CIDRs survive feed reload. Skipped if a source was memory-pressure
	// skipped (the union would be incomplete → don't partial-replace and wipe the
	// skipped source's prior content) or in quickMode (feeds/geoban deferred). IPv4+IPv6.
	var exemptSubtractedV4, exemptSubtractedV6 int
	var exemptOmitted []string // exemption_split_limit: inputs NOT loaded at all (protection gap)
	var v4ReplaceFailed bool
	if !quickMode && !feedsSkipped && !geobanSkipped && !feedsRefusedOversize {
		// P1S-A NEVER-BAN ON THE BULK PATH (v1.231.0).
		//
		// Every producer feeding this replace — blacklist.d CIDRs, feeds (single IPs
		// were rewritten to "<ip>/32" above), geoban — reached the kernel with NO
		// never-ban check. backend.Ban and backend.AddElement each consult the
		// exemption authority, but both take a single ADDRESS, and this path carries
		// only PREFIXES: IsExempt returns false for all of them, so there was no
		// guard here to bypass — there was no guard at all. An exempt address inside
		// any feed or geoban prefix was written to blacklist_ipv4/_ipv6, which
		// install/nftables/nftables.conf.tpl drops BEFORE the
		// "ct state established,related accept" — i.e. it cuts the live admin SSH
		// session, not merely future connections.
		//
		// SubtractExempt splits each covering prefix around the exempt addresses
		// instead of dropping it, so one admin IP inside a wide feed prefix cannot
		// disable that prefix's protection. Fail-safe: an unloaded or empty exempt
		// snapshot subtracts nothing and the feed load proceeds unchanged.
		var om4, om6 []string
		unifiedBlacklistV4, exemptSubtractedV4, om4 = d.backend.SubtractExempt(unifiedBlacklistV4)
		unifiedBlacklistV6, exemptSubtractedV6, om6 = d.backend.SubtractExempt(unifiedBlacklistV6)
		exemptOmitted = append(om4, om6...)
		if exemptSubtractedV4 > 0 || exemptSubtractedV6 > 0 {
			log.Printf("[SYNC] NEVER-BAN: %d IPv4 + %d IPv6 input CIDRs covered a never-ban-exempt address and were split/dropped before the unified blacklist replace",
				exemptSubtractedV4, exemptSubtractedV6)
		}

		// v1.236: a failed replace was only logged while the sync still answered success;
		// it is now part of the effect ("partial"), so callers can see it.
		// v1.236 F5/F6: the replace runs for an empty union too (the union is complete
		// here, so removed durable entries must leave the kernel) and carries the live
		// timed elements — detector / LoginMon CIDR bans — with their remaining lifetime.
		for _, u := range []struct {
			set    *nftables.Set
			family string
			name   string
			union  []string
		}{
			{blacklistIPv4Set, "ip", "blacklist_ipv4", unifiedBlacklistV4},
			{blacklistIPv6Set, "ip6", "blacklist_ipv6", unifiedBlacklistV6},
		} {
			if u.set == nil {
				continue
			}
			// v1.240: the two families move together. When the IPv4 replace was not applied,
			// the IPv6 replace is not run either, so the kernel keeps one consistent previous
			// state (the lab 2026-12-06 saw IPv4 kept and IPv6 emptied).
			if u.family == "ip6" && v4ReplaceFailed {
				log.Printf("[SYNC] Warning: unified %s replace not run (set unchanged): the IPv4 replace was not applied", u.name)
				partialReasons = append(partialReasons, u.name+"_replace_skipped_ipv4_failed")
				continue
			}
			durable, carried, reason, err := d.replaceBanRanges(nft, u.set, u.family, u.name, u.union, len(unreadSources) > 0, banChanges)
			if errors.Is(err, nftsync.ErrBanLifetimes) {
				log.Printf("[SYNC] Warning: unified %s loaded, but: %v", u.name, err)
				partialReasons = append(partialReasons, u.name+"_lifetimes_not_exact")
				continue
			}
			if err != nil {
				log.Printf("[SYNC] Warning: unified %s replace not applied (set unchanged): %v", u.name, err)
				partialReasons = append(partialReasons, reason)
				if u.family == "ip" {
					v4ReplaceFailed = true
				}
				continue
			}
			log.Printf("[SYNC] Unified %s replace: %d durable elements (feeds+geoban+blacklist.d), %d timed kept", u.name, durable, carried)
		}
	}

	// Force garbage collection after large sync to release memory immediately
	// Without this, ~800MB-1.3GB can remain allocated until next GC cycle
	if !quickMode {
		goruntime.GC()
	}

	// ==========================================================================
	// PROTECTION STATE TRACKING
	// Record if feeds/geoban were skipped for visibility in health/CLI
	// ==========================================================================
	if feedsSkipped || geobanSkipped {
		if err := safety.RecordProtectionTriggered(feedsSkipped, geobanSkipped,
			feedsCIDRCount, geobanCIDRCount, feedsMemNeeded, geobanMemNeeded); err != nil {
			log.Printf("[SYNC] Warning: Failed to record protection state: %v", err)
		}
	} else if !quickMode {
		// Clear protection state if sync completed fully
		_ = safety.ClearProtectionState()
	}

	// v1.89 INV-M-008: Wire safety metrics → Prometheus gauges (call site 1 of 2).
	// These setters were defined in nftban.go but never called from sync.
	metrics.SetProtectionActive(feedsSkipped || geobanSkipped)
	metrics.SetProtectionFeedsSkipped(feedsSkipped)
	metrics.SetProtectionGeobanSkipped(geobanSkipped)
	metrics.SetMemoryPressureLevel(int(safety.GetMemoryPressureLevel()))

	// Build response with protection status
	respData := map[string]any{
		"whitelist_ipv4_added":   result.WhitelistIPv4.IPsAdded,
		"whitelist_ipv4_removed": result.WhitelistIPv4.IPsRemoved,
		"whitelist_ipv6_added":   result.WhitelistIPv6.IPsAdded,
		"whitelist_ipv6_removed": result.WhitelistIPv6.IPsRemoved,
		// INC3: interval blacklist sets are now replace-based (not string-diff via
		// FullSync), so there are no per-sync add/removed diff counts here. result
		// .BlacklistIPv4/IPv6 are nil (FullSync skipped them) — report 0 and rely on
		// feeds/geoban loaded counts below + the unified replace logs.
		"blacklist_ipv4_added":   0,
		"blacklist_ipv4_removed": 0,
		"blacklist_ipv6_added":   0,
		"blacklist_ipv6_removed": 0,
		"feeds_ipv4_loaded":      feedsIPv4Loaded,
		"feeds_ipv6_loaded":      feedsIPv6Loaded,
		"geoban_ipv4_loaded":     geobanIPv4Loaded,
		"geoban_ipv6_loaded":     geobanIPv6Loaded,
		"tcp_ports_in":           len(allPorts.TCPPortsIn),
		"tcp_ports_out":          len(allPorts.TCPPortsOut),
		"udp_ports_in":           len(allPorts.UDPPortsIn),
		"udp_ports_out":          len(allPorts.UDPPortsOut),
		"pressure_level":         safety.GetMemoryPressureLevel().String(),
		// P1S-A: per-sync count of input CIDRs that covered a never-ban-exempt
		// address and were split/dropped. Reported unconditionally (including as 0)
		// so an operator can tell "the guard ran and found nothing" apart from "the
		// guard is not there" — a silent regression must be visible, not inferred.
		"exempt_subtracted_ipv4": exemptSubtractedV4,
		"exempt_subtracted_ipv6": exemptSubtractedV6,
		// v1.235 (owner 2026-10-08): inputs dropped WHOLE at the split limit are a
		// protection gap, never a normal split: own count, the prefixes, and the
		// operation is reported DEGRADED (no false success).
		"exempt_split_limit_omitted": len(exemptOmitted),
	}
	if len(exemptOmitted) > 0 {
		respData["exempt_split_limit_prefixes"] = exemptOmitted
		respData["degraded"] = true
		respData["degraded_reason"] = "exemption_split_limit"
		partialReasons = append(partialReasons, "exemption_split_limit")
	}
	if feedsSkipped {
		partialReasons = append(partialReasons, "feeds_skipped_memory")
	}
	if feedsRefusedOversize {
		partialReasons = append(partialReasons, feeds.ReasonFeedsRefusedOversize)
		respData["feeds_refused_oversize"] = true
		respData["feeds_refused_count"] = feedsRefusedCount
		if feedsRefusedDetail != nil {
			respData["feeds_limit"] = feedsRefusedDetail.Limit.Limit
			respData["feeds_limit_kind"] = feedsRefusedDetail.Limit.Kind
			respData["feeds_refused_detail"] = feedsRefusedDetail
			respData["feeds_refused_text"] = feedsRefusedDetail.Text()
		}
	}
	if geobanSkipped {
		partialReasons = append(partialReasons, "geoban_skipped_memory")
	}
	// v1.236 (design §7): the feed authority in force for this sync (one key per reason).
	if feedDecision.State != "" {
		respData["feed_authority"] = feedDecision.State
		respData["feeds_enforced"] = feedDecision.Enforced
		if len(feedDecision.Expired) > 0 {
			respData["feeds_expired"] = feedDecision.Expired
		}
		if len(feedDecision.Reasons) > 0 {
			respData["feed_authority_reasons"] = feedDecision.Reasons
			respData["feed_authority_texts"] = feedDecision.Texts
		}
	}
	// v1.236: blacklist.d single IPs (acknowledged commits only; see UpsertPermanentElements).
	respData["blacklist_manual_added"] = manualAdded
	respData["blacklist_manual_replaced"] = manualReplaced
	respData[ipc.KeyEffect] = string(ipc.EffectApplied)
	if len(partialReasons) > 0 {
		respData[ipc.KeyEffect] = string(ipc.EffectPartial)
		respData["partial_reasons"] = partialReasons
	}

	// Add protection status to response for CLI visibility
	if feedsSkipped || geobanSkipped {
		respData["protection_active"] = true
		respData["feeds_skipped"] = feedsSkipped
		respData["geoban_skipped"] = geobanSkipped
		if feedsSkipped {
			respData["feeds_skipped_count"] = feedsCIDRCount
		}
		if geobanSkipped {
			respData["geoban_skipped_count"] = geobanCIDRCount
		}
	}

	return SocketResponse{
		Success: result.Success,
		Data:    respData,
	}
}

// handleLoadCIDRsRequest loads CIDRs into a blacklist or whitelist set
func (d *Daemon) handleLoadCIDRsRequest(params map[string]any) SocketResponse {
	setType, _ := params["set_type"].(string) // "blacklist" or "whitelist"
	if setType == "" {
		setType = "blacklist"
	}

	// Memory safety pre-check: estimate memory needs before loading
	// Each CIDR in Go uses ~100 bytes for the string + parsing overhead
	// CIDR merging can temporarily 2-3x memory usage during sort/merge
	const bytesPerCIDREstimate = 300 // conservative estimate including merge overhead

	// Get CIDRs from params
	cidrsRaw, ok := params["cidrs"].([]any)

	// v1.241 row 1283: emptying the set is its own explicit request, never the result of an
	// empty or filtered list (an empty list still means "load from the feed/trust directory").
	if empty, _ := params["replace_empty"].(bool); empty {
		if len(cidrsRaw) > 0 {
			return SocketResponse{Success: false, Error: "replace_empty with a non-empty cidrs list: send one or the other; nothing loaded",
				Data: map[string]any{ipc.KeyEffect: string(ipc.EffectRefused)}}
		}
		return d.loadCIDRsIntoSets(setType, nil, nil, true)
	}

	if !ok || len(cidrsRaw) == 0 {
		// Try to load from feeds/trust directory
		_, _, dataDir, _ := getDaemonPaths()

		var ipv4CIDRs, ipv6CIDRs []string

		if setType == "blacklist" {
			// Load feeds: only those the ONE feed authority enforces (v1.238 D5-2, owner GO
			// 2026-11-20). Never a disabled, not-enabled or expired feed; additive as before.
			feedsDir := dataDir + "/feeds"
			fcfg := nftbanconf.MustLoad()
			// v1.238 D-1: current master switch; unreadable configuration loads nothing (unknown).
			eff, eerr := nftbanconf.LoadEffective()
			if eerr != nil {
				return SocketResponse{Success: false, Error: "feed configuration unreadable, nothing loaded: " + eerr.Error()}
			}
			fd, ferr := feeds.Evaluate(fcfg.ConfigDir, fcfg.DataDir, eff.FeedsEnabled)
			if ferr != nil {
				return SocketResponse{Success: false, Error: "feed authority undecidable, nothing loaded: " + ferr.Error()}
			}
			if fd.DamagedErr != nil { // v1.242: this request replaces the set, so it needs every list
				return SocketResponse{Success: false, Error: "stored feed list damaged, nothing loaded: " + fd.DamagedErr.Error()}
			}
			if len(fd.Enforced) == 0 {
				return SocketResponse{Success: true, Data: map[string]any{"loaded": 0, "note": "no enforced feeds"}}
			}
			ipv4Set, ipv6Set, ipv4CIDRSet, ipv6CIDRSet, err := feeds.LoadEnforcedFeeds(feedsDir, fd.Enforced)
			if err != nil {
				return SocketResponse{Success: false, Error: "failed to load feeds: " + err.Error()}
			}

			// Pre-allocate slices with exact capacity to avoid reallocation overhead
			ipv4CIDRs = make([]string, 0, len(ipv4Set)+len(ipv4CIDRSet))
			ipv6CIDRs = make([]string, 0, len(ipv6Set)+len(ipv6CIDRSet))
			for ip := range ipv4Set {
				ipv4CIDRs = append(ipv4CIDRs, ip+"/32")
			}
			for cidr := range ipv4CIDRSet {
				ipv4CIDRs = append(ipv4CIDRs, cidr)
			}
			for ip := range ipv6Set {
				ipv6CIDRs = append(ipv6CIDRs, ip+"/128")
			}
			for cidr := range ipv6CIDRSet {
				ipv6CIDRs = append(ipv6CIDRs, cidr)
			}

			// Memory safety check before CIDR merging (which can 3x memory temporarily)
			totalCIDRs := len(ipv4CIDRs) + len(ipv6CIDRs)
			// v1.240: the one feed limit (feeds.MaxFeedEntries), both families together.
			if lim := feeds.EffectiveFeedLimit(); totalCIDRs > lim.Limit {
				// v1.240 owner text (2026-12-07): result first, then selected / limit.
				return SocketResponse{Success: false, Error: strings.Join(feeds.RefusalLines(feeds.ReasonFeedsRefusedOversize, feeds.Thousands(totalCIDRs), lim, "", ""), "; "),
					Data: map[string]any{ipc.KeyEffect: string(ipc.EffectRefused), "partial_reasons": []string{feeds.ReasonFeedsRefusedOversize}}}
			}
			estimatedBytes := int64(totalCIDRs) * bytesPerCIDREstimate
			if !safety.CanAllocate(estimatedBytes) {
				mem := safety.AvailableMem()
				return SocketResponse{
					Success: false,
					Error: fmt.Sprintf("insufficient memory for %d CIDRs: need ~%s, available %s",
						totalCIDRs, safety.FormatBytes(estimatedBytes), safety.FormatBytes(mem.Avail)),
				}
			}
		} else {
			// Load trust feeds
			trustDir := dataDir + "/trust"
			files, err := os.ReadDir(trustDir)
			if err != nil {
				return SocketResponse{Success: false, Error: "failed to read trust directory: " + err.Error()}
			}

			for _, file := range files {
				if file.IsDir() || !strings.HasSuffix(file.Name(), ".txt") {
					continue
				}

				content, err := os.ReadFile(trustDir + "/" + file.Name())
				if err != nil {
					continue
				}

				lines := strings.Split(string(content), "\n")
				for _, line := range lines {
					line = strings.TrimSpace(line)
					if line == "" || strings.HasPrefix(line, "#") {
						continue
					}

					if strings.Contains(line, ":") {
						// IPv6
						if !strings.Contains(line, "/") {
							line += "/128"
						}
						ipv6CIDRs = append(ipv6CIDRs, line)
					} else {
						// IPv4
						if !strings.Contains(line, "/") {
							line += "/32"
						}
						ipv4CIDRs = append(ipv4CIDRs, line)
					}
				}
			}

			// Memory safety check for trust feeds
			totalCIDRs := len(ipv4CIDRs) + len(ipv6CIDRs)
			estimatedBytes := int64(totalCIDRs) * bytesPerCIDREstimate
			if !safety.CanAllocate(estimatedBytes) {
				mem := safety.AvailableMem()
				return SocketResponse{
					Success: false,
					Error: fmt.Sprintf("insufficient memory for %d trust CIDRs: need ~%s, available %s",
						totalCIDRs, safety.FormatBytes(estimatedBytes), safety.FormatBytes(mem.Avail)),
				}
			}
		}

		// Load into nftables
		return d.loadCIDRsIntoSets(setType, ipv4CIDRs, ipv6CIDRs, false)
	}

	// Parse CIDRs from params - pre-allocate to avoid repeated reallocations
	ipv4CIDRs := make([]string, 0, len(cidrsRaw))
	ipv6CIDRs := make([]string, 0, len(cidrsRaw)/10) // IPv6 typically much less common
	for _, cidrRaw := range cidrsRaw {
		cidr, ok := cidrRaw.(string)
		if !ok {
			cidr = fmt.Sprint(cidrRaw) // counted as an input; fails CIDR parsing (row 1283)
		}
		if strings.Contains(cidr, ":") {
			ipv6CIDRs = append(ipv6CIDRs, cidr)
		} else {
			ipv4CIDRs = append(ipv4CIDRs, cidr)
		}
	}

	// Memory safety check for direct CIDRs
	totalCIDRs := len(ipv4CIDRs) + len(ipv6CIDRs)
	// v1.241 row 1006 (b): the feed limit applies to a caller-supplied blacklist list too
	// (nftban-core feeds load sends one; before, only the daemon's own feed load was capped).
	if setType != "whitelist" {
		if lim := feeds.EffectiveFeedLimit(); totalCIDRs > lim.Limit {
			return SocketResponse{Success: false, Error: strings.Join(feeds.RefusalLines(feeds.ReasonFeedsRefusedOversize, feeds.Thousands(totalCIDRs), lim, "", ""), "; "),
				Data: map[string]any{ipc.KeyEffect: string(ipc.EffectRefused), "partial_reasons": []string{feeds.ReasonFeedsRefusedOversize}}}
		}
	}
	estimatedBytes := int64(totalCIDRs) * bytesPerCIDREstimate
	if !safety.CanAllocate(estimatedBytes) {
		mem := safety.AvailableMem()
		return SocketResponse{
			Success: false,
			Error: fmt.Sprintf("insufficient memory for %d CIDRs: need ~%s, available %s",
				totalCIDRs, safety.FormatBytes(estimatedBytes), safety.FormatBytes(mem.Avail)),
		}
	}

	return d.loadCIDRsIntoSets(setType, ipv4CIDRs, ipv6CIDRs, false)
}

// loadCIDRsIntoSets loads CIDRs into the appropriate nftables sets
// explicitEmpty (the replace_empty request, v1.241 row 1283) replaces both sets with nothing.
func (d *Daemon) loadCIDRsIntoSets(setType string, ipv4CIDRs, ipv6CIDRs []string, explicitEmpty bool) SocketResponse {
	in4, in6 := len(ipv4CIDRs), len(ipv6CIDRs)

	// Determine set names
	var setNameV4, setNameV6 string
	if setType == "whitelist" {
		setNameV4 = "whitelist_ipv4"
		setNameV6 = "whitelist_ipv6"
	} else {
		setNameV4 = "blacklist_ipv4"
		setNameV6 = "blacklist_ipv6"
	}

	// P1S-A NEVER-BAN ON THE load_cidrs VERB (v1.231.0).
	//
	// This is the SECOND independent writer of blacklist_ipv4/_ipv6 from feed data
	// (handleLoadCIDRsRequest loads /var/lib/nftban/feeds itself when the caller
	// sends no explicit list), so guarding only the sync handler would have left a
	// live bypass of the same invariant. Scoped by target set, not by verb: the
	// whitelist form of this call must NOT be subtracted — removing an admin IP from
	// a whitelist replace would be the very lockout this guard exists to prevent.
	var exemptSubtracted int
	var exemptOmitted []string // exemption_split_limit: inputs NOT loaded at all (protection gap)
	if nftbackend.IsEnforcementSet(setNameV4) || nftbackend.IsEnforcementSet(setNameV6) {
		var n4, n6 int
		var om4, om6 []string
		ipv4CIDRs, n4, om4 = d.backend.SubtractExempt(ipv4CIDRs)
		ipv6CIDRs, n6, om6 = d.backend.SubtractExempt(ipv6CIDRs)
		exemptSubtracted = n4 + n6
		exemptOmitted = append(om4, om6...)
		if exemptSubtracted > 0 {
			log.Printf("[LOAD_CIDRS] NEVER-BAN: %d IPv4 + %d IPv6 input CIDRs covered a never-ban-exempt address and were split/dropped before loading into %s/%s",
				n4, n6, setNameV4, setNameV6)
		}
	}

	// v1.241 row 1283: canonicalize both families BEFORE any write, then decide. A family whose
	// input was not empty but leaves nothing to load (every entry invalid, bogon/oversized or
	// never-ban exempt) refuses the whole request and both sets stay as they are: a replace
	// with nothing would have emptied the set (the blacklist fails open; the whitelist loses
	// the admin addresses). Emptying a set on purpose is the explicit replace_empty request.
	var canon4, canon6 []string
	var ipv4Stats, ipv6Stats *nftsync.MergeStats
	if !explicitEmpty {
		var err error
		if len(ipv4CIDRs) > 0 {
			if canon4, ipv4Stats, err = nftsync.CanonicalCIDRElements(ipv4CIDRs); err != nil {
				return SocketResponse{Success: false, Error: "failed to prepare IPv4 CIDRs, nothing loaded: " + err.Error()}
			}
		}
		if len(ipv6CIDRs) > 0 {
			if canon6, ipv6Stats, err = nftsync.CanonicalCIDRElements(ipv6CIDRs); err != nil {
				return SocketResponse{Success: false, Error: "failed to prepare IPv6 CIDRs, nothing loaded: " + err.Error()}
			}
		}
		if why := cidrLoadRefusal(in4, canon4, setNameV4) + cidrLoadRefusal(in6, canon6, setNameV6); why != "" {
			return SocketResponse{Success: false, Error: strings.TrimSuffix(why, "; ") + "; nothing loaded, both sets kept unchanged",
				Data: map[string]any{ipc.KeyEffect: string(ipc.EffectRefused), "reason": "load_cidrs_nothing_valid"}}
		}
	}

	// Use backend's shared nftables manager
	var nft *nftsync.NFTManager
	if d.backend != nil {
		nft = d.backend.GetNFTManager()
	}
	if nft == nil {
		return SocketResponse{Success: false, Error: "nftables backend not initialized"}
	}
	// A1 (BOOT-RULESET-LOAD-FAILURE): load_cidrs fills sets of an installed ruleset; it never
	// creates the infrastructure. Checked before the first write (the steps above only read).
	if refusal := refuseWithoutInfrastructure("load_cidrs"); refusal != nil {
		return *refusal
	}

	// The list replaces the stored part of a ban set; the live timed bans are kept (as in the full
	// sync). An explicit empty replace and a whitelist are written as they are.
	replace := func(set *nftables.Set, family, name string, elements []string) error {
		if explicitEmpty || !nftsync.IsBanRangeSetName(name) {
			defer nftsync.LockBanRanges()()
			return nft.ReplaceCIDRUnion(set, elements)
		}
		_, _, _, err := d.replaceBanRanges(nft, set, family, name, elements, false, nil)
		return err
	}

	// Load IPv4 CIDRs (one flush+add transaction per set)
	if len(canon4) > 0 || explicitEmpty {
		tableIPv4, err := nft.GetOrCreateTable(nftables.TableFamilyIPv4)
		if err != nil {
			return SocketResponse{Success: false, Error: "failed to get IPv4 table: " + err.Error()}
		}

		setIPv4, err := nft.GetOrCreateIntervalSet(tableIPv4, setNameV4, true)
		if err != nil {
			return SocketResponse{Success: false, Error: "failed to get " + setNameV4 + " set: " + err.Error()}
		}

		if err := replace(setIPv4, "ip", setNameV4, canon4); err != nil {
			// Check for overlap errors (not fatal)
			// Note: nftables kernel returns this as a string - no typed error available
			if !strings.Contains(err.Error(), "conflicting intervals") {
				return SocketResponse{Success: false, Error: "failed to load IPv4 CIDRs: " + err.Error()}
			}
		}
	}

	// Load IPv6 CIDRs
	if len(canon6) > 0 || explicitEmpty {
		tableIPv6, err := nft.GetOrCreateTable(nftables.TableFamilyIPv6)
		if err != nil {
			return SocketResponse{Success: false, Error: "failed to get IPv6 table: " + err.Error()}
		}

		setIPv6, err := nft.GetOrCreateIntervalSet(tableIPv6, setNameV6, false)
		if err != nil {
			return SocketResponse{Success: false, Error: "failed to get " + setNameV6 + " set: " + err.Error()}
		}

		if err := replace(setIPv6, "ip6", setNameV6, canon6); err != nil {
			return SocketResponse{Success: false, Error: "failed to load IPv6 CIDRs: " + err.Error()}
		}
	}

	// Build response data
	totalInput := len(ipv4CIDRs) + len(ipv6CIDRs)
	data := map[string]any{
		"set_type":    setType,
		"ipv4_input":  len(ipv4CIDRs),
		"ipv6_input":  len(ipv6CIDRs),
		"total_input": totalInput,
		// P1S-A: inputs that covered a never-ban-exempt address and were
		// split/dropped. Always present for an enforcement target so the guard's
		// presence is observable, not inferred.
		"exempt_subtracted": exemptSubtracted,
		// v1.235 (owner 2026-10-08): see the sync handler: own count + DEGRADED.
		"exempt_split_limit_omitted": len(exemptOmitted),
	}
	if len(exemptOmitted) > 0 {
		data["exempt_split_limit_prefixes"] = exemptOmitted
		data["degraded"] = true
		data["degraded_reason"] = "exemption_split_limit"
	}

	// BUG-008 FIX: Update CIDR metrics for Prometheus
	metrics.SetCIDRCurrentTotal(totalInput)

	if ipv4Stats != nil {
		data["ipv4_output_ranges"] = ipv4Stats.OutputRanges
		data["ipv4_reduction_pct"] = ipv4Stats.ReductionPct
	}
	if ipv6Stats != nil {
		data["ipv6_output_ranges"] = ipv6Stats.OutputRanges
		data["ipv6_reduction_pct"] = ipv6Stats.ReductionPct
	}
	if explicitEmpty {
		data["emptied"] = true // v1.241 row 1283: the requested empty replace, not a filtered one
	}

	return SocketResponse{
		Success: true,
		Data:    data,
	}
}

// cidrLoadRefusal (v1.241 row 1283) is the reason a load_cidrs family must not be written:
// inputs arrived but nothing valid is left to load. No inputs at all is not a refusal (that
// family is simply not touched). Empty string means load.
func cidrLoadRefusal(inputs int, canonical []string, setName string) string {
	if inputs > 0 && len(canonical) == 0 {
		return fmt.Sprintf("all %d entries for %s were invalid, filtered (bogon/oversized) or never-ban exempt; ", inputs, setName)
	}
	return ""
}

// partitionCIDRTokens splits blacklist tokens into single IPs (no "/") and CIDRs
// ("/"). Used by the sync handler to route blacklist.d single IPs to the manual
// hash sets while CIDRs continue to the interval path (BLACKLIST_TOPOLOGY_CLEANUP).
func partitionCIDRTokens(items []string) (singles, cidrs []string) {
	for _, it := range items {
		if strings.Contains(it, "/") {
			cidrs = append(cidrs, it)
		} else {
			singles = append(singles, it)
		}
	}
	return singles, cidrs
}

// intervalSetsOwnedByAtomicSync are the protection-critical interval blacklist sets
// whose ONLY writer is the atomic FULL-sync path (nftsync.FullSync →
// replaceSetElementsViaFile, a single `nft -f` flush+add transaction). The legacy,
// non-atomic opqueue replace_set path (buffer.applyReplace: flush THEN add, separate
// netlink transactions) would re-introduce a transient empty-set fail-open window on a
// protection set. L2e fences it here (reject-guard); it is unreachable from the shipped
// shell today (no nft_ipc_replace_set producer), so this only denies a latent surface.
var intervalSetsOwnedByAtomicSync = map[string]bool{
	"blacklist_ipv4": true,
	"blacklist_ipv6": true,
}

// handleReplaceSetRequest handles the legacy bulk replace_set IPC verb.
//
// NOTE: this is NOT the feed/geoban writer. Since v1.213.0 SET_APPLY_SINGLE_WRITER the
// interval blacklist sets are written atomically by the FULL-sync path (setsync). This
// legacy verb is retained only for mixed-version IPC acceptance and has no shipped shell
// producer; full retirement is SET_APPLY_SINGLE_WRITER phase-2. L2e denies it the
// atomic-owned protection interval sets so the non-atomic path can never touch them.
func (d *Daemon) handleReplaceSetRequest(params map[string]any) SocketResponse {
	if d.opQueue == nil {
		return SocketResponse{Success: false, Error: "OpQueue not initialized"}
	}

	setName, _ := params["set"].(string)
	filePath, _ := params["file"].(string)
	source, _ := params["source"].(string)
	deleteFile, _ := params["delete_file"].(bool)

	if setName == "" {
		return SocketResponse{Success: false, Error: "missing set parameter"}
	}
	if !validNFTBanSet(setName) {
		return SocketResponse{Success: false, Error: "invalid set: " + setName}
	}
	// L2e reject-guard: deny the legacy non-atomic replace_set on the atomic-owned
	// interval sets. These are the sole domain of the FULL-sync atomic writer.
	if intervalSetsOwnedByAtomicSync[setName] {
		return SocketResponse{Success: false, Error: "replace_set blocked for interval/protection set " + setName + ": owned by the atomic FULL sync path (setsync) — use sync, not replace_set"}
	}
	if filePath == "" {
		return SocketResponse{Success: false, Error: "missing file parameter"}
	}
	if source == "" {
		source = "unknown"
	}

	// Read elements from file with security checks
	result, err := opqueue.SecureReadElementsFile(filePath)
	if err != nil {
		return SocketResponse{Success: false, Error: "failed to read file: " + err.Error()}
	}

	// Queue the replace operation
	if err := d.opQueue.EnqueueReplace(setName, result.Elements, source); err != nil {
		return SocketResponse{Success: false, Error: "failed to queue replace: " + err.Error()}
	}

	// Optionally delete the file after reading
	if deleteFile {
		os.Remove(filePath)
	}

	return SocketResponse{
		Success: true,
		Data: map[string]any{
			"set":      setName,
			"source":   source,
			"elements": result.Count,
			"queued":   true,
		},
	}
}

// handleFlushSourceRequest removes all elements from a source
// Uses SourceIndex to find elements belonging to a source, then unbans them
// v1.18.1 FIX: Uses sourceIndex for ALL sources using shared blacklist_* sets
// to prevent coexistence bugs (feeds flush wiping geoban entries)
func (d *Daemon) handleFlushSourceRequest(params map[string]any) SocketResponse {
	if d.opQueue == nil || d.sourceIndex == nil {
		return SocketResponse{Success: false, Error: "OpQueue/SourceIndex not initialized"}
	}

	source, _ := params["source"].(string)
	if source == "" {
		return SocketResponse{Success: false, Error: "missing source parameter"}
	}

	// Get source configuration to determine target sets
	cfg, found := opqueue.GetSourceConfig(source)
	if !found {
		return SocketResponse{Success: false, Error: "unknown source: " + source}
	}

	// v1.18.1 FIX: Check if source uses shared blacklist sets
	// In unified blacklist architecture, feeds/geoban/manual all share blacklist_ipv4/ipv6
	// We must use sourceIndex-based removal to avoid wiping other sources' entries
	isSharedSet := cfg.IPv4Set == "blacklist_ipv4" || cfg.IPv6Set == "blacklist_ipv6"

	// Only use full flush for truly dedicated sets (not blacklist_*)
	if cfg.AllowBulk && !cfg.AllowBan && !isSharedSet {
		// Queue flush for dedicated IPv4 and IPv6 sets (e.g., feeds_ipv4, geoban_ipv4)
		if err := d.opQueue.EnqueueFlush(cfg.IPv4Set); err != nil {
			log.Printf("[FlushSource] Warning: failed to queue flush %s: %v", cfg.IPv4Set, err)
		}
		if err := d.opQueue.EnqueueFlush(cfg.IPv6Set); err != nil {
			log.Printf("[FlushSource] Warning: failed to queue flush %s: %v", cfg.IPv6Set, err)
		}

		return SocketResponse{
			Success: true,
			Data: map[string]any{
				"source": source,
				"sets":   []string{cfg.IPv4Set, cfg.IPv6Set},
				"action": "flush_set",
				"queued": true,
			},
		}
	}

	// For shared sets (blacklist_*), use source index to find and unban only this source's elements
	// This prevents feeds flush from wiping geoban/manual entries (coexistence bug fix)
	unbanned := 0
	for _, setName := range []string{cfg.IPv4Set, cfg.IPv6Set} {
		elements := d.sourceIndex.GetElementsBySource(setName, source)
		for _, elem := range elements {
			// Remove from source index
			d.sourceIndex.Remove(setName, elem, source)

			// Only unban if no other sources remain
			if d.sourceIndex.ShouldDelete(setName, elem) {
				if err := d.opQueue.EnqueueUnban(setName, elem, source); err != nil {
					log.Printf("[FlushSource] Warning: failed to queue unban %s: %v", elem, err)
					continue
				}
				unbanned++
			}
		}
	}

	return SocketResponse{
		Success: true,
		Data: map[string]any{
			"source":   source,
			"unbanned": unbanned,
			"action":   "source_unban",
			"queued":   true,
		},
	}
}

// handleQueueStatusRequest returns OpQueue statistics
func (d *Daemon) handleQueueStatusRequest() SocketResponse {
	if d.opQueue == nil {
		return SocketResponse{Success: false, Error: "OpQueue not initialized"}
	}

	stats := d.opQueue.Stats()

	return SocketResponse{
		Success: true,
		Data: map[string]any{
			"pending_count":            stats.PendingCount,
			"total_queued":             stats.TotalQueued,
			"total_applied":            stats.TotalApplied,
			"total_dropped":            stats.TotalDropped,
			"replace_partial_failures": stats.ReplacePartialFailures,
			"last_flush_time":          stats.LastFlushTime.Format(time.RFC3339),
			"queue_depth":              d.opQueue.QueueDepth(),
		},
	}
}

// replaceBanRanges replaces one interval blacklist set with the canonical durable union and the live
// timed elements (v1.236 F6), and returns how many of each it wrote. The union is prepared first,
// without a lock. The live read and the replace are one step for every network ban of the daemon
// (nftsync.LockBanRanges): a ban accepted before it is carried, a later one lands on the new content.
// changes are the bans and unbans since the durable lists were read.
//
// A live element with a timeout keeps its remaining lifetime (ruleset.TimedCarry, the reload
// content's rule), except one that covers a never-ban address or lies inside a durable CIDR (kept by
// that CIDR). If the live set cannot be read the replace is refused, so the timed bans are never wiped
// blind (partial reason <set>_timed_unreadable). keepPermanent (v1.242, a ban source is unreadable)
// adds the live permanent ranges to the union, never-ban addresses taken out.
func (d *Daemon) replaceBanRanges(nft *nftsync.NFTManager, kset *nftables.Set, family, set string, union []string, keepPermanent bool, changes *nftsync.BanRangeSync) (durable, carried int, reason string, err error) {
	if keepPermanent {
		live, err := ruleset.NftSetReader(family, set)
		if err != nil {
			return 0, 0, set + "_timed_unreadable", fmt.Errorf("live elements unreadable: %w", err)
		}
		kept, _, omitted := d.backend.SubtractExempt(ruleset.PermanentPrefixes(live))
		if len(omitted) > 0 {
			log.Printf("[SYNC] Warning: %s: %d live ranges not kept (never-ban split limit): %v", set, len(omitted), omitted)
		}
		union = append(union[:len(union):len(union)], kept...)
	}
	var elements []string
	if len(union) > 0 {
		if elements, _, err = nftsync.CanonicalCIDRElements(union); err != nil {
			return 0, 0, set + "_replace_failed", err
		}
	}
	covered := prefixSet(elements)

	defer nftsync.LockBanRanges()()
	release, err := nftsync.BeginWrite() // no reload or rebuild between the read and the replace either
	if err != nil {
		return 0, 0, set + "_replace_failed", err
	}
	defer release()
	if now, changed := changes.Apply(elements, family == "ip"); changed {
		elements, covered = now, prefixSet(now)
	}
	live, err := ruleset.NftSetReader(family, set)
	if err != nil {
		return 0, 0, set + "_timed_unreadable", fmt.Errorf("live elements unreadable: %w", err)
	}
	timed := d.carriedTimedBans(live, covered)
	if err := nft.ReplaceCIDRUnion(kset, append(elements[:len(elements):len(elements)], timed...)); err != nil {
		return 0, 0, set + "_replace_failed", err
	}
	return len(elements), len(timed), "", nil
}

// carriedTimedBans renders the live timed elements that a replace has to keep.
func (d *Daemon) carriedTimedBans(live []ruleset.Element, covered map[netip.Prefix]bool) []string {
	var carried []string
	for _, e := range live {
		if !e.HasTimeout {
			continue // permanent elements are re-derived from their sources (or kept by the caller)
		}
		if !strings.Contains(e.Key, "-") { // a kernel-merged range is carried as is
			if _, removed, omitted := d.backend.SubtractExempt([]string{e.Key}); removed > 0 || len(omitted) > 0 {
				continue
			}
			if insideDurable(e.Key, covered) {
				continue
			}
		}
		if v, ok := ruleset.TimedCarry(e, 2*time.Second); ok {
			carried = append(carried, v)
		}
	}
	return carried
}

func prefixSet(cidrs []string) map[netip.Prefix]bool {
	out := make(map[netip.Prefix]bool, len(cidrs))
	for _, c := range cidrs {
		if p, err := netip.ParsePrefix(c); err == nil {
			out[p.Masked()] = true
		}
	}
	return out
}

// insideDurable reports whether an address or prefix lies inside one of the durable CIDRs
// (looked up by its supernets, so the cost does not grow with the union).
func insideDurable(key string, covered map[netip.Prefix]bool) bool {
	p, err := netip.ParsePrefix(key)
	if err != nil {
		a, aerr := netip.ParseAddr(key)
		if aerr != nil {
			return false
		}
		p = netip.PrefixFrom(a, a.BitLen())
	}
	for bits := p.Bits(); bits >= 0; bits-- {
		if covered[netip.PrefixFrom(p.Addr(), bits).Masked()] {
			return true
		}
	}
	return false
}

// manualBannable filters the blacklist.d single IPs of one family before the manual hash set
// (v1.220.2 F1 class + exemption guards; v1.241 row 1305: then the internal-interface decision
// of Backend.Ban, so an exempt entry keeps its exemption log line). Nothing is written to
// the file: a skipped entry stays on disk. An UNKNOWN classification admits and is logged once.
func manualBannable(family string, ips []string,
	classReject func(string) (bool, string),
	exempt func(string) (bool, string),
	internal func(string) (bool, string, bool)) []string {
	out := make([]string, 0, len(ips))
	unknown, unknownWhy := 0, ""
	for _, ip := range ips {
		if reject, reason := classReject(ip); reject {
			log.Printf("[SYNC] SKIP blacklist.d %s %s -> manual set: non-bannable class (%s)", family, ip, reason)
			continue
		}
		if ok, reason := exempt(ip); ok {
			log.Printf("[SYNC] SKIP blacklist.d %s %s -> manual set: never-ban exempt (%s)", family, ip, reason)
			continue
		}
		if reject, reason, unk := internal(ip); reject {
			log.Printf("[SYNC] SKIP blacklist.d %s %s -> manual set: internal interface (%s)", family, ip, reason)
			continue
		} else if unk {
			unknown, unknownWhy = unknown+1, reason
		}
		out = append(out, ip)
	}
	if unknown > 0 {
		log.Printf("[SYNC] blacklist.d %s: internal-interface check UNKNOWN (%s): %d entries admitted", family, unknownWhy, unknown)
	}
	return out
}

// blacklistCIDRAdmitted filters the blacklist.d CIDR entries of one family before the unified
// replace with the internal-interface decision of Backend.Ban (v1.241 row 1305). Nothing is
// written to the file; an UNKNOWN classification admits and is logged once.
func blacklistCIDRAdmitted(family string, cidrs []string, internal func(string) (bool, string, bool)) []string {
	out := make([]string, 0, len(cidrs))
	unknown, unknownWhy := 0, ""
	for _, c := range cidrs {
		if reject, reason, unk := internal(c); reject {
			log.Printf("[SYNC] SKIP blacklist.d %s %s -> unified set: internal interface (%s)", family, c, reason)
			continue
		} else if unk {
			unknown, unknownWhy = unknown+1, reason
		}
		out = append(out, c)
	}
	if unknown > 0 {
		log.Printf("[SYNC] blacklist.d %s CIDR: internal-interface check UNKNOWN (%s): %d entries admitted", family, unknownWhy, unknown)
	}
	return out
}
