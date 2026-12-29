// =============================================================================
// NFTBan v1.76 - Installer FHS Path Constants
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-fhs-paths"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-04"
// meta:description="FHS-compliant path constants matching fhs-spec.yaml"
// meta:inventory.files="internal/installer/fhs/paths.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package fhs

// All paths match the FHS spec in build/fhs-spec.yaml. The installer sets the directories and
// the binaries (permissions.go); `nftban permissions enforce` sets the files.
//
// Ownership/permission contract (build/fhs-spec.yaml):
//   /etc/nftban/*.conf          → root:nftban  0640
//   /etc/nftban/*.local         → root:nftban  0640
//   /usr/lib/nftban/*.sh        → root:root    0755
//   /usr/lib/nftban/bin/*       → root:root    0755; nftban-core + nftband root:nftban 0750
//                                 (cap_net_admin+ep on nftban-core only; v1.241 row 1286)
//   /usr/lib/nftban/sbin/*      → root:root    0755
//   /usr/sbin/nftban*           → root:nftban  0750
//   /var/lib/nftban/*           → nftban:nftban 0640
//   /var/lib/nftban/reports/auditors/* → root:nftban-auditor 0660
//   /var/log/nftban/*           → nftban:nftban 0640
//   /var/log/nftban/suricata/*  → suricata:nftban 0640

// --- Configuration ---

const (
	// EtcDir is the main configuration directory.
	EtcDir = "/etc/nftban"

	// MainConf is the primary configuration file.
	MainConf = "/etc/nftban/nftban.conf"

	// MainConfLocal is the local override configuration file.
	MainConfLocal = "/etc/nftban/nftban.conf.local"

	// ConfDir is the drop-in configuration directory.
	ConfDir = "/etc/nftban/conf.d"

	// WhitelistDir contains whitelist configuration files.
	WhitelistDir = "/etc/nftban/whitelist.d"

	// BlacklistDir contains blacklist configuration files.
	BlacklistDir = "/etc/nftban/blacklist.d"

	// PortsDir contains port configuration files.
	PortsDir = "/etc/nftban/ports.d"
)

// --- Installation ---

const (
	// LibDir is the main installation directory.
	LibDir = "/usr/lib/nftban"

	// BinDir contains binary executables.
	BinDir = "/usr/lib/nftban/bin"

	// SbinDir contains privileged binary executables.
	SbinDir = "/usr/lib/nftban/sbin"

	// SetupDir contains setup scripts.
	SetupDir = "/usr/lib/nftban/setup"

	// CLIDir contains CLI command scripts.
	CLIDir = "/usr/lib/nftban/cli"

	// CoreDir contains core firewall scripts.
	CoreDir = "/usr/lib/nftban/core"

	// TemplatesDir contains nftables templates.
	TemplatesDir = "/usr/lib/nftban/templates"
)

// --- Runtime data ---

const (
	// DataDir is the variable data directory.
	DataDir = "/var/lib/nftban"

	// StateDir contains runtime state files (install_state, etc.).
	StateDir = "/var/lib/nftban/state"

	// FeedsDir contains threat feed data.
	FeedsDir = "/var/lib/nftban/feeds"

	// PanelsDir contains panel state files.
	PanelsDir = "/var/lib/nftban/panels"
)

// --- Logs ---

// CanonicalLogDirs is the set of log directories NFTBan authoritatively owns.
//
// INV-LOG-OWN-01 (v1.228.10): installation and repair may establish ownership on these
// exact paths and on nothing else beneath LogDir. Mirror of the `d` entries for
// /var/log/nftban in install/systemd/tmpfiles.d/nftban.conf, which the canonical
// build/fhs-spec.yaml generates — keep them in sync.
//
// Deliberately NOT a recursive walk. An undeclared descendant of LogDir has no path
// authority behind it and keeps the ownership it already has.
var CanonicalLogDirs = []string{
	LogDir,
	LogDir + "/watchdog",
	LogDir + "/reports",
	LogDir + "/reports/daily",
	LogDir + "/reports/weekly",
	LogDir + "/reports/monthly",
	LogDir + "/reports/archive",
	LogDir + "/rbl",
	LogDir + "/botguard",
	LogDir + "/metrics",
	LogDir + "/soak",
	LogDir + "/update-runs",
}

const (
	// LogDir is the log directory.
	LogDir = "/var/log/nftban"

	// InstallerLog is the installer's persistent log file.
	InstallerLog = "/var/log/nftban/installer.log"

	// UpdateLog is the update log file.
	UpdateLog = "/var/log/nftban/update.log"

	// MainLog is the main nftban log file.
	MainLog = "/var/log/nftban/nftban.log"
)

// --- Runtime ---

