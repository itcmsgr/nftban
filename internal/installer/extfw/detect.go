// =============================================================================
// NFTBan v1.100 PR-P2-2 — External-Firewall Detection (Unified)
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-extfw-detect"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-20"
// meta:description="Single source of truth for external-firewall detection across install/update/uninstall"
// meta:inventory.files="internal/installer/extfw/detect.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
//
// Before PR-P2-2, external-firewall detection lived in two separate
// surfaces that disagreed on:
//
//   - which systemd unit name to probe for UFW (bare vs .service)
//   - whether to check /etc/csf/csf.conf (uninstall yes, install no)
//   - whether ghost nft tables and iptables-save rules count
//   - in what precedence order to report them
//
// This divergence is exactly the class of drift that makes PR-23
// (uninstall mutation) and PR-24 (restore enforcement) unsafe: two
// lifecycle modes could see different "ground truth" for the same
// host. PR-P2-2 unifies the detection layer so every caller gets the
// same answer from the same mocked or live host state.
//
// Locked precedence (frozen 2026-04-20): ufw → firewalld → iptables → csf.
// This order is used ONLY when collapsing to a single Authoritative
// answer; when multiple firewalls are observed active simultaneously,
// the result is Ambiguous and the caller is responsible for handling
// that state explicitly. No silent collapse to "whoever wins by
// precedence" is ever performed for multi-active hosts.
//
// Signal set (union of all previously-used signals — no new heuristics):
//
//   UFW:       ufw.service active
//   Firewalld: firewalld.service active, OR a ghost nft table whose
//              name contains "firewalld"
//   Iptables:  iptables.service active OR iptables-save reports ≥3
//              non-comment rule lines. A ghost nft table named
//              filter/nat/mangle is RECORDED as an observation but
//              does NOT classify iptables authority alone — it must
//              be corroborated by service or live rules. See
//              PR-P2-2A rationale in the iptables block below.
//   CSF:       csf.service active, OR lfd.service active, OR
//              /etc/csf/csf.conf present on disk
//
// No DNS checks, no process scraping, no heuristic expansion.
//
// =============================================================================
package extfw

import (
	"sort"
	"strings"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
)

// Name identifies one of the recognized external firewalls. Values are
// deliberately lowercase so they can be used verbatim as JSON / plan-render
// strings; callers that need an operator-facing display name (e.g.
// "CSF" instead of "csf") use Observation.DisplayName().
type Name string

const (
	NameNone      Name = ""
	NameUFW       Name = "ufw"
	NameFirewalld Name = "firewalld"
	NameIptables  Name = "iptables"
	NameCSF       Name = "csf"
)

// Precedence is the frozen order used to pick a single authoritative
// external firewall when exactly ONE is observed active. When more
// than one is active, the detector returns Ambiguous and does NOT
// apply this precedence — the caller must handle ambiguity explicitly.
//
// Contract lock (PR-P2-2, 2026-04-20): this order is authoritative and
// changes to it require a new Phase 2 PR with explicit contract update.
var Precedence = []Name{NameUFW, NameFirewalld, NameIptables, NameCSF}

// Source enumerates why a given firewall was observed. Kept as an
// explicit type (not free-form string) so downstream consumers can
// match on the source without string parsing.
type Source string

const (
	SourceService       Source = "service"         // systemd unit is active
	SourceGhostTable    Source = "ghost_nft_table" // nft-owned table that is not an nftban-owned table
	SourceConfigFile    Source = "config_file"     // known config path is present
	SourceIptablesRules Source = "iptables_rules"  // iptables-save reports live rules
	// SourceContainerRuntime (v1.241 C2, owner GO 2026-12-16): an iptables-nft (or netavark)
	// table whose content is entirely a container runtime's own layout. Compatible
	// coexistence: recorded, never an authority, never a conflict.
	SourceContainerRuntime Source = "container_runtime"
	// SourceUnreadableTable (v1.241 C2): a table that could carry another authority's rules
	// could not be read. UNKNOWN is never coexistence.
	SourceUnreadableTable Source = "unreadable_table"
)

