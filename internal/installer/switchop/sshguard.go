// =============================================================================
// NFTBan v1.73 - Installer SSH Port Live Set Guard
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-switchop-sshguard"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-04"
// meta:description="Ensure SSH port is in live nft sets before rebuild"
// meta:inventory.files="internal/installer/switchop/sshguard.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package switchop

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/nftlock"
)

// emergencyTable is the name of the last-resort SSH safety table.
const emergencyTable = "nftban_install_emergency"

// InjectEmergencySSH creates a minimal inet table that accepts the SSH port.
// This table acts as a last-resort safety net during install transitions.
// It MUST be removed only after nftban rules are proven in the kernel.
// Idempotent: deletes any existing emergency table before creating.
//
// Priority -1: evaluated before nftban chains (priority 0).
// Policy accept: fail-open — safety net, not security boundary.
func InjectEmergencySSH(exec executor.Executor, sshPort int, log *logging.Logger) error {
	// Clean up any pre-existing emergency table (idempotent)
	if exec.NftTableExists("inet", emergencyTable) {
		_ = exec.NftDeleteTable("inet", emergencyTable)
	}

	nftRules := fmt.Sprintf(`table inet %s {
    chain input {
        type filter hook input priority -1; policy accept;
        tcp dport %d accept
    }
}`, emergencyTable, sshPort)

	// v1.241 (D21, same class as #1758): the rules go to nft on stdin from memory. They
	// were written to the fixed name /tmp/.nftban-emergency-ssh.nft and loaded by name as
	// root; in world-writable /tmp any local user could pre-create that name (a directory
	// made the write fail, so the safety net could not be installed).
	if err := exec.NftLoad(nftRules + "\n"); err != nil {
		return fmt.Errorf("inject emergency SSH table: %w", err)
	}

	log.Info("injected emergency SSH table (port %d, priority -1)", sshPort)
	return nil
}

// RemoveEmergencySSH removes the emergency SSH table.
// Call only after nftban rules are proven in the kernel with SSH port present.
// No-op if table doesn't exist.
func RemoveEmergencySSH(exec executor.Executor, log *logging.Logger) {
	if !exec.NftTableExists("inet", emergencyTable) {
		return
	}
	if err := exec.NftDeleteTable("inet", emergencyTable); err != nil {
		log.Warn("remove emergency SSH table: %v", err)
	} else {
		log.Info("removed emergency SSH table (nftban rules proven)")
	}
}

// NftWriteBoundary takes the nftables write boundary EXCLUSIVE for the installer's own writes into
// the nftban tables (a variable so tests can simulate busy / free). v1.242: also used by the
// uninstall and the restore of the previous firewall (cmd/nftban-installer).
var NftWriteBoundary = func() (func(), error) {
	return nftlock.NewBoundary(30 * time.Second).BeginExclusive()
}

// AssertSSHInLiveSet verifies that every SSH port exists in the live nft tcp_ports_in
// sets for both ip and ip6. If one is missing, adds it. v1.242: the kernel is asked for exactly this
// port (executor.PortInSet); before, 2222 in the list counted as 22, and only one port was looked at.
// Call after EnableNftables (nftban tables must exist) and before/after rebuild.
//
// v1.238 (owner 2026-11-24, audit KERNEL_WRITER_AUDIT_d016f838 V2): the add is a write into the
// nftban table, made while nftband or a timer-driven writer may run (it is called before
// QuiesceReplacedDaemon on upgrade, cmd/nftban-installer/phases.go), so it now holds the write
// boundary EXCLUSIVE (bounded). If the boundary stays busy nothing is added and the emergency SSH
// table stays: HandOffEmergencySSH removes that table only after SSHHandoffProven, which requires
// the port in tcp_ports_in — SSH recovery access is never reduced.
func AssertSSHInLiveSet(exec executor.Executor, sshPorts []int, log *logging.Logger) {
	type gap struct {
		family string
		port   int
	}
	var missing []gap
	var names []string
	for _, family := range []string{"ip", "ip6"} {
		if !exec.NftTableExists(family, "nftban") {
			continue
		}
		for _, port := range sshPorts {
			if port <= 0 || port > 65535 {
				continue
			}
			present, err := executor.PortInSet(exec, family, "tcp_ports_in", port)
			if err != nil {
				log.Debug("cannot list %s nftban tcp_ports_in: %v", family, err)
				break
			}
			if present {
				log.Debug("SSH port %d already in %s nftban tcp_ports_in", port, family)
				continue
			}
			missing = append(missing, gap{family, port})
			names = append(names, fmt.Sprintf("%s %d", family, port))
		}
	}
	if len(missing) == 0 {
		return
	}

	release, err := NftWriteBoundary()
	if err != nil {
		log.Warn("SSH port NOT added to nftban tcp_ports_in (%s): %v; an emergency SSH table stays until the handoff is proven",
			strings.Join(names, ", "), err)
		return
	}
	defer release()
	for _, m := range missing {
		if err := exec.NftAddElement(m.family, "nftban", "tcp_ports_in", strconv.Itoa(m.port)); err != nil {
			log.Warn("add SSH port %d to %s nftban tcp_ports_in: %v", m.port, m.family, err)
		} else {
			log.Info("added SSH port %d to %s nftban tcp_ports_in (was missing)", m.port, m.family)
		}
	}
}