const (
	// RunDir is the runtime directory (cleared on reboot).
	RunDir = "/run/nftban"
)

// --- Cache ---

const (
	// CacheDir is the cache directory.
	CacheDir = "/var/cache/nftban"
)

// --- Share ---

const (
	// ShareDir is the shared data directory.
	ShareDir = "/usr/share/nftban"
)

// --- External ---

const (
	// NodeExporterDir is the node_exporter textfile collector directory.
	NodeExporterDir = "/var/lib/node_exporter/textfile_collector"
)

// --- Key files ---

const (
	// VersionFile holds the installed version number.
	VersionFile = "/usr/lib/nftban/VERSION"

	// SchemaVersionFile holds the nftables schema version.
	SchemaVersionFile = "/etc/nftban/.schema_version"

	// AuthorityFile records the install authority decision.
	AuthorityFile = "/var/lib/nftban/state/authority"

	// SSHPortState records the detected SSH port.
	SSHPortState = "/var/lib/nftban/state/ssh_port_active.state"

	// UpdateHistoryJSON is the JSON update history file.
	UpdateHistoryJSON = "/var/lib/nftban/update-history.json"

	// InstallFailedMarker signals a failed installation to runtime CLI.
	InstallFailedMarker = "/run/nftban/install_failed"

	// NftablesConf is the system nftables configuration file.
	NftablesConf = "/etc/nftables.conf"

	// TmpfilesConf is the systemd-tmpfiles configuration file.
	TmpfilesConf = "/usr/lib/tmpfiles.d/nftban.conf"
)

// --- Binaries ---

const (
	// NftbanCoreBin is the main nftban-core Go binary.
	NftbanCoreBin = "/usr/lib/nftban/bin/nftban-core"

	// NftbandBin is the nftband daemon Go binary.
	NftbandBin = "/usr/lib/nftban/bin/nftband"

	// NftbanInstallerBin is the Go-based installer binary.
	NftbanInstallerBin = "/usr/lib/nftban/bin/nftban-installer"

	// NftbanCLI is the main nftban CLI wrapper.
	NftbanCLI = "/usr/sbin/nftban"
)

// NOTE: the validator binary path is NOT defined here. It already has a
// canonical home at internal/constants/paths.go::ValidatorBinPath with
// four existing consumers (metrics + smoke). Adding a second constant
// here would create duplicate authority plumbing — post-PR-20 parity
// gate FC-1 (2026-04-19) fix uses constants.ValidatorBinPath instead.

// DirSpec describes a required directory with path, mode, and owner.
type DirSpec struct {
	Path  string
	Mode  uint32
	Owner string // "user:group" — empty means root:root
}