// Observation is one signal that a firewall was detected. A single
// firewall may produce multiple observations (e.g. CSF with both
// csf.service and /etc/csf/csf.conf). Callers that need the original
// unit name (e.g. DisableConflicts) read Observation.Unit.
type Observation struct {
	Name   Name   `json:"name"`
	Source Source `json:"source"`
	// Unit is the systemd unit name for SourceService observations,
	// empty for other sources.
	Unit string `json:"unit,omitempty"`
	// Detail carries a short human string for logs/notes. NEVER depended
	// on for program behavior.
	Detail string `json:"detail,omitempty"`
}

// DisplayName returns the operator-facing name for an observation,
// preserving the legacy display semantics of install-side detection:
//   - "UFW", "CSF" uppercase
//   - "firewalld", "iptables" lowercase
//   - ghost-nft-table iptables observations render as "iptables-nft"
//     so existing consumers that distinguished that source continue
//     to see the same string
func (o Observation) DisplayName() string {
	switch o.Name {
	case NameUFW:
		return "UFW"
	case NameCSF:
		return "CSF"
	case NameFirewalld:
		return "firewalld"
	case NameIptables:
		if o.Source == SourceGhostTable {
			return "iptables-nft"
		}
		return "iptables"
	}
	return string(o.Name)
}

// DetectionResult is the full observation picture. Consumers that need
// a single authoritative answer use Authoritative; consumers that need
// the complete conflict list (e.g. DisableConflicts) use Observations.
type DetectionResult struct {
	// Observations is every signal that fired during detection, in
	// detection order. Multiple observations for the same Name are
	// possible and expected (e.g. CSF service + config file).
	Observations []Observation `json:"observations,omitempty"`

	// Active is the deduplicated list of Names that were observed
	// active, in locked Precedence order.
	Active []Name `json:"active,omitempty"`

	// Authoritative is the single firewall considered to own external
	// authority. It is populated ONLY when exactly one Name appears in
	// Active. When zero or multiple are active, this is NameNone and
	// the caller must consult Ambiguous / Active directly.
	Authoritative Name `json:"authoritative,omitempty"`

	// Ambiguous is true when more than one distinct firewall was
	// observed active. The detector does NOT collapse this to the
	// precedence winner; callers must handle ambiguity explicitly per
	// the lifecycle-truth rule.
	Ambiguous bool `json:"ambiguous"`

	// Coexistence (v1.241 C2) lists the container runtimes (docker, podman, containerd)
	// whose own tables were attributed by content. Their rules are COMPATIBLE COEXISTENCE:
	// they do not make iptables an authority and are never a conflict. Discovery is not
	// authorization: nothing is granted here; activation stays the admin's `nftban enable`.
	Coexistence []string `json:"coexistence,omitempty"`

	// Unknown (v1.241 C2) is true when a table that could carry another authority's rules
	// could not be read. Its rules are then still counted (no coexistence is assumed).
	Unknown bool `json:"unknown,omitempty"`

	// Tables is the content class of every iptables-nft table (ip/ip6 filter, nat, mangle) and
	// `inet netavark` (v1.241 C2): "runtime:<name>", "empty", "foreign" or "unknown". The one
	// per-table answer that health and enable read (nftban-installer --detect-external).
	Tables []TableClass `json:"tables,omitempty"`
}