// sshAcceptRulePrefix is the leading text of the rendered service-accept rule in the
// nftban input chain, as `nft list chain` prints it on a v1.233.x host:
//
//	tcp dport @tcp_ports_in ct state new counter name "input_service_tcp_accept" counter name "total_input_accept" accept
//
// Matching the PREFIX excludes the `tcp flags syn ct state new tcp dport @tcp_ports_in …`
// SYN-meter rules, which may also end in accept but are rate limiters, not the service
// accept.
const sshAcceptRulePrefix = "tcp dport @tcp_ports_in ct state new"

// EmergencyTablePresent reports whether the install-time emergency SSH table is loaded.
func EmergencyTablePresent(exec executor.Executor) bool {
	return exec.NftTableExists("inet", emergencyTable)
}

// SSHHandoffProven reports whether NFTBan's OWN rules demonstrably admit new SSH
// connections, which is the precondition for removing the emergency SSH table.
//
// ⛔ v1.234.0 BUG-INSTALL-EMERGENCY-SSH-TABLE-LEFT-AFTER-REINSTALL. The emergency table is
// the last-resort protection during a transition; deleting it is safe only when the
// protection has been HANDED OFF. Handoff is proven per family (ip AND ip6), from the
// kernel, never from the render:
//
//  1. table <fam> nftban exists;
//  2. EVERY detected sshd port is an element of <fam> nftban tcp_ports_in — exact kernel
//     membership via `nft get element`, never a substring of a set listing ("22" is a
//     substring of "2222");
//  3. the input chain carries the `tcp dport @tcp_ports_in ct state new … accept` rule.
//
// Any leg that cannot be observed is NOT proven: the caller keeps the table. Read-only.
func SSHHandoffProven(exec executor.Executor, sshPorts []int) (bool, string) {
	var ports []int
	for _, p := range sshPorts {
		if p > 0 && p <= 65535 {
			ports = append(ports, p)
		}
	}
	if len(ports) == 0 {
		return false, "no sshd port is known, so the handoff cannot be proven"
	}
	for _, fam := range []string{"ip", "ip6"} {
		if !exec.NftTableExists(fam, "nftban") {
			return false, fmt.Sprintf("table %s nftban is not loaded", fam)
		}
		for _, p := range ports {
			if present, err := executor.PortInSet(exec, fam, "tcp_ports_in", p); err != nil || !present {
				return false, fmt.Sprintf("sshd port %d is not an element of %s nftban tcp_ports_in", p, fam)
			}
		}
		chain := exec.Run("nft", "list", "chain", fam, "nftban", "input")
		if chain.ExitCode != 0 {
			return false, fmt.Sprintf("cannot list %s nftban input chain (exit %d)", fam, chain.ExitCode)
		}
		if !hasSSHAcceptRule(chain.Stdout) {
			return false, fmt.Sprintf("%s nftban input has no '%s ... accept' rule", fam, sshAcceptRulePrefix)
		}
	}
	return true, ""
}

// hasSSHAcceptRule looks for a rule line that starts with sshAcceptRulePrefix and whose
// verdict is accept (the last statement, optionally followed by a comment).
func hasSSHAcceptRule(chainListing string) bool {
	for _, line := range strings.Split(chainListing, "\n") {
		l := strings.TrimSpace(line)
		if !strings.HasPrefix(l, sshAcceptRulePrefix) {
			continue
		}
		if i := strings.Index(l, " comment "); i >= 0 {
			l = strings.TrimSpace(l[:i])
		}
		if strings.HasSuffix(l, " accept") {
			return true
		}
	}
	return false
}

// HandOffEmergencySSH removes the emergency SSH table ONLY after SSHHandoffProven.
// Returns true when the table is absent afterwards (removed, or never present).
// When the handoff is not proven the table is KEPT and the reason logged: an extra
// accept-only table is a hygiene defect, a missing SSH allowance is a lockout.
func HandOffEmergencySSH(exec executor.Executor, sshPorts []int, log *logging.Logger) bool {
	if !EmergencyTablePresent(exec) {
		return true
	}
	ok, why := SSHHandoffProven(exec, sshPorts)
	if !ok {
		log.Warn("emergency SSH table KEPT: NFTBan's own rules are not proven to admit SSH (%s)", why)
		return false
	}
	RemoveEmergencySSH(exec, log)
	return !EmergencyTablePresent(exec)
}
