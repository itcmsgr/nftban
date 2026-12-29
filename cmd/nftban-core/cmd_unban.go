// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Copyright (c) 2024-2026 Antonios Voulvoulis
//
// meta:name="cmd_unban"
// meta:type="go"
// meta:package="main"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2025-01-01"
// meta:description="Unban IP subcommand for removing bans"
// meta:input="IP address, config"
// meta:output="nftables unban operation, logging"
// meta:depends="go,nftables"
//
// meta:inventory.files=""
// meta:inventory.binaries="nft"
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/nftban/nftban.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="cap_net_admin"

package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/blacklist"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/netutil"
	"github.com/itcmsgr/nftban/internal/nftbanconf"
	"github.com/itcmsgr/nftban/pkg/ipc"
	"github.com/itcmsgr/nftban/pkg/version"
)

// getUnbanConfigDir returns the config directory from passed config
func getUnbanConfigDir(cfg *nftbanconf.Config) string {
	return cfg.ConfigDir
}

// unbanIPC is the daemon surface cmdUnban uses (a seam for tests).
type unbanIPC interface {
	CheckCoverage(ip string) (*ipc.Response, error)
	UnpersistBan(ip string) (*ipc.Response, error)
	Unban(ip string) (*ipc.Response, error)
}

var (
	newUnbanIPC         = func() unbanIPC { return ipc.NewClient() }
	unbanPrivilegeCheck = checkPrivilege
	// unbanKernelHolds answers "is the address an element of a ban set?" from the kernel
	// itself, for when nftband does not answer. (set, true, nil) = held; ("", false, nil) =
	// every ban set was read and the address is absent; err = the kernel could not be read.
	unbanKernelHolds             = kernelBanSetHolds
	unbanExec        unbanRunner = &executor.RealExecutor{}
)

// unbanIPCError names the real cause of a failed IPC call (v1.241 row 1299): "daemon
// unavailable" only when the request never reached nftband; any other failure is the error itself.
func unbanIPCError(what, ip string, err error) error {
	if errors.Is(err, ipc.ErrNotDelivered) {
		return fmt.Errorf("daemon unavailable — cannot unban %s (only nftband removes bans): %v; start nftband (%s) and run nftban unban again", ip, err, daemonStartHint(defaultConfigDir))
	}
	return fmt.Errorf("%s: %w", what, err)
}

// unbanRunner is the one exec method kernelBanSetHolds needs (a seam for tests).
type unbanRunner interface {
	RunTimeout(timeout time.Duration, name string, args ...string) executor.Result
}

// kernelBanSetHolds looks the address up in the ban sets with `nft get element` (the same
// rule `nftban search` uses since v1.240: ENOENT = absent, any other failure = unknown).
func kernelBanSetHolds(ip string, isIPv4 bool) (string, bool, error) {
	family, sfx := "ip", "ipv4"
	if !isIPv4 {
		family, sfx = "ip6", "ipv6"
	}
	for _, set := range []string{"blacklist_manual_" + sfx, "blacklist_" + sfx} {
		// The shared exec primitive (no new subprocess site): ip validated by netutil, set
		// names are constants.
		res := unbanExec.RunTimeout(10*time.Second, "nft", "get", "element", family, "nftban", set, "{ "+ip+" }")
		if res.ExitCode == 0 && !res.TimedOut {
			return set, true, nil
		}
		msg := strings.TrimSpace(res.Stderr)
		if res.TimedOut {
			msg = "timed out after 10 s"
		} else if strings.Contains(msg, "No such file or directory") || strings.Contains(msg, "flags interval") {
			continue // absent from this set
		}
		if msg == "" {
			msg = fmt.Sprintf("nft exit %d", res.ExitCode)
		}
		if i := strings.IndexByte(msg, '\n'); i > 0 {
			msg = msg[:i]
		}
		return "", false, fmt.Errorf("could not read kernel set %s nftban %s: %s", family, set, msg)
	}
	return "", false, nil
}

