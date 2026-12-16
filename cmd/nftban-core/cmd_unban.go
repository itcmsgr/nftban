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
	Check(ip string) (*ipc.Response, error)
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
		return fmt.Errorf("daemon unavailable — cannot unban %s (only nftband removes bans): %v; start nftband (systemctl start nftband) and run nftban unban again", ip, err)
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
	// V119: CIDR-aware via IsIPInBlacklistFile — an IP inside a file CIDR
	// (e.g. "1.2.3.5" against stored "1.2.3.0/27") is recognised as banned;
	// per V116 §7 Test 6, single-IP-inside-CIDR file rewrite is NOT performed
	// (file is authoritative for what the operator wrote); kernel-side removal
	// is delegated to backend.Unban via the IPC handler below.
	fmt.Println("Step 2: Checking if IP is banned...")
	configDir := getUnbanConfigDir(cfg)
	blacklistIPv4, blacklistIPv6, err := blacklist.LoadAllBlacklistsTyped(configDir)
	if err != nil {
		return fmt.Errorf("failed to load blacklists: %w", err)
	}

	isBannedInFile := false
	if isIPv4 {
		isBannedInFile = blacklist.IsIPInBlacklistFile(normalizedIP, blacklistIPv4)
	} else {
		isBannedInFile = blacklist.IsIPInBlacklistFile(normalizedIP, blacklistIPv6)
	}

	// Also check nftables via IPC (handles orphan entries not in files)
	ipcClient := newUnbanIPC()
	isBannedInNFT := false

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
		resp, err := ipcClient.Check(normalizedIP)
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
				}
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
			return fmt.Errorf("daemon unavailable — %s is still banned (kernel set %s); only nftband removes bans: start nftband (systemctl start nftband) and run nftban unban %s again", normalizedIP, set, normalizedIP)
		case isBannedInFile:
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
	if !isBannedInFile && !isBannedInNFT && !isCIDR && !checkUnknown {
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
	if isBannedInFile {
		resp, err := ipcClient.UnpersistBan(normalizedIP)
		if err != nil {
			return unbanIPCError("failed to unpersist ban via IPC", normalizedIP, err)
		}
		if !resp.Success {
			return fmt.Errorf("failed to unpersist ban: %s", resp.Error)
		}
		// Extract files modified count from response
		if data, ok := resp.Data.(map[string]any); ok {
			if filesModified, ok := data["files_modified"].(float64); ok && filesModified > 0 {
				fmt.Printf("  ✅ Removed from %d blacklist file(s)\n", int(filesModified))
			}
		}
	} else {
		fmt.Printf("  ⚠️  IP not in blacklist files (orphan in nftables)\n")
	}
	fmt.Println()

	// Remove from nftables via IPC (daemon is the single nft writer)
	fmt.Println("Step 4: Removing from nftables via IPC...")

	resp, err := ipcClient.Unban(normalizedIP)
	if err != nil {
		return unbanIPCError("failed to unban via IPC", normalizedIP, err)
	}
	// v1.236 F7: "removed" only when the daemon deleted an element. A success answer with
	// status not_banned was printed as "Removed", and a failed delete still ended in
	// "UNBANNED".
	removedNFT := false
	switch {
	case !resp.Success && strings.Contains(resp.Error, "not found"):
		fmt.Printf("  ⚠️  IP %s was not in nftables set\n", normalizedIP)
	case !resp.Success:
		return fmt.Errorf("could not delete %s from nftables: %s", normalizedIP, resp.Error)
	default:
		status := ""
		if data, ok := resp.Data.(map[string]any); ok {
			status, _ = data["status"].(string)
		}
		if status == "not_banned" {
			fmt.Printf("  ⚠️  %s was not in nftables set\n", normalizedIP)
		} else {
			removedNFT = true
			fmt.Printf("  ✅ Removed %s from nftables\n", normalizedIP)
		}
	}
	fmt.Println()
	if !removedNFT && !isBannedInFile {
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

	// Success!
	fmt.Println(strings.Repeat("=", 70))
	fmt.Printf("✅ IP %s has been UNBANNED!\n", normalizedIP)
	fmt.Println()
	fmt.Println("The IP is no longer blocked by the firewall.")
	fmt.Println()

	return nil
}