// Detect is the CANONICAL shared external-firewall detection function.
// Install-side authority classification, uninstall-side plan building,
// and any future consumer must call this function rather than
// re-implementing detection.
//
// Read-only: no mutation, no writes, no service changes.
func Detect(exec executor.Executor, log *logging.Logger) *DetectionResult {
	res := &DetectionResult{}
	seen := make(map[Name]bool)

	// ── UFW ────────────────────────────────────────────────────────────
	// Signal: ufw.service is active AND ufw is enabled in its own configuration.
	// v1.240 (BUG-INSTALL-ABORTS-ON-INSTALLED-BUT-INACTIVE-UFW): ufw.service is a oneshot with
	// RemainAfterExit; on Ubuntu it is "active" after every boot even when `ufw status` says
	// inactive (ufw-init exits 0 without loading rules when /etc/ufw/ufw.conf has ENABLED=no).
	// That host has no ufw rules, yet the install aborted FAILED_AUTHORITY_ABORT. Such a ufw is
	// reported by DetectDormant (it is disabled with a backup, never coexisted with).
	if exec.ServiceActive("ufw.service") && !ufwConfigDisabled(exec) {
		res.Observations = append(res.Observations, Observation{
			Name: NameUFW, Source: SourceService, Unit: "ufw.service",
			Detail: "ufw.service active",
		})
		seen[NameUFW] = true
	}

	// ── Firewalld ──────────────────────────────────────────────────────
	// Signal 1: firewalld.service is active.
	if exec.ServiceActive("firewalld.service") {
		res.Observations = append(res.Observations, Observation{
			Name: NameFirewalld, Source: SourceService, Unit: "firewalld.service",
			Detail: "firewalld.service active",
		})
		seen[NameFirewalld] = true
	}
	// Signal 2: ghost nft table whose name contains "firewalld".
	for _, t := range listGhostNftTables(exec) {
		if strings.Contains(t, "firewalld") {
			res.Observations = append(res.Observations, Observation{
				Name: NameFirewalld, Source: SourceGhostTable,
				Detail: "ghost nft table: " + t,
			})
			seen[NameFirewalld] = true
		}
	}

	// ── Iptables ───────────────────────────────────────────────────────
	//
	// PR-P2-2A (2026-04-20): iptables ghost-table signal alone is NOT
	// sufficient to classify external iptables authority. Stock Ubuntu
	// nftables packages ship a benign `table inet filter` with empty
	// accept-policy chains — it satisfied the pre-PR-P2-2A rule
	// (base ∈ {filter,nat,mangle}) and caused AuthorityAmbiguous on
	// every Ubuntu host with nftban installed. Surfaced by real-host
	// evidence on lab2.
	//
	// Post-PR-P2-2A rule: ghost-table is recorded as an observation
	// (for transparency in logs / plan rendering) but does NOT
	// contribute to the "is iptables active?" decision unless a
	// corroborating signal also fires:
	//   - iptables.service is active, OR
	//   - iptables-save reports live rules (≥3 non-comment lines)
	//
	// Paths: ghost-table-alone → informational, not counted.
	//         service OR rules → counted (with ghost-table observation
	//                              kept in the audit trail for context).
	var (
		iptablesService bool
		iptablesRules   bool
		iptablesGhost   bool
	)

	// Collect signal 1: iptables.service is active.
	if exec.ServiceActive("iptables.service") {
		res.Observations = append(res.Observations, Observation{
			Name: NameIptables, Source: SourceService, Unit: "iptables.service",
			Detail: "iptables.service active",
		})
		iptablesService = true
	}
	// Collect signal 2: ghost nft table named filter/nat/mangle
	// (iptables-nft compatibility tables). Recorded as an observation
	// even when it turns out to be stock-nftables noise — so plan
	// rendering can still surface "we saw this, but did not count it."
	for _, t := range listGhostNftTables(exec) {
		base := strings.TrimPrefix(t, "ip ")
		base = strings.TrimPrefix(base, "ip6 ")
		base = strings.TrimPrefix(base, "inet ")
		base = strings.TrimPrefix(base, "arp ")
		base = strings.TrimPrefix(base, "bridge ")
		if base == "filter" || base == "nat" || base == "mangle" {
			res.Observations = append(res.Observations, Observation{
				Name: NameIptables, Source: SourceGhostTable,
				Detail: "ghost nft table: " + t + " (informational — alone is not sufficient to classify iptables authority)",
			})
			iptablesGhost = true
		}
	}
	// Collect signal 3: iptables-save reports ≥3 non-comment rule lines.
	// Preserved from the uninstall-side heuristic — nftban itself does
	// not use legacy iptables, so live rules imply external authority.
	//
	// v1.241 C2 (33_ §0.5, owner GO 2026-12-16): unless every table that carries rules is a
	// container runtime's own layout (content-attributed, attributeRuntimeTables). Then the
	// rules are compatible coexistence, not an iptables authority. A foreign or unreadable
	// table keeps the rules counted (a real conflict, or UNKNOWN: never coexistence).
	runtimes, foreign, unknown := attributeRuntimeTables(exec, res)
	res.Coexistence = runtimes
	res.Unknown = unknown
	// v1.242: `ufw disable` leaves its chains, all empty, with jumps to them. Such a skeleton decides
	// nothing about any packet and is no authority; a foreign or unreadable table still counts.
	if hasActiveIptablesRules(exec) && (foreign || unknown || !savedRulesInert(exec)) {
		if len(runtimes) > 0 && !foreign && !unknown {
			res.Observations = append(res.Observations, Observation{
				Name: NameIptables, Source: SourceContainerRuntime,
				Detail: "iptables-save rules all belong to container runtime tables (" + strings.Join(runtimes, ",") + "): compatible coexistence, not an iptables authority",
			})
		} else {
			res.Observations = append(res.Observations, Observation{
				Name: NameIptables, Source: SourceIptablesRules,
				Detail: "iptables-save: ≥3 non-comment rule lines present",
			})
			iptablesRules = true
		}
	}
	// Apply the corroboration rule.
	//
	// Ghost-table contributes IFF another signal corroborates. This
	// avoids false-positive on stock nftables baselines (see above)
	// while keeping the legitimate iptables-nft detection path intact
	// for hosts that actually have service + ghost tables together.
	if iptablesService || iptablesRules {
		seen[NameIptables] = true
	}
	// Silence "declared and not used" — iptablesGhost is read above
	// only to register the observation; its role as a contributor is
	// intentionally gated on corroboration.
	_ = iptablesGhost

	// ── CSF ────────────────────────────────────────────────────────────
	// Signal 1: csf.service active.
	if exec.ServiceActive("csf.service") {
		res.Observations = append(res.Observations, Observation{
			Name: NameCSF, Source: SourceService, Unit: "csf.service",
			Detail: "csf.service active",
		})
		seen[NameCSF] = true
	}
	// Signal 2: lfd.service active — CSF ships two units; both are
	// taken over together.
	if exec.ServiceActive("lfd.service") {
		res.Observations = append(res.Observations, Observation{
			Name: NameCSF, Source: SourceService, Unit: "lfd.service",
			Detail: "lfd.service active",
		})
		seen[NameCSF] = true
	}
	// Signal 3: /etc/csf/csf.conf present. CSF is a shell-wrapper
	// around iptables and is not always systemd-managed, so the config
	// file alone is a legitimate observation. PR-P2-2 resolution
	// (Option A, 2026-04-20): this signal is used by all callers, not
	// just uninstall — it was the pre-unification drift.
	if exec.FileExists("/etc/csf/csf.conf") {
		res.Observations = append(res.Observations, Observation{
			Name: NameCSF, Source: SourceConfigFile,
			Detail: "/etc/csf/csf.conf present",
		})
		seen[NameCSF] = true
	}

	// ── Collapse active list in locked precedence order ────────────────
	for _, name := range Precedence {
		if seen[name] {
			res.Active = append(res.Active, name)
		}
	}

	// ── Authoritative / Ambiguous resolution ───────────────────────────
	switch len(res.Active) {
	case 0:
		res.Authoritative = NameNone
		res.Ambiguous = false
	case 1:
		res.Authoritative = res.Active[0]
		res.Ambiguous = false
	default:
		// Do NOT silently collapse via precedence. Callers must see
		// the multi-active ambiguity.
		res.Authoritative = NameNone
		res.Ambiguous = true
	}

	if log != nil {
		if res.Ambiguous {
			log.Debug("extfw/detect: AMBIGUOUS — multiple active: %v", res.Active)
		} else if res.Authoritative != NameNone {
			log.Debug("extfw/detect: authoritative=%s observations=%d", res.Authoritative, len(res.Observations))
		} else {
			log.Debug("extfw/detect: none active; observations=%d", len(res.Observations))
		}
	}

	return res
}