// unbanCoverage is what the kernel and the stored files say about the ranges around one address.
type unbanCoverage struct {
	fileRanges []string // CIDR entries in blacklist.d that contain the address
	kernel     []string // "first-last (set)" from the ban sets
	campaign   []string // the same from the HTTP campaign set
	inFeeds    bool     // the downloaded feed files list the address or a range around it
	unknown    string   // why the kernel ranges are not known ("" = read)

	stored map[string]blacklist.BlacklistEntry // the blacklist files, to recognise merged neighbours
}

func (c unbanCoverage) any() bool {
	return len(c.fileRanges) > 0 || len(c.kernel) > 0 || len(c.campaign) > 0 || c.inFeeds
}

// readCoverage takes the ranges out of a `check` reply. A reply without them (a daemon older than
// v1.241) is unknown, never "not covered".
func (c *unbanCoverage) readCoverage(data map[string]any) {
	c.kernel, c.campaign, c.unknown = nil, nil, ""
	if msg, _ := data["coverage_error"].(string); msg != "" {
		c.unknown = msg
		return
	}
	list, ok := data["covered_by"].([]any)
	if !ok {
		c.unknown = "nftband did not report banned ranges"
		return
	}
	for _, item := range list {
		m, _ := item.(map[string]any)
		set, _ := m["set"].(string)
		rng, _ := m["range"].(string)
		first, last, _ := strings.Cut(rng, "-")
		switch {
		case strings.HasPrefix(set, "campaign_"):
			c.campaign = append(c.campaign, rng)
		case len(c.fileRanges) == 0 && blacklist.RangeIsStoredEntries(first, last, c.stored):
			// neighbouring single bans that the kernel merged: no ban on a range
		default:
			c.kernel = append(c.kernel, rng+" ("+set+")")
		}
	}
}

// print names every ban that still covers ip and what the operator can do about each.
func (c unbanCoverage) print(ip string) {
	for _, r := range c.fileRanges {
		fmt.Printf("   - range %s in the blacklist files\n", r)
		fmt.Printf("     Lift it for every address in the range:  nftban unban %s\n", r)
	}
	if c.inFeeds {
		fmt.Println("   - a threat feed lists it; the next feed update loads it again")
	}
	if len(c.fileRanges) == 0 && !c.inFeeds {
		for _, r := range c.kernel {
			fmt.Printf("   - kernel range %s; no matching entry in the blacklist and feed files that this user can read (country bans are one possible source)\n", r)
		}
	}
	for _, r := range c.campaign {
		fmt.Printf("   - HTTP campaign range %s (web ports only, it expires by itself)\n", r)
	}
	fmt.Println()
	fmt.Println("To let only this address in and keep the other bans, from a root shell:")
	fmt.Printf("   nftban whitelist add --static %s\n", ip)
	fmt.Println()
}

// unbanInFeeds is the feed lookup `nftban-core check` uses (a seam for tests).
var unbanInFeeds = func(ip string, isIPv4 bool, cfg *nftbanconf.Config) bool {
	single, inRange, _ := checkIPInFeeds(ip, isIPv4, cfg.DataDir+"/feeds")
	return single || inRange
}

// unreadableBlacklistFile returns the first blacklist file this user cannot open, or "". The loader
// only warns about such a file, so "no entry found" is not known then.
func unreadableBlacklistFile(configDir string) string {
	files, _ := filepath.Glob(filepath.Join(configDir, "blacklist.d", "*.conf"))
	for _, name := range files {
		f, err := os.Open(filepath.Clean(name))
		if err != nil {
			return name
		}
		_ = f.Close()
	}
	return ""
}

