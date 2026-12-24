// NFTBan - daemon-side anti-lockout guards for raw IPC set writes
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="nftband_ipc_guards"
// meta:type="core"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-16"
// meta:description="v1.241 row 1006 stage (b): the daemon is the authority for the anti-lockout rules that lived only in the bash CLI, so a direct IPC caller (the NFTBan user since row 1006, or any caller) gets the same refusal. SSH floor: never remove a live SSH port from tcp_ports_in / ssh_ports (delete_element, delete_port_element) and never flush those sets (cmd_port.sh _nftban_port_live_ssh_reason; live = detect.LiveSSHPortsReport (sshd listeners + sshd config + listeners of unknown owner) + ports.d/00-ssh.conf; the state file and conf.local are excluded so maintenance can still remove the old port after an SSH port change). Whitelist catch-all: never add a /0 to whitelist_ipv4/6 (cmd_whitelist.sh management /0 refusal). The bash checks stay as early messages."
// meta:inventory.files="/etc/nftban/ports.d/00-ssh.conf,/etc/ssh/sshd_config,/var/lib/nftban/state/ssh_port_active.state,/etc/nftban/nftban.conf.local"
// meta:inventory.binaries="ss"
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/nftban/ports.d/00-ssh.conf"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================

package main

import (
	"bufio"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/itcmsgr/nftban/internal/installer/detect"
	"github.com/itcmsgr/nftban/internal/installer/executor"
)

// sshFloorSets are the port sets whose SSH elements keep the operator's access.
var sshFloorSets = map[string]bool{"tcp_ports_in": true, "ssh_ports": true}

// sshFloorPorts returns every port that must never leave the SSH floor sets: the ports sshd
// listens on or is configured for (detect.LiveSSHPorts) plus the ports in ports.d/00-ssh.conf.
// The install state file and conf.local are left out on purpose: after an SSH port change they
// still name the old port while maintenance.sh removes it (maintenance.sh:380-390). Replaceable
// in tests.
// v1.242: a listening port whose owner cannot be determined is in the floor too, and readable is
// false when the listeners cannot be read at all: a missing answer is not "no SSH port".
var sshFloorPorts = func() (out map[int]string, readable bool) {
	out = map[int]string{}
	live, unknown, readable := detect.LiveSSHPortsReport(&executor.RealExecutor{})
	for _, p := range unknown {
		out[p] = "a program listens on it and NFTBan cannot tell whether it is sshd"
	}
	for _, p := range live {
		out[p] = "sshd listens on it or is configured for it"
	}
	_, configDir, _, _ := getDaemonPaths()
	if f, err := os.Open(filepath.Join(filepath.Clean(configDir), "ports.d", "00-ssh.conf")); err == nil { // #nosec G304 -- fixed name under the config dir
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			line := strings.TrimSpace(sc.Text())
			if i := strings.IndexByte(line, '/'); i > 0 {
				if p, err := strconv.Atoi(line[:i]); err == nil && p > 0 && p < 65536 {
					if _, ok := out[p]; !ok {
						out[p] = "it is the configured SSH port (ports.d/00-ssh.conf)"
					}
				}
			}
		}
		_ = f.Close()
	}
	return out, readable
}

// portElementRange parses a port set element ("22" or "20-30").
func portElementRange(element string) (lo, hi int, ok bool) {
	a, b, isRange := strings.Cut(strings.TrimSpace(element), "-")
	lo, err := strconv.Atoi(strings.TrimSpace(a))
	if err != nil {
		return 0, 0, false
	}
	hi = lo
	if isRange {
		if hi, err = strconv.Atoi(strings.TrimSpace(b)); err != nil {
			return 0, 0, false
		}
	}
	return lo, hi, lo > 0 && hi >= lo && hi < 65536
}

// sshFloorRefusal returns a refusal message when removing ports lo..hi would remove an SSH port.
func sshFloorRefusal(lo, hi int) string {
	floor, readable := sshFloorPorts()
	for p, why := range floor {
		if p >= lo && p <= hi {
			return fmt.Sprintf("refused: port %d is an SSH port (%s); removing it would cut SSH access. Stop sshd listening on it and remove it from ports.d/00-ssh.conf first", p, why)
		}
	}
	if !readable {
		return "refused: the listening ports could not be read, so NFTBan cannot tell whether SSH uses this port; nothing was removed. Check: ss -tln"
	}
	return ""
}

// guardDeleteElement applies the SSH floor to a raw delete_element.
func guardDeleteElement(set, element string) string {
	if !sshFloorSets[set] {
		return ""
	}
	lo, hi, ok := portElementRange(element)
	if !ok {
		return "" // not a port element: the backend rejects it
	}
	return sshFloorRefusal(lo, hi)
}

// guardFlushSet refuses flushing a set that holds the SSH floor.
func guardFlushSet(set string) string {
	if sshFloorSets[set] {
		return "refused: flushing " + set + " would remove the SSH port and cut SSH access; port sets are re-rendered by: nftban firewall rebuild"
	}
	return ""
}

// guardDeletePortElements applies the SSH floor to delete_port_element (only the inbound TCP set
// carries SSH).
func guardDeletePortElements(setNames []string, ports []int) string {
	for _, s := range setNames {
		if !sshFloorSets[s] {
			continue
		}
		for _, p := range ports {
			if msg := sshFloorRefusal(p, p); msg != "" {
				return msg
			}
		}
	}
	return ""
}

// guardAddElement refuses a whole-internet (/0) entry in a whitelist set: it would exempt every
// source from every ban.
func guardAddElement(set, element string) string {
	if set != "whitelist_ipv4" && set != "whitelist_ipv6" {
		return ""
	}
	e := strings.TrimSpace(element)
	whole := false
	if pfx, err := netip.ParsePrefix(e); err == nil && pfx.Bits() == 0 {
		whole = true
	} else if a, b, ok := strings.Cut(e, "-"); ok { // interval form "first-last"
		lo, err1 := netip.ParseAddr(strings.TrimSpace(a))
		hi, err2 := netip.ParseAddr(strings.TrimSpace(b))
		maxV4 := netip.AddrFrom4([4]byte{255, 255, 255, 255})
		maxV6 := netip.AddrFrom16([16]byte{255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255})
		if err1 == nil && err2 == nil && lo.IsUnspecified() && (hi == maxV4 || hi == maxV6) {
			whole = true
		}
	}
	if whole {
		return "refused: " + element + " is a /0 (whole-internet) whitelist entry; it would exempt every source from every ban"
	}
	return ""
}