// TableClass is the content class of one table (see classifyRuntimeTable).
type TableClass struct {
	Table string `json:"table"`
	Class string `json:"class"`
}

// RulesConflict reports whether iptables RULES were counted as an iptables authority (live
// rules not all attributed to a container runtime). Services and config files are not
// included: their callers handle them on their own paths.
func (r *DetectionResult) RulesConflict() bool {
	for _, o := range r.Observations {
		if o.Source == SourceIptablesRules {
			return true
		}
	}
	return false
}

// ClassifyTable is the exported reader of classifyRuntimeTable for one table.
func ClassifyTable(exec executor.Executor, family, name string) string {
	return classifyRuntimeTable(exec, family, name)
}

// nftbanOwnedTableNames lists the nft tables that belong to NFTBan and
// must NOT be counted as ghost tables. Pinned here so the install-side
// adapter and this unified detector share the same exclusion set.
var nftbanOwnedTableNames = map[string]bool{
	"ip nftban":                     true,
	"ip6 nftban":                    true,
	"ip raw":                        true,
	"ip6 raw":                       true,
	"inet nftban_install_emergency": true,
}

// listGhostNftTables returns every nft table present on the host that
// is NOT an nftban-owned table. Read-only; uses `nft list tables`.
func listGhostNftTables(exec executor.Executor) []string {
	if !exec.CommandExists("nft") {
		return nil
	}
	res := exec.Run("nft", "list", "tables")
	if res.ExitCode != 0 {
		return nil
	}
	var out []string
	for _, line := range strings.Split(res.Stdout, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		tableName := strings.TrimPrefix(line, "table ")
		if nftbanOwnedTableNames[tableName] {
			continue
		}
		out = append(out, tableName)
	}
	return out
}