// unpersistStored asks nftband to remove the ban on ip when it is stored: it returns how many files
// changed and nftband's answer for the kernel entry, which it removes in the same request. nil: the
// kernel entry was not touched (nothing stored, or an nftband that does only the files).
func unpersistStored(c unbanIPC, ip string) (int, *ipc.Response, error) {
	resp, err := c.UnpersistBan(ip)
	if err != nil {
		return 0, nil, unbanIPCError("failed to unpersist ban via IPC", ip, err)
	}
	if !resp.Success {
		return 0, nil, fmt.Errorf("could not unban %s: %s", ip, resp.Error)
	}
	data, _ := resp.Data.(map[string]any)
	n, _ := data["files_modified"].(float64)
	if kernel, ok := data["unban"].(map[string]any); ok {
		return int(n), &ipc.Response{Success: true, Data: kernel}, nil
	}
	return int(n), nil, nil
}

func cmdUnban(ipStr string, cfg *nftbanconf.Config) error {
	// Check for privilege (root OR CAP_NET_ADMIN capability)
	if err := unbanPrivilegeCheck(); err != nil {
		return err
	}

	fmt.Printf("%s: %s\n", version.BannerWithEmoji("🛡️", "Unban IP"), ipStr)
	fmt.Println(strings.Repeat("=", 70))
	fmt.Println()

	// Validate IP
	fmt.Println("Step 1: Validating IP address...")
	normalizedIP, isIPv4, err := netutil.ValidateAndNormalizeIP(ipStr)
	if err != nil {
		return fmt.Errorf("invalid IP: %w", err)
	}
	ipType := "IPv6"
	if isIPv4 {
		ipType = "IPv4"
	}
	fmt.Printf("  ✅ Valid %s address: %s\n", ipType, normalizedIP)
	fmt.Println()

	// Check if currently banned (in files OR in nftables)
	// v1.241: a ban on the address itself and a ban on a range around it are told apart. Up to
	// v1.240 an address inside a stored CIDR was reported "UNBANNED ... no longer blocked" while
	// the range kept blocking it. The range is never rewritten here (V116 §7 Test 6: the file is
	// authoritative for what the operator wrote).
	fmt.Println("Step 2: Checking if IP is banned...")
	configDir := getUnbanConfigDir(cfg)
	blacklistIPv4, blacklistIPv6, err := blacklist.LoadAllBlacklistsTyped(configDir)
	if err != nil {
		return fmt.Errorf("failed to load blacklists: %w", err)
	}

	stored := blacklistIPv6
	if isIPv4 {
		stored = blacklistIPv4
	}
	cover := unbanCoverage{stored: stored}
	isBannedInFile, fileRanges := blacklist.BansFor(normalizedIP, stored)
	cover.fileRanges = fileRanges
	unread := unreadableBlacklistFile(configDir)

	// Also check nftables via IPC (handles orphan entries not in files)
	ipcClient := newUnbanIPC()
	isBannedInNFT := false
	nftSet := ""

	// v1.240 (lab phase E2, srv4 CLI review): with nftband stopped a failed Check was read as
	// "not banned": rc 0 "Nothing to do" while the element stayed in the kernel. A daemon
	// that does not answer is now never a verdict: the kernel sets are read directly, and
	// "not banned" is said only when that read succeeded and found nothing.
	//
	// v1.241 row 1299: `check` answers for ONE address and refuses a CIDR ("invalid IP"); that
	// refusal was reported as "daemon unavailable" and no CIDR could be unbanned. A CIDR does
	// not go through check: the unban itself decides (Steps 3-4, where a daemon that does not
	// answer is still reported as unavailable). A daemon that ANSWERS the check with an error is
	// running: its error is shown as such and the unban decides too (never "unavailable").
	isCIDR := strings.Contains(normalizedIP, "/")
	daemonErr, checkUnknown := "", false
	if !isCIDR {
		resp, err := ipcClient.CheckCoverage(normalizedIP)
		switch {
		case err != nil:
			daemonErr = err.Error()
		case !resp.Success:
			checkUnknown = true
			why := resp.Error
			if why == "" {
				why = "check failed"
			}
			fmt.Printf("  ⚠️  nftband answered the check with an error: %s (the unban below decides)\n", why)
		default:
			if data, ok := resp.Data.(map[string]any); ok {
				if banned, ok := data["banned"].(bool); ok && banned {
					isBannedInNFT = true
					nftSet, _ = data["set"].(string)
				}
				cover.readCoverage(data)
			}
			// The first address of a range is also the key of the range element: with no entry of
			// its own it is covered, not banned directly.
			if isBannedInNFT && !isBannedInFile && len(cover.kernel) > 0 && !strings.HasPrefix(nftSet, "blacklist_manual_") {
				isBannedInNFT = false
			}
		}
	}
	if daemonErr != "" {
		fmt.Printf("  ⚠️  nftband did not answer the check: %s\n", daemonErr)
		set, held, kerr := unbanKernelHolds(normalizedIP, isIPv4)
		switch {
		case kerr != nil:
			return fmt.Errorf("daemon unavailable — cannot verify or unban %s: nftband: %s; kernel: %v", normalizedIP, daemonErr, kerr)
		case held:
			fmt.Printf("  ❌ %s IS in kernel set %s (read from the kernel)\n", normalizedIP, set)
			return fmt.Errorf("daemon unavailable — %s is still banned (kernel set %s); only nftband removes bans: start nftband (%s) and run nftban unban %s again", normalizedIP, set, daemonStartHint(defaultConfigDir), normalizedIP)
		case isBannedInFile || len(cover.fileRanges) > 0:
			return fmt.Errorf("daemon unavailable — cannot remove %s from the blacklist files (only nftband writes them): %s; start nftband and run nftban unban again", normalizedIP, daemonErr)
		default:
			fmt.Printf("  ✅ %s is in no ban set (read from the kernel; nftband did not answer)\n", normalizedIP)
			fmt.Println()
			fmt.Println("Nothing to do - IP is not banned.")
			return nil
		}
	}

	// v1.236 F7: the daemon's check answers for a single address only, so a CIDR that exists
	// only in the kernel (a timed LoginMon / detector ban) always read as "not banned" and
	// was never removed. For a CIDR the unban itself decides (Step 4).
	// v1.241: nftband rewrites a blacklist file as root:root, so an operator (nftban group) may not
	// be able to read it. The entry was then taken for "not in the files": the kernel element was
	// removed, the stored ban stayed and came back at the next rebuild. nftband owns the files and
	// removes the entry if there is one, so it is asked instead of assumed.
	unpersisted := false
	var resp *ipc.Response // nftband's answer for the kernel entry
	if unread != "" && !isBannedInFile {
		n, kernel, err := unpersistStored(ipcClient, normalizedIP)
		if err != nil {
			return err
		}
		isBannedInFile, unpersisted, resp = n > 0, true, kernel
	}

	if !isCIDR && (len(cover.kernel) > 0 || strings.HasPrefix(nftSet, "blacklist_ipv")) {
		cover.inFeeds = unbanInFeeds(normalizedIP, isIPv4, cfg)
	}
	if !isBannedInFile && !isBannedInNFT && !isCIDR && !checkUnknown {
		if cover.any() {
			// Nothing to remove for this address alone. The unban is not sent: it would only cut
			// a temporary hole in the kernel range until the next sync.
			fmt.Printf("  ⚠️  %s has no ban of its own, but another ban covers it\n", normalizedIP)
			fmt.Println()
			fmt.Println(strings.Repeat("=", 70))
			fmt.Printf("⚠️  Nothing was removed: %s is still covered by:\n", normalizedIP)
			cover.print(normalizedIP)
			return nil
		}
		if cover.unknown != "" {
			fmt.Printf("  ⚠️  IP %s has no ban of its own\n", normalizedIP)
			fmt.Println()
			fmt.Printf("⚠️  Nothing was removed. Could not verify whether a banned range covers it: %s\n", cover.unknown)
			return nil
		}
		fmt.Printf("  ⚠️  IP %s is not currently banned\n", normalizedIP)
		fmt.Println()
		fmt.Println("Nothing to do - IP is already not banned.")
		return nil
	}

	if isBannedInFile {
		fmt.Printf("  ✅ IP is in blacklist files\n")
	}
	if isBannedInNFT {
		fmt.Printf("  ✅ IP is in nftables set\n")
	}
	fmt.Println()

	// Remove from blacklist files via IPC (daemon owns all writes)
	fmt.Println("Step 3: Removing from blacklist via IPC...")
	switch {
	case unpersisted && isBannedInFile:
		fmt.Println("  ✅ Removed from the blacklist files by nftband")
	case unpersisted:
		fmt.Println("  ⚠️  nftband found no stored entry for it")
	case isBannedInFile:
		n, kernel, err := unpersistStored(ipcClient, normalizedIP)
		if err != nil {
			return err
		}
		resp = kernel
		// The entry was read above, nftband removed none (for example a hand-edited line in another
		// form). The ban would return at the next boot, so nothing is called unbanned.
		if n == 0 {
			return fmt.Errorf("%s is still banned: its entry is still in %s and nftband did not remove it; remove that line by hand, then run nftban unban %s again", normalizedIP, filepath.Join(configDir, "blacklist.d"), normalizedIP)
		}
		fmt.Printf("  ✅ Removed from %d blacklist file(s)\n", n)
	default:
		fmt.Printf("  ⚠️  IP not in blacklist files (orphan in nftables)\n")
	}
	fmt.Println()

	// Remove from nftables via IPC (daemon is the single nft writer)
	fmt.Println("Step 4: Removing from nftables via IPC...")

	// A failure from here on says which half is left: the stored entry may be gone already.
	remains := ""
	if isBannedInFile {
		remains = " (its stored entry was removed, the kernel entry may remain)"
	}
	if resp == nil {
		if resp, err = ipcClient.Unban(normalizedIP); err != nil {
			return unbanIPCError("failed to unban via IPC"+remains, normalizedIP, err)
		}
	}
	// v1.236 F7: "removed" only when the daemon deleted an element. A success answer with
	// status not_banned was printed as "Removed", and a failed delete still ended in
	// "UNBANNED".
	removedNFT := false
	var still []string // a CIDR: the parts that other bans keep blocked, and how many there are
	stillCount := 0
	switch {
	case !resp.Success && strings.Contains(resp.Error, "not found"):
		fmt.Printf("  ⚠️  IP %s was not in nftables set\n", normalizedIP)
	case !resp.Success:
		return fmt.Errorf("could not delete %s from nftables%s: %s", normalizedIP, remains, resp.Error)
	default:
		status := ""
		if data, ok := resp.Data.(map[string]any); ok {
			status, _ = data["status"].(string)
			list, _ := data["still_covered"].([]any)
			for _, r := range list {
				still = append(still, fmt.Sprint(r))
			}
			n, _ := data["still_covered_count"].(float64)
			stillCount = max(int(n), len(still))
		}
		if status == "not_banned" && stillCount > 0 {
			fmt.Printf("  ⚠️  Nothing to delete from nftables: other bans need all that is blocked in %s\n", normalizedIP)
		} else if status == "not_banned" {
			fmt.Printf("  ⚠️  %s was not in nftables set\n", normalizedIP)
		} else {
			removedNFT = true
			fmt.Printf("  ✅ Removed %s from nftables\n", normalizedIP)
		}
	}
	fmt.Println()
	if !removedNFT && !isBannedInFile && !cover.any() && stillCount == 0 {
		fmt.Printf("Nothing to do - %s is not banned.\n", normalizedIP)
		return nil
	}

	// v1.239.2: the bans.log UNBANNED record is written by nftband only (one line per real
	// removal from the kernel, in the Step 4 handler). This command wrote a second line for the
	// same unban (BUG-BANLOG-MANUAL-UNBAN-LOGGED-TWICE-DAEMON-UTC-CLI-LOCAL).
	if removedNFT {
		fmt.Println("Step 5: Unban recorded in bans.log by nftband")
	} else {
		fmt.Println("Step 5: Nothing was removed from nftables, so no UNBANNED record is written")
	}
	fmt.Println()

	fmt.Println(strings.Repeat("=", 70))
	if isCIDR && stillCount > 0 {
		what := "was removed"
		if !removedNFT && !isBannedInFile {
			what = "was not found"
		}
		fmt.Printf("⚠️  The ban on %s %s, but other bans (stored, feed or country) still cover:\n", normalizedIP, what)
		for _, r := range still[:min(len(still), 5)] {
			fmt.Printf("   - %s\n", r)
		}
		if stillCount > 5 {
			fmt.Printf("   - and %d more\n", stillCount-5)
		}
		fmt.Println()
		fmt.Println("See what bans an address:  nftban search <ip>")
		fmt.Println()
		return nil
	}
	if isCIDR {
		fmt.Printf("✅ The ban on %s was removed\n", normalizedIP)
		fmt.Println()
		fmt.Println("Other bans inside or around this range were not checked: nftban search <ip>")
		fmt.Println()
		return nil
	}

	// v1.241: read the ban sets again before anything is called free. The ranges found before the
	// removal count too. The entry of this address is gone, so it no longer explains a kernel range.
	before, stillBanned := cover, false
	delete(stored, normalizedIP)
	resp, err = ipcClient.CheckCoverage(normalizedIP)
	switch {
	case err != nil:
		cover.unknown = err.Error()
	case !resp.Success:
		cover.unknown = "nftband: " + resp.Error
	default:
		if data, ok := resp.Data.(map[string]any); ok {
			stillBanned, _ = data["banned"].(bool)
			cover.readCoverage(data)
			if len(cover.kernel) > 0 && !cover.inFeeds {
				cover.inFeeds = unbanInFeeds(normalizedIP, isIPv4, cfg)
			}
		} else {
			cover.unknown = "nftband sent no result"
		}
	}
	// No answer from nftband about the address itself: the kernel is read directly, as in Step 2.
	if err != nil || !resp.Success || resp.Data == nil {
		_, held, kerr := unbanKernelHolds(normalizedIP, isIPv4)
		if kerr != nil {
			return fmt.Errorf("could not verify that the ban on %s is gone from the kernel (%s; %v): run nftban search %s", normalizedIP, cover.unknown, kerr, normalizedIP)
		}
		stillBanned = held
	}
	if len(cover.kernel) == 0 && len(before.kernel) > 0 {
		if unread == "" {
			cover.kernel = before.kernel
		} else if cover.unknown == "" {
			// Merged single bans or a banned range: only the files tell, and this user cannot read them.
			cover.unknown = "it was inside the kernel range " + strings.Join(before.kernel, ", ") + " and this user cannot read " + unread
		}
	}
	removed := "was removed"
	if !removedNFT && !isBannedInFile {
		removed = "was not found"
	}
	switch {
	case cover.any():
		fmt.Printf("⚠️  The ban on %s itself %s, but it is still covered by:\n", normalizedIP, removed)
		cover.print(normalizedIP)
	case stillBanned:
		fmt.Printf("⚠️  The ban on %s %s, but the address is in a ban set again\n", normalizedIP, removed)
		fmt.Println()
		fmt.Printf("See what bans it:  nftban search %s\n", normalizedIP)
		fmt.Println()
		return fmt.Errorf("%s is still in a kernel ban set", normalizedIP)
	case cover.unknown != "":
		fmt.Printf("⚠️  The ban on %s %s. Could not verify whether another ban still covers it: %s\n", normalizedIP, removed, cover.unknown)
		fmt.Println()
	default:
		fmt.Printf("✅ IP %s has been UNBANNED!\n", normalizedIP)
		fmt.Println()
		fmt.Println("The ban sets were read again: no ban on this address or on a range around it.")
		fmt.Println()
	}

	return nil
}