// Directories that must exist for NFTBan to operate correctly.
// All dirs from the old shell postinst are included for full parity.
// Owner is set during EnsureDirectories; SetPermissions enforces it later.
var RequiredDirs = []DirSpec{
	// /etc/nftban/ — root:nftban (config readable by nftban group)
	{EtcDir, 0750, "root:nftban"},
	{ConfDir, 0750, "root:nftban"},
	{EtcDir + "/distros", 0750, "root:nftban"},
	{WhitelistDir, 0750, "root:nftban"},
	{BlacklistDir, 0750, "root:nftban"},
	{PortsDir, 0750, "root:nftban"},
	{EtcDir + "/rules.d", 0750, "root:nftban"},
	// /etc/nftban/suricata/
	{EtcDir + "/suricata", 0750, "root:nftban"},
	{EtcDir + "/suricata/profiles", 0750, "root:nftban"},
	{EtcDir + "/suricata/config", 0750, "root:nftban"},
	{EtcDir + "/suricata/rules", 0750, "root:nftban"},
	{EtcDir + "/suricata/cache", 0750, "root:nftban"},
	{EtcDir + "/suricata/state", 0750, "root:nftban"},
	{EtcDir + "/suricata/state/last-good", 0750, "root:nftban"},
	// /var/lib/nftban/ — synced with install/systemd/tmpfiles.d/nftban.conf
	// Top dir + integrity-sensitive subdirs are root:nftban (security boundary).
	// Writable subdirs are nftban:nftban.
	{DataDir, 0750, "root:nftban"},
	{StateDir, 02750, "root:nftban"},  // v1.237 C1 (fhs-spec state note): root writes, nftban group reads; setgid: new entries get group nftban
	{FeedsDir, 02750, "root:nftban"},  // v1.238 D-2: setgid, so nftband (no CAP_CHOWN) writes records with group nftban
	{PanelsDir, 02750, "root:nftban"}, // v1.241 FS-NOFOLLOW D13 B (fhs-spec panels note)
	{DataDir + "/banned", 0750, "nftban:nftban"},
	{DataDir + "/whitelist", 0750, "nftban:nftban"},
	{DataDir + "/geoip", 02750, "root:nftban"}, // v1.241 FS-NOFOLLOW D13 B (fhs-spec geoip note): root writes, nftban group reads; setgid
	{DataDir + "/reports", 0750, "nftban:nftban"},
	{DataDir + "/reports/baseline", 0750, "nftban:nftban"},
	{DataDir + "/reports/auditors", 0770, "root:nftban-auditor"},
	{DataDir + "/reports/watchdog", 0750, "nftban:nftban"},
	{DataDir + "/reports/archive", 0750, "nftban:nftban"},
	{DataDir + "/community", 0750, "nftban:nftban"},
	{DataDir + "/config", 0750, "nftban:nftban"},
	{DataDir + "/metrics", 0750, "nftban:nftban"},
	{DataDir + "/snapshots", 0750, "nftban:nftban"},
	{DataDir + "/exports", 02750, "root:nftban"}, // v1.241 D18, D13 B
	{DataDir + "/stats", 02750, "root:nftban"},          // v1.241 FS-NOFOLLOW D13 B (fhs-spec stats note)
	{DataDir + "/stats/history", 02750, "root:nftban"},  // v1.241 FS-NOFOLLOW D13 B
	{DataDir + "/stats/profiles", 02750, "root:nftban"}, // v1.241 FS-NOFOLLOW D13 B
	{DataDir + "/queue", 0750, "nftban:nftban"},
	{DataDir + "/queue/pending", 0750, "nftban:nftban"},
	{DataDir + "/queue/work", 0750, "nftban:nftban"},
	{DataDir + "/queue/dlq", 0750, "nftban:nftban"},
	{DataDir + "/mailspool", 0750, "nftban:nftban"},
	{DataDir + "/botguard", 0750, "nftban:nftban"},
	{DataDir + "/tunnel", 0750, "nftban:nftban"},
	{DataDir + "/analytics", 02750, "root:nftban"}, // v1.241 FS-NOFOLLOW D13 B (fhs-spec analytics note)
	{DataDir + "/backup", 0750, "root:nftban"},
	{DataDir + "/login", 0750, "nftban:nftban"},
	{DataDir + "/portscan", 0750, "nftban:nftban"},
	{DataDir + "/recorder", 02750, "root:nftban"}, // v1.241 FS-NOFOLLOW D13 B (fhs-spec recorder note)
	{DataDir + "/staging", 0750, "nftban:nftban"},
	{DataDir + "/suricata", 02750, "root:nftban"}, // v1.241 FS-NOFOLLOW D13 B (fhs-spec suricata note)
	{DataDir + "/update-backups", 0750, "root:nftban"},
	{DataDir + "/update-runs", 02750, "root:nftban"},     // v1.242 (fhs-spec note): root writes, nftban group reads; setgid
	{DataDir + "/rebuild-modules", 02750, "root:nftban"}, // v1.242: as update-runs
	{DataDir + "/watchdog", 0750, "nftban:nftban"},
	{DataDir + "/pro", 0750, "root:nftban"},
	// /var/log/nftban/ — nftban:nftban (synced with install/systemd/tmpfiles.d/nftban.conf)
	// Note: /var/log/nftban/suricata is feature_enable per fhs-spec.yaml
	// (created by `nftban suricata enable` as suricata:nftban 2770) and
	// intentionally NOT eagerly created here.
	{LogDir, 0750, "nftban:nftban"},
	{LogDir + "/reports", 0750, "nftban:nftban"},
	{LogDir + "/watchdog", 0750, "nftban:nftban"},
	{LogDir + "/rbl", 0750, "nftban:nftban"},
	{LogDir + "/botguard", 0750, "nftban:nftban"},
	{LogDir + "/metrics", 0750, "nftban:nftban"},
	{LogDir + "/soak", 0750, "nftban:nftban"},
	// /var/cache/nftban/ — nftban:nftban; top is 0755 (public-cache traversal),
	// /health subdir tightened to 0750 (per fhs-spec.yaml).
	{CacheDir, 0755, "nftban:nftban"},
	{CacheDir + "/health", 0750, "nftban:nftban"},
	// /run/nftban/ — nftban:nftban
	{RunDir, 0755, "nftban:nftban"},
	// /usr/share/nftban/ — root:root (read-only templates)
	{ShareDir + "/templates", 0755, ""},
	{ShareDir + "/templates/mail", 0755, ""},
	{ShareDir + "/templates/reports", 0755, ""},
	// /var/lib/node_exporter/textfile_collector — nftban:nftban (exporter writes here)
	{NodeExporterDir, 0755, "nftban:nftban"},
}