// runtimeOfChain returns the container runtime that owns a chain by its name, or "".
// Docker: DOCKER, DOCKER-*; Podman (netavark iptables driver): NETAVARK*; containerd and
// other CNI users (nerdctl, the CNI portmap/firewall plugins): CNI-*.
func runtimeOfChain(c string) string {
	switch {
	case c == "DOCKER" || strings.HasPrefix(c, "DOCKER-"):
		return "docker"
	case strings.HasPrefix(c, "NETAVARK"):
		return "podman"
	case strings.HasPrefix(c, "CNI-"):
		return "containerd"
	}
	return ""
}

// classifyRuntimeTable reads one table and returns its class: "runtime:<name>", "empty"
// (no rule, or only jumps to empty chains, see tableInert), "foreign" or "unknown" (unreadable). The content rule is the one of
// nftban_table_docker_managed (core/nftban_firewall_conflicts.sh, v1.241 Y1-e), extended to
// the other runtimes: at least one runtime chain; every chain a runtime chain or an iptables
// built-in; no set or map; an INPUT rule only as a bare jump to a runtime chain (netavark's
// NETAVARK_INPUT; Docker has none); DOCKER-USER (the admin's own policy) holds only its
// default return. `inet netavark` is netavark's own nftables-driver table.
func classifyRuntimeTable(exec executor.Executor, family, name string) string {
	r := exec.Run("nft", "list", "table", family, name)
	if r.ExitCode != 0 {
		return "unknown"
	}
	if family == "inet" && name == "netavark" {
		return "runtime:podman"
	}
	if tableInert(r.Stdout) {
		return "empty"
	}
	var chain, rt string
	rules, mixed := 0, false
	for _, raw := range strings.Split(r.Stdout, "\n") {
		line := strings.TrimSpace(raw)
		switch {
		case line == "" || strings.HasPrefix(line, "table ") || strings.HasPrefix(line, "type ") ||
			strings.HasPrefix(line, "policy ") || strings.HasPrefix(line, "}") || strings.HasPrefix(line, "#"):
			continue
		case strings.HasPrefix(line, "set ") || strings.HasPrefix(line, "map "):
			return "foreign"
		case strings.HasPrefix(line, "chain "):
			chain = strings.Fields(strings.TrimPrefix(line, "chain "))[0]
			switch chain {
			case "PREROUTING", "INPUT", "FORWARD", "OUTPUT", "POSTROUTING":
			default:
				o := runtimeOfChain(chain)
				if o == "" {
					return "foreign"
				}
				if rt != "" && rt != o {
					mixed = true
				}
				rt = o
			}
			continue
		}
		rules++
		if chain == "INPUT" && !bareRuntimeJump(line) {
			return "foreign"
		}
		// DOCKER-USER is Docker's chain for the ADMIN's own iptables policy: anything but its
		// default return is another authority's rules, not Docker's layout.
		if chain == "DOCKER-USER" && !bareReturn(line) {
			return "foreign"
		}
	}
	if rules == 0 {
		// v1.242: a drop policy decides about packets without any rule.
		if strings.Contains(r.Stdout, "policy drop") {
			return "foreign"
		}
		return "empty"
	}
	if rt == "" || mixed {
		return "foreign"
	}
	return "runtime:" + rt
}

// tableInert reports whether nothing in one `nft list table` output can decide about a packet:
// there is at least one rule, every rule is only (counter +) a jump to a chain of the same table,
// every policy is accept, and there is no set, map or other object. This is what `ufw disable`
// leaves behind. Any line that is not known makes the answer false.
func tableInert(out string) bool {
	chains := map[string]bool{}
	var targets []string
	for _, raw := range strings.Split(out, "\n") {
		line := strings.TrimSpace(raw)
		f := strings.Fields(line)
		switch {
		case line == "" || line == "}" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, "table "):
		case f[0] == "chain" && len(f) > 1:
			chains[f[1]] = true
		case f[0] == "type":
			if !strings.HasSuffix(line, "; policy accept;") {
				return false
			}
		default:
			if len(f) == 7 && f[0] == "counter" && f[1] == "packets" && f[3] == "bytes" {
				f = f[5:]
			}
			if len(f) != 2 || f[0] != "jump" {
				return false
			}
			targets = append(targets, f[1])
		}
	}
	for _, t := range targets {
		if !chains[t] {
			return false
		}
	}
	return len(targets) > 0
}

// savedRulesInert is tableInert for the output of iptables-save and ip6tables-save. They are asked as
// well because rules of iptables-legacy are not in the nft tables. An ip6tables-save that is missing or
// fails says nothing; the nft tables of ip6 are classified by their content anyway.
func savedRulesInert(exec executor.Executor) bool {
	v4, v6 := exec.Run("iptables-save"), exec.Run("ip6tables-save")
	return v4.ExitCode == 0 && savedInert(v4.Stdout) && (v6.ExitCode != 0 || savedInert(v6.Stdout))
}

func savedInert(out string) bool {
	chains := map[string]bool{}
	for _, raw := range strings.Split(out, "\n") {
		f := strings.Fields(raw)
		switch {
		case len(f) == 0 || strings.HasPrefix(f[0], "#") || f[0] == "COMMIT":
		case strings.HasPrefix(f[0], "*"):
			chains = map[string]bool{} // chains belong to one table
		case strings.HasPrefix(f[0], ":") && len(f) > 1:
			if f[1] != "-" && f[1] != "ACCEPT" {
				return false
			}
			chains[f[0][1:]] = f[1] == "-"
		case len(f) == 4 && f[0] == "-A" && f[2] == "-j" && chains[f[3]]:
		default:
			return false
		}
	}
	return true
}

// bareRuntimeJump reports whether a rule line is only (counter +) a jump to a runtime chain.
func bareRuntimeJump(line string) bool {
	f := strings.Fields(line)
	if len(f) < 2 || f[len(f)-2] != "jump" || runtimeOfChain(f[len(f)-1]) == "" {
		return false
	}
	for i, w := range f[:len(f)-2] {
		if w == "counter" || w == "packets" || w == "bytes" {
			continue
		}
		if i > 0 && (f[i-1] == "packets" || f[i-1] == "bytes") {
			continue
		}
		return false
	}
	return true
}

// bareReturn reports whether a rule line is only (counter +) return.
func bareReturn(line string) bool {
	f := strings.Fields(line)
	if len(f) == 0 || f[len(f)-1] != "return" {
		return false
	}
	for i, w := range f[:len(f)-1] {
		if w == "counter" || w == "packets" || w == "bytes" || (i > 0 && (f[i-1] == "packets" || f[i-1] == "bytes")) {
			continue
		}
		return false
	}
	return true
}

// attributeRuntimeTables classifies the iptables-nft tables (ip/ip6 filter, nat, mangle) and
// netavark's `inet netavark`, records one observation per attributed or unreadable table,
// and returns the runtimes found (sorted, unique), whether any rule-carrying table is
// foreign, and whether any is unreadable. Read-only.
func attributeRuntimeTables(exec executor.Executor, res *DetectionResult) (runtimes []string, foreign, unknown bool) {
	seen := map[string]bool{}
	for _, t := range listGhostNftTables(exec) {
		f := strings.Fields(t)
		if len(f) != 2 {
			continue
		}
		fam, name := f[0], f[1]
		iptNft := (fam == "ip" || fam == "ip6") && (name == "filter" || name == "nat" || name == "mangle")
		if !iptNft && !(fam == "inet" && name == "netavark") {
			continue
		}
		c := classifyRuntimeTable(exec, fam, name)
		res.Tables = append(res.Tables, TableClass{Table: t, Class: c})
		switch {
		case strings.HasPrefix(c, "runtime:"):
			rt := strings.TrimPrefix(c, "runtime:")
			res.Observations = append(res.Observations, Observation{
				Name: NameIptables, Source: SourceContainerRuntime,
				Detail: "table " + t + ": " + rt + "-managed content (compatible coexistence)",
			})
			if !seen[rt] {
				seen[rt] = true
				runtimes = append(runtimes, rt)
			}
		case c == "foreign":
			foreign = true
		case c == "unknown":
			unknown = true
			res.Observations = append(res.Observations, Observation{
				Name: NameIptables, Source: SourceUnreadableTable,
				Detail: "table " + t + ": could not be read (UNKNOWN; not treated as coexistence)",
			})
		}
	}
	sort.Strings(runtimes)
	return runtimes, foreign, unknown
}

// hasActiveIptablesRules reports whether iptables-save shows live
// rules. Preserved from the pre-unification uninstall-side heuristic:
// nftban does not use legacy iptables, so any rules here indicate
// external authority.
func hasActiveIptablesRules(exec executor.Executor) bool {
	r := exec.Run("iptables-save")
	if r.ExitCode != 0 {
		return false
	}
	return countNonCommentLines(r.Stdout) >= 3
}

// countNonCommentLines returns the number of non-empty, non-comment
// lines in s. iptables-save wraps its content in `#` / `*` / `:`
// preamble/section lines; only proper rule lines count.
func countNonCommentLines(s string) int {
	var n int
	start := 0
	for i := 0; i <= len(s); i++ {
		if i == len(s) || s[i] == '\n' {
			line := s[start:i]
			start = i + 1
			j := 0
			for j < len(line) && (line[j] == ' ' || line[j] == '\t') {
				j++
			}
			if j >= len(line) {
				continue
			}
			if line[j] == '#' || line[j] == '*' || line[j] == ':' {
				continue
			}
			n++
		}
	}
	return n
}

// ufwConfigDisabled reports whether /etc/ufw/ufw.conf says ENABLED=no (the state `ufw disable`
// writes and `ufw status` reports as inactive). An unreadable or missing file, or any other
// value, is NOT disabled: the caller then keeps treating an active ufw.service as active.
func ufwConfigDisabled(exec executor.Executor) bool {
	b, err := exec.ReadFile(ufwConfPath)
	if err != nil {
		return false
	}
	val := ""
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "#") {
			continue
		}
		if v, ok := strings.CutPrefix(line, "ENABLED="); ok {
			val = strings.ToLower(strings.Trim(strings.TrimSpace(v), `"'`))
		}
	}
	return val == "no"
}

const ufwConfPath = "/etc/ufw/ufw.conf"

// Dormant is a competing firewall that is installed but does not enforce now (v1.240,
// BUG-INSTALL-ABORTS-ON-INSTALLED-BUT-INACTIVE-UFW). Owner rule: NFTBan is the sole firewall
// authority. v1.242 (owner 2026-12-28): NFTBan never changes it; it is only reported.
type Dormant struct {
	Name Name `json:"name"`
	// Unit is the systemd unit that would start it at boot.
	Unit string `json:"unit"`
	// Paths are its configuration files/directories (backed up before the unit is changed).
	Paths []string `json:"paths"`
	// Detail is a short human string for logs.
	Detail string `json:"detail,omitempty"`
}

// DetectDormant lists ufw / firewalld that are installed but not active (read-only):
//
//	ufw:       installed (ufw binary or /etc/ufw/ufw.conf) and not active per Detect
//	           (ufw.service inactive, or active with ENABLED=no)
//	firewalld: installed (firewall-cmd or firewalld.service enabled) and firewalld.service inactive
//
// A unit that is already masked is not listed (nothing left to do).
func DetectDormant(exec executor.Executor) []Dormant {
	var out []Dormant
	ufwInstalled := exec.CommandExists("ufw") || exec.FileExists(ufwConfPath)
	ufwActive := exec.ServiceActive("ufw.service") && !ufwConfigDisabled(exec)
	if ufwInstalled && !ufwActive && !unitMasked(exec, "ufw.service") {
		d := "ufw installed, not active"
		if exec.ServiceEnabled("ufw.service") {
			d += " (ufw.service enabled: would run at boot)"
		}
		out = append(out, Dormant{Name: NameUFW, Unit: "ufw.service", Paths: []string{"/etc/ufw", "/etc/default/ufw"}, Detail: d})
	}
	fwdInstalled := exec.CommandExists("firewall-cmd") || exec.ServiceEnabled("firewalld.service")
	if fwdInstalled && !exec.ServiceActive("firewalld.service") && !unitMasked(exec, "firewalld.service") {
		d := "firewalld installed, not active"
		if exec.ServiceEnabled("firewalld.service") {
			d += " (firewalld.service enabled: would start at boot)"
		}
		out = append(out, Dormant{Name: NameFirewalld, Unit: "firewalld.service", Paths: []string{"/etc/firewalld"}, Detail: d})
	}
	return out
}

// UFWLoaded reports whether the chains of ufw are in the kernel. 'ufw status' looks at the same chain:
// ufw filters now, whatever its unit and its configuration say. Read-only.
func UFWLoaded(exec executor.Executor) bool {
	return exec.CommandExists("ufw") &&
		strings.Contains(exec.Run("iptables", "-n", "-L", "ufw-user-input").Stdout, "Chain ufw-user-input")
}

// UFWStartsAtBoot reports whether ufw is installed and switched on (ENABLED=yes) and its unit is
// not masked: it filters now or after the next boot.
func UFWStartsAtBoot(exec executor.Executor) bool {
	b, err := exec.ReadFile(ufwConfPath)
	if err != nil || !exec.CommandExists("ufw") || unitMasked(exec, "ufw.service") {
		return false
	}
	on := false
	for _, line := range strings.Split(string(b), "\n") {
		if v, ok := strings.CutPrefix(strings.TrimSpace(line), "ENABLED="); ok {
			on = strings.EqualFold(strings.Trim(strings.TrimSpace(v), "\"'"), "yes")
		}
	}
	return on
}

// unitMasked reports whether the unit is masked: /etc/systemd/system/<unit> exists and reads as
// empty (a mask is a symlink to /dev/null; a real override unit file is never empty). Read-only,
// no command run.
func unitMasked(exec executor.Executor, unit string) bool {
	p := "/etc/systemd/system/" + unit
	if !exec.FileExists(p) {
		return false
	}
	b, err := exec.ReadFile(p)
	return err == nil && len(b) == 0
}
