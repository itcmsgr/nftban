// =============================================================================
// NFTBan v1.73 - Installer SSH Port Detection
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-detect-ssh"
// meta:type="lib"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-04-04"
// meta:description="4-source SSH port detection chain for installer"
// meta:inventory.files="internal/installer/detect/ssh.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files="/etc/ssh/sshd_config"
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root"
// =============================================================================
package detect

import (
	"errors"
	"fmt"
	"io/fs"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
)

// SSHPort detects the active SSH port using a 4-source priority chain.
// Returns the port number (1-65535) or an error if no source yields a valid port.
//
// Priority:
//  1. ss listener (most authoritative — reflects actual running sshd)
//  2. sshd_config + drop-in dirs (config-declared)
//  3. State file from previous install (/var/lib/nftban/state/ssh_port_active.state)
//  4. nftban.conf.local override (/etc/nftban/nftban.conf.local SSH_PORT=)
//
// Backward-compat shim around DetectSSHPorts (v1.125 R-1). Returns the
// primary port; callers that need the full multi-port list (e.g., to render
// the nftables allow-set) should call DetectSSHPorts directly.
func SSHPort(exec executor.Executor, log *logging.Logger) (int, error) {
	_, primary, err := DetectSSHPorts(exec, log)
	return primary, err
}

// SSHPortWithSource returns the resolved SSH port AND a short string
// identifying which source yielded it: "ss" / "sshd_config" /
// "state" / "config" — matching the schema enum required by the
// PR-26-code-D restore evidence record (§39.1 / §48.6 lock).
//
// Same priority chain as SSHPort. Read-only typed introspection;
// no mutation. Per §51.5-A2 invariant, this is OUTSIDE the bounded
// mutation surface cap. Added in PR-26-code-D.
func SSHPortWithSource(exec executor.Executor, log *logging.Logger) (port int, source string, err error) {
	// v1.125 R-1: keep per-source resolution for the schema-enum return,
	// but route the listener path through sshAllListeners so multi-port
	// hosts are not silently truncated. Other sources are single-port by
	// file format and remain byte-identical.
	if ports := sshAllListeners(exec); len(ports) > 0 {
		primary := selectPrimarySSHPort(ports, sshClientLocalPort())
		log.Detect("ssh", "source", "ss-listener")
		log.Detect("ssh", "port", strconv.Itoa(primary))
		return primary, "ss", nil
	}
	if p := sshFromConfig(exec); p > 0 {
		log.Detect("ssh", "source", "sshd_config")
		log.Detect("ssh", "port", strconv.Itoa(p))
		return p, "sshd_config", nil
	}
	if p := sshFromStateFile(exec); p > 0 {
		log.Detect("ssh", "source", "state-file")
		log.Detect("ssh", "port", strconv.Itoa(p))
		return p, "state", nil
	}
	if p := sshFromConfLocal(exec); p > 0 {
		log.Detect("ssh", "source", "conf.local")
		log.Detect("ssh", "port", strconv.Itoa(p))
		return p, "config", nil
	}
	return 0, "", fmt.Errorf("cannot determine SSH port from any source (ss, sshd_config, state file, conf.local)")
}

// portRe matches a trailing port number after a colon.
var portRe = regexp.MustCompile(`:(\d+)\s*$`)

// listenerOwner says whether a TCP listener belongs to the SSH server. ownerUnknown is its own
// answer: "the owner could not be determined" must never be read as "not SSH".
type listenerOwner int

const (
	ownerOther listenerOwner = iota
	ownerUnknown
	ownerSSH
)

type tcpListener struct {
	addr  string // local address:port as ss prints it
	port  int
	owner listenerOwner
}

// sshListeners is the result of one listener scan.
type sshListeners struct {
	ports    []int        // ports the SSH server listens on, first occurrence first
	unknown  []int        // listening ports whose owner could not be determined
	readable bool         // false: no listener could be read at all
	outside  map[int]bool // ports where a listener that is or may be SSH has an address other than loopback
}

// sshServerUnitRe matches the units that run the distribution SSH server, including its socket
// unit (ssh.socket / sshd.socket: systemd itself holds the listener, so no process is named sshd).
var sshServerUnitRe = regexp.MustCompile(`^(ssh|sshd|openssh|openssh-server)(@.*)?\.(service|socket)$`)

// scanSSHListeners finds the SSH listeners (v1.242,
// BUG-SSH-PORT-DETECTION-BLIND-UNDER-NFTBAND-T-EL9).
//
// The process column of "ss -p" needs access to every other process. A service has it only with
// the full capability set: the daemon never sees a process name on any distribution, and on
// Enterprise Linux with SELinux neither does a rebuild started by a service. The owner is
// therefore read first from the control group (the systemd unit) of the listener, which needs no
// access to other processes and also covers socket activation. Process names are asked for only
// when a listener is still unexplained.
func scanSSHListeners(exec executor.Executor) sshListeners {
	list := parseListeners(exec.Run("ss", "-tln", "--cgroup"), func(line string) listenerOwner {
		return ownerByCgroup(exec, line)
	})
	unexplained := len(list) == 0
	for _, l := range list {
		if l.owner == ownerUnknown {
			unexplained = true
		}
	}
	if unexplained {
		list = mergeListeners(parseListeners(exec.Run("ss", "-tlnp"), ownerByProcess), list)
	}

	res := sshListeners{readable: len(list) > 0, outside: make(map[int]bool)}
	best := make(map[int]listenerOwner)
	for _, l := range list {
		if l.owner != ownerOther && !loopbackAddr(l.addr) {
			res.outside[l.port] = true
		}
		if l.owner > best[l.port] {
			best[l.port] = l.owner
		}
	}
	seen := make(map[int]bool)
	for _, l := range list {
		if seen[l.port] {
			continue
		}
		seen[l.port] = true
		switch best[l.port] {
		case ownerSSH:
			res.ports = append(res.ports, l.port)
		case ownerUnknown:
			res.unknown = append(res.unknown, l.port)
		}
	}
	return res
}

// loopbackAddr reports whether a local address:port of ss is on loopback (127.0.0.1:6010, [::1]:6010).
func loopbackAddr(addr string) bool {
	host := strings.Trim(addr[:strings.LastIndex(addr, ":")], "[]")
	host, _, _ = strings.Cut(host, "%")
	ip, err := netip.ParseAddr(host)
	return err == nil && ip.Unmap().IsLoopback()
}

// parseListeners returns the listeners of one ss run, or nil when it failed or printed none.
func parseListeners(res executor.Result, owner func(line string) listenerOwner) []tcpListener {
	if res.ExitCode != 0 {
		return nil
	}
	var out []tcpListener
	for _, line := range strings.Split(res.Stdout, "\n") {
		if !strings.HasPrefix(line, "LISTEN") {
			continue
		}
		addr := safeField(line, 3) // e.g. *:22 or 0.0.0.0:50000
		m := portRe.FindStringSubmatch(addr)
		if m == nil {
			continue
		}
		if port := validatePort(m[1]); port > 0 {
			out = append(out, tcpListener{addr: addr, port: port, owner: owner(line)})
		}
	}
	return out
}

// mergeListeners combines the process view with the control-group view of the same listeners.
// SSH in either view wins; an unknown in one view is settled by the other.
func mergeListeners(byProcess, byCgroup []tcpListener) []tcpListener {
	cg := make(map[string]listenerOwner, len(byCgroup))
	for _, l := range byCgroup {
		if o, ok := cg[l.addr]; !ok || l.owner > o {
			cg[l.addr] = l.owner
		}
	}
	out := make([]tcpListener, 0, len(byProcess)+len(byCgroup))
	seen := make(map[string]bool)
	for _, l := range byProcess {
		if o, ok := cg[l.addr]; ok && (o == ownerSSH || l.owner == ownerUnknown) {
			l.owner = o
		}
		seen[l.addr] = true
		out = append(out, l)
	}
	for _, l := range byCgroup {
		if !seen[l.addr] {
			out = append(out, l)
		}
	}
	return out
}

// ownerByProcess reads the process column of "ss -tlnp". systemd as the only owner is a socket
// unit whose name is not in this column: unknown.
func ownerByProcess(line string) listenerOwner {
	switch {
	case strings.Contains(line, "sshd"):
		return ownerSSH
	case !strings.Contains(line, "users:((") || strings.Contains(line, `users:(("systemd",`):
		return ownerUnknown
	}
	return ownerOther
}

// ownerByCgroup reads the control-group column of "ss --cgroup".
func ownerByCgroup(exec executor.Executor, line string) listenerOwner {
	path := ""
	for _, f := range strings.Fields(line) {
		if strings.HasPrefix(f, "cgroup:/") {
			path = strings.TrimPrefix(f, "cgroup:")
		}
	}
	if path == "" {
		return ownerUnknown // no column (denied, old kernel) or "unreachable:<id>"
	}
	if path == "/" {
		return ownerOther // a kernel service such as the NFS server
	}
	unit := ""
	for _, part := range strings.Split(path, "/") {
		if strings.HasSuffix(part, ".service") || strings.HasSuffix(part, ".socket") || strings.HasSuffix(part, ".scope") {
			unit = part
		}
	}
	switch {
	case sshServerUnitRe.MatchString(unit):
		return ownerSSH
	case unit == "" || strings.HasSuffix(unit, ".scope") || strings.Contains(unit, "ssh"):
		return ownerUnknown // a login session, a container, or a unit with an SSH-like name
	case strings.HasSuffix(unit, ".socket"):
		return ownerOther
	}
	return ownerByUnitProcesses(exec, path)
}

// ownerByUnitProcesses looks for sshd inside a service with an unrelated name. Finding it is
// "unknown", not "SSH": the listener may belong to another process of that service.
func ownerByUnitProcesses(exec executor.Executor, cgroupPath string) listenerOwner {
	data, err := exec.ReadFile("/sys/fs/cgroup" + filepath.Clean(cgroupPath) + "/cgroup.procs")
	if err != nil {
		return ownerUnknown
	}
	named := false
	for _, pid := range strings.Fields(string(data)) {
		comm, err := exec.ReadFile("/proc/" + pid + "/comm")
		if err != nil {
			continue // ended meanwhile
		}
		named = true
		if strings.HasPrefix(string(comm), "sshd") {
			return ownerUnknown
		}
	}
	if !named {
		return ownerUnknown
	}
	return ownerOther
}

// sshAllListeners returns ALL ports the SSH server listens on, deduplicated and ordered by
// first occurrence. v1.125 R-1: closes the multi-port-class lockout vector where a host listens
// on multiple ports (e.g. :22 internal + :50000 external) but the installer rendered only the
// first detected port into the firewall allow-set.
func sshAllListeners(exec executor.Executor) []int {
	return scanSSHListeners(exec).ports
}

// sshClientLocalPort returns the LOCAL (destination) port from the
// SSH_CLIENT environment variable, or 0 if absent or unparseable.
//
// SSH_CLIENT format: "<peer-ip> <peer-port> <local-port>" — the 3rd field
// is the port the operator is connected to on this host. v1.125 R-1 uses
// this to pick the multi-port primary so the rendered firewall allow-set
// and the operator's session port stay aligned.
func sshClientLocalPort() int {
	v := os.Getenv("SSH_CLIENT")
	if v == "" {
		return 0
	}
	fields := strings.Fields(v)
	if len(fields) < 3 {
		return 0
	}
	return validatePort(fields[2])
}

// selectPrimarySSHPort picks the primary SSH port from a list of detected
// listeners, preferring (1) the port the operator's SSH_CLIENT session is
// connected on if it is in the listener list, else (2) the first detected
// listener (which is typically the lowest-numbered well-known port). The
// primary is used for the `__SSH_PORT__` template substitution and for
// install_state SSH_PORT (single-int backward-compat field).
func selectPrimarySSHPort(ports []int, sshClientPort int) int {
	if len(ports) == 0 {
		return 0
	}
	if sshClientPort > 0 {
		for _, p := range ports {
			if p == sshClientPort {
				return p
			}
		}
	}
	return ports[0]
}

// primaryFirstPorts returns a new slice with primary at index 0 followed by
// every other port from `ports` in original detection order. If primary is
// already at index 0 (or primary is 0, or ports is empty), the input slice
// is returned unchanged.
//
// v1.125 R-1 contract enforcement: DetectSSHPorts callers (and through the
// phaseData.sshPorts field, RenderNftablesConfMultiPort) rely on sshPorts[0]
// being the SSH_CLIENT-aware primary so the rendered `__SSH_PORT__` template
// substitution applies to the right port for the per-IP SSH rate-limit rule.
// Without this reorder, a multi-port-class host with sshd on :22+:50000 and
// SSH_CLIENT=50000 would render the rate-limit rule against :22 because
// selectPrimarySSHPort returns 50000 but ports[0] is still 22.
func primaryFirstPorts(ports []int, primary int) []int {
	if len(ports) == 0 || primary == 0 || ports[0] == primary {
		return ports
	}
	out := make([]int, 0, len(ports))
	out = append(out, primary)
	for _, p := range ports {
		if p != primary {
			out = append(out, p)
		}
	}
	return out
}

// DetectSSHPorts is the v1.125 R-1 multi-port-aware entry point. It returns
// the full list of detected sshd listener ports (or a single-element slice
// when the host has only one listener), AND the primary port chosen by
// selectPrimarySSHPort (SSH_CLIENT-aware). Error is returned only when no
// source yields any valid port.
//
// Source-chain semantics match SSHPort's existing priority: ss listener →
// sshd_config → state file → conf.local. Multi-port discovery is only
// available from the ss listener source (the other three sources are
// single-port by file format). When the primary comes from a non-listener
// source, the ports slice contains just that single primary.
//
// Backward compatibility: SSHPort() and SSHPortWithSource() now delegate
// to DetectSSHPorts and return the primary, so all existing callers
// continue to receive a single int with unchanged semantics.
func DetectSSHPorts(exec executor.Executor, log *logging.Logger) (ports []int, primary int, err error) {
	// Source 1: ss listener (multi-port-aware)
	if ports = sshAllListeners(exec); len(ports) > 0 {
		primary = selectPrimarySSHPort(ports, sshClientLocalPort())
		// v1.125 R-1 contract: sshPorts[0] MUST be the primary. Without
		// this reorder, callers reading sshPorts[0] (e.g.,
		// RenderNftablesConfMultiPort which uses sshPorts[0] for the
		// __SSH_PORT__ template substitution) would diverge from the
		// SSH_CLIENT-aware primary on multi-port hosts. multi-port-class
		// regression: ports=[22,50000] + SSH_CLIENT=50000 → primary=50000
		// but ports[0]=22 → rate-limit rule applied to wrong port.
		ports = primaryFirstPorts(ports, primary)
		log.Detect("ssh", "source", "ss-listener")
		log.Detect("ssh", "port", strconv.Itoa(primary))
		if len(ports) > 1 {
			parts := make([]string, len(ports))
			for i, p := range ports {
				parts[i] = strconv.Itoa(p)
			}
			log.Detect("ssh", "ports_all", strings.Join(parts, ","))
			log.Warn("multi-port SSH detected: %s — primary=%d; rendering allow-set for all detected ports (V125 R-1)",
				strings.Join(parts, ","), primary)
		}
		return ports, primary, nil
	}
	// Sources 2-4 are single-port by file format; wrap in single-element slice.
	if p := sshFromConfig(exec); p > 0 {
		log.Detect("ssh", "source", "sshd_config")
		log.Detect("ssh", "port", strconv.Itoa(p))
		return []int{p}, p, nil
	}
	if p := sshFromStateFile(exec); p > 0 {
		log.Detect("ssh", "source", "state-file")
		log.Detect("ssh", "port", strconv.Itoa(p))
		return []int{p}, p, nil
	}
	if p := sshFromConfLocal(exec); p > 0 {
		log.Detect("ssh", "source", "conf.local")
		log.Detect("ssh", "port", strconv.Itoa(p))
		return []int{p}, p, nil
	}
	return nil, 0, fmt.Errorf("cannot determine SSH port from any source (ss, sshd_config, state file, conf.local)")
}

// sshFromConfig reads /etc/ssh/sshd_config and drop-in dirs.
func sshFromConfig(exec executor.Executor) int {
	// Main config
	if port := parseSSHConfig(exec, "/etc/ssh/sshd_config"); port > 0 {
		return port
	}
	// Drop-in directory
	res := exec.Run("ls", "/etc/ssh/sshd_config.d/")
	if res.ExitCode == 0 {
		for _, name := range strings.Fields(res.Stdout) {
			if !strings.HasSuffix(name, ".conf") {
				continue
			}
			path := filepath.Join("/etc/ssh/sshd_config.d", name)
			if port := parseSSHConfig(exec, path); port > 0 {
				return port
			}
		}
	}
	return 0
}

// portLineRe matches "Port NNN" lines in sshd_config.
var portLineRe = regexp.MustCompile(`(?i)^\s*Port\s+(\d+)`)

// listenAddrLineRe captures the address token of a `ListenAddress <token>`
// directive. listenAddrBracketRe captures the port of the IPv6 bracketed form
// `[addr]:port`. v1.145 PR-B: the historical detector parsed only `Port`
// lines; a sshd_config that declares ports solely via `ListenAddress`
// (`0.0.0.0:22`, `[::]:50000`, `192.0.2.10:22`, `[2001:db8::10]:50000`) was
// invisible to the config sources.
var listenAddrLineRe = regexp.MustCompile(`(?i)^\s*ListenAddress\s+(\S+)`)
var listenAddrBracketRe = regexp.MustCompile(`^\[.*\]:(\d+)$`)

// listenAddressPort extracts an explicit port from one `ListenAddress` line,
// or 0 when the line is not a ListenAddress or carries no explicit port.
// OpenSSH forms:
//
//	ListenAddress host             -> no port (0)
//	ListenAddress host:port        -> IPv4/hostname (exactly one colon)
//	ListenAddress [ipv6]:port      -> IPv6 with port (bracketed)
//	ListenAddress 2001:db8::10      -> bare IPv6, NO port (multiple colons, no brackets)
//
// The bare-IPv6 case is the trap: a naive `:(\d+)$` would mis-read `::10` as
// port 10, so a non-bracketed token is only treated as host:port when it has
// EXACTLY one colon.
func listenAddressPort(line string) int {
	m := listenAddrLineRe.FindStringSubmatch(line)
	if m == nil {
		return 0
	}
	tok := m[1]
	if bm := listenAddrBracketRe.FindStringSubmatch(tok); bm != nil {
		return validatePort(bm[1])
	}
	if strings.Count(tok, ":") == 1 {
		return validatePort(tok[strings.LastIndex(tok, ":")+1:])
	}
	return 0
}

// parseSSHConfig returns a single SSH port from one config file. A `Port`
// directive wins (first occurrence); when no `Port` line is present it falls
// back to the first `ListenAddress host:port` it finds (v1.145 PR-B — closes
// the ListenAddress-only blind spot in the single-port config source). Returns
// 0 when neither is present.
func parseSSHConfig(exec executor.Executor, path string) int {
	data, err := exec.ReadFile(path)
	if err != nil {
		return 0
	}
	listenPort := 0
	for _, line := range strings.Split(string(data), "\n") {
		if m := portLineRe.FindStringSubmatch(line); m != nil {
			if p := validatePort(m[1]); p > 0 {
				return p
			}
		}
		if listenPort == 0 {
			if p := listenAddressPort(line); p > 0 {
				listenPort = p
			}
		}
	}
	return listenPort
}

// parseSSHConfigPorts returns ALL SSH ports declared in one config file via
// `Port` and `ListenAddress` directives (deduped within the file is left to
// the caller's union). v1.145 PR-B: the runtime conservative-union detector
// must see every declared port, not just the first.
func parseSSHConfigPorts(exec executor.Executor, path string) []int {
	data, err := exec.ReadFile(path)
	if err != nil {
		return nil
	}
	var ports []int
	for _, line := range strings.Split(string(data), "\n") {
		if m := portLineRe.FindStringSubmatch(line); m != nil {
			if p := validatePort(m[1]); p > 0 {
				ports = append(ports, p)
			}
			continue
		}
		if p := listenAddressPort(line); p > 0 {
			ports = append(ports, p)
		}
	}
	return ports
}

// DetectSSHPortsForRender returns the FULL SSH-port union (primary-first) plus
// the SSH_CLIENT-aware primary, for the installer render path.
//
// v1.145 PR-B2: the render must seed EVERY detected SSH port into tcp_ports_in
// AND ssh_ports, not just the `ss`-listener subset that DetectSSHPorts returns.
// On a multi-port host where `ss` detection is partial/ordered, DetectSSHPorts
// could return a subset (observed: 22+50000 but not 2222), leaving the missing
// port out of the kernel sets → externally DROPPED → lockout for an operator
// using it. DetectSSHPortsUnion is the authoritative multi-source detector
// (ss + sshd_config Port + ListenAddress + state + conf.local); this wraps it
// primary-first for RenderNftablesConfMultiPort. Falls back to DetectSSHPorts'
// primary when the union is empty.
func DetectSSHPortsForRender(exec executor.Executor, log *logging.Logger) (ports []int, primary int, err error) {
	union := DetectSSHPortsUnion(exec, log)
	_, primary, err = DetectSSHPorts(exec, log)
	if len(union) == 0 {
		if err != nil {
			return nil, 0, err
		}
		return []int{primary}, primary, nil
	}
	if primary == 0 {
		primary = selectPrimarySSHPort(union, sshClientLocalPort())
	}
	return primaryFirstPorts(union, primary), primary, nil
}

// sshIncludeRe matches an "Include" line of sshd_config.
var sshIncludeRe = regexp.MustCompile(`(?i)^\s*Include\s+(.+)$`)

// sshConfigAllPorts returns all Port + ListenAddress ports from the main sshd_config, every
// *.conf drop-in and every file they include.
func sshConfigAllPorts(exec executor.Executor) []int {
	ports, _ := sshConfigPortsReport(exec)
	return ports
}

// sshConfigPortsReport is sshConfigAllPorts plus one line for each configuration file that
// exists but could not be read. v1.242 (BUG-SSH-PORT-DETECTOR-MISSES-SOCKET-ACTIVATION-AND-
// SSHD-INCLUDES): Include is followed wherever it points, not only into sshd_config.d.
func sshConfigPortsReport(exec executor.Executor) (ports []int, problems []string) {
	queue := []string{"/etc/ssh/sshd_config"}
	queue = append(queue, sshExpandInclude(exec, "/etc/ssh/sshd_config.d/*.conf")...)
	seen := make(map[string]bool)
	for len(queue) > 0 && len(seen) < 256 {
		path := queue[0]
		queue = queue[1:]
		if seen[path] {
			continue
		}
		seen[path] = true
		data, err := exec.ReadFile(path)
		if err != nil {
			if errors.Is(err, fs.ErrPermission) {
				problems = append(problems, "the SSH configuration file "+path+" could not be read; ports set in it are not known")
			}
			continue
		}
		ports = append(ports, parseSSHConfigPorts(exec, path)...)
		for _, line := range strings.Split(string(data), "\n") {
			m := sshIncludeRe.FindStringSubmatch(line)
			if m == nil {
				continue
			}
			for _, tok := range strings.Fields(m[1]) {
				if strings.HasPrefix(tok, "#") {
					break
				}
				queue = append(queue, sshExpandInclude(exec, strings.Trim(tok, `"'`))...)
			}
		}
	}
	return ports, problems
}

// sshExpandInclude returns the files of one Include pattern. As in sshd, a relative path is
// below /etc/ssh; wildcards are supported in the file name.
func sshExpandInclude(exec executor.Executor, pattern string) []string {
	if pattern == "" {
		return nil
	}
	if !filepath.IsAbs(pattern) {
		pattern = filepath.Join("/etc/ssh", pattern)
	}
	if !strings.ContainsAny(pattern, "*?[") {
		return []string{pattern}
	}
	dir, base := filepath.Split(pattern)
	res := exec.Run("ls", dir)
	if res.ExitCode != 0 {
		return nil
	}
	var out []string
	for _, name := range strings.Fields(res.Stdout) {
		if ok, err := filepath.Match(base, name); err == nil && ok {
			out = append(out, filepath.Join(dir, name))
		}
	}
	return out
}

// kernelSSHPorts returns the single ports now in the kernel set ssh_ports.
func kernelSSHPorts(exec executor.Executor) (map[int]bool, error) {
	raw, err := exec.NftListSet("ip", "nftban", "ssh_ports")
	if err != nil {
		return nil, err
	}
	out := make(map[int]bool)
	if _, elems, ok := strings.Cut(raw, "elements = {"); ok {
		elems, _, _ = strings.Cut(elems, "}")
		for _, e := range strings.Split(elems, ",") {
			if p := validatePort(strings.TrimSpace(e)); p > 0 {
				out[p] = true
			}
		}
	}
	return out, nil
}

// DetectSSHPortsUnion returns the sorted, de-duplicated union of every SSH port
// nftban can observe: live `ss` listeners + sshd_config/drop-in `Port` and
// `ListenAddress` directives + the install state file + conf.local `SSH_PORT`.
//
// v1.145 PR-B runtime hardening: runtime/timer paths must protect EVERY real
// SSH listener port (lockout-safe), so they consume this conservative union
// rather than scalar `head -1` detection. The union is intentionally over-broad
// across address families — it is applied to BOTH ip and ip6 sets; per-family
// (ipv4_ports/ipv6_ports) precision is a deferred stronger variant. Blocking
// rule: missing a real listener port is a lockout blocker; over-broad is not.
//
// v1.242: see DetectSSHPortsUnionReport for what happens when a source gives no answer.
func DetectSSHPortsUnion(exec executor.Executor, log *logging.Logger) []int {
	union, problems := DetectSSHPortsUnionReport(exec, log)
	if log != nil {
		for _, p := range problems {
			log.Warn("SSH port detection: %s", p)
		}
	}
	return union
}

// DetectSSHPortsUnionReport is DetectSSHPortsUnion plus one line for each gap in the answer.
// A listener whose owner is unknown is kept when the running firewall already treats its port as
// SSH (kernel set ssh_ports); otherwise it is reported and not added, so that detection never
// opens a port on a guess. When no listener can be read, every port of ssh_ports is kept.
func DetectSSHPortsUnionReport(exec executor.Executor, log *logging.Logger) (union []int, problems []string) {
	seen := make(map[int]bool)
	add := func(p int) {
		if p > 0 && !seen[p] {
			seen[p] = true
			union = append(union, p)
		}
	}
	live := scanSSHListeners(exec)
	for _, p := range live.ports {
		add(p)
	}
	cfgPorts, problems := sshConfigPortsReport(exec)
	for _, p := range cfgPorts {
		add(p)
	}
	add(sshFromStateFile(exec))
	add(sshFromConfLocal(exec))

	var open []int
	for _, p := range live.unknown {
		if !seen[p] {
			open = append(open, p)
		}
	}
	if !live.readable || len(open) > 0 {
		current, err := kernelSSHPorts(exec)
		if !live.readable {
			if err != nil {
				problems = append(problems, "neither the listening ports nor the running firewall could be read; only configured SSH ports are known")
			} else {
				problems = append(problems, "the listening ports could not be read; the SSH ports of the running firewall are kept")
			}
			for p := range current {
				add(p)
			}
		}
		for _, p := range open {
			switch {
			case err != nil:
				problems = append(problems, fmt.Sprintf("port %d is listening, its owner is not known and the running firewall could not be read; if SSH uses it, add it to /etc/nftban/ports.d/00-ssh.conf", p))
			case current[p]:
				add(p)
				problems = append(problems, fmt.Sprintf("port %d is listening and its owner is not known; it stays an SSH port because the running firewall has it as one", p))
			default:
				problems = append(problems, fmt.Sprintf("port %d is listening and its owner is not known; it is not treated as an SSH port", p))
			}
		}
	}
	sort.Ints(union)
	if log != nil && len(union) > 0 {
		parts := make([]string, len(union))
		for i, p := range union {
			parts[i] = strconv.Itoa(p)
		}
		log.Detect("ssh", "union", strings.Join(parts, ","))
	}
	return union, problems
}

// LiveSSHPorts returns the sorted, de-duplicated ports sshd listens on or is configured to listen
// on (ss listeners + sshd_config/drop-in Port and ListenAddress). Unlike DetectSSHPortsUnion it
// leaves out the install state file and conf.local: those can still name the PREVIOUS SSH port
// while maintenance removes it after an SSH port change (maintenance.sh advances the state file
// only after the new port is applied). v1.241 row 1006: the daemon's SSH floor uses this set, so
// it refuses removing a port sshd still serves but not the stale old port.
func LiveSSHPorts(exec executor.Executor) []int {
	live, _, _ := LiveSSHPortsReport(exec)
	return live
}

// OutsideSSHPorts is LiveSSHPorts without the ports that listen only on loopback, as sshd opens them for
// a session with X11 or remote forwarding (127.0.0.1:6010). Such a port needs no rule. For a check that
// only reports; a caller that protects SSH uses LiveSSHPortsReport.
func OutsideSSHPorts(exec executor.Executor) []int {
	scan := scanSSHListeners(exec)
	var out []int
	for _, p := range liveSSHPorts(exec, scan) {
		if slices.Contains(scan.ports, p) && !scan.outside[p] {
			continue
		}
		out = append(out, p)
	}
	return out
}

// LiveSSHPortsReport is LiveSSHPorts plus what is not known: listening ports whose owner could
// not be determined, and readable=false when no listener could be read at all. A caller that
// protects SSH must treat both as "may be SSH" (v1.242).
func LiveSSHPortsReport(exec executor.Executor) (live, unknown []int, readable bool) {
	scan := scanSSHListeners(exec)
	return liveSSHPorts(exec, scan), scan.unknown, scan.readable
}

// liveSSHPorts: the ports of the listener scan and of the configuration, sorted, each once.
func liveSSHPorts(exec executor.Executor, scan sshListeners) []int {
	var live []int
	seen := make(map[int]bool)
	for _, p := range append(slices.Clone(scan.ports), sshConfigAllPorts(exec)...) {
		if p > 0 && !seen[p] {
			seen[p] = true
			live = append(live, p)
		}
	}
	sort.Ints(live)
	return live
}

// sshFromStateFile reads /var/lib/nftban/state/ssh_port_active.state.
func sshFromStateFile(exec executor.Executor) int {
	data, err := exec.ReadFile("/var/lib/nftban/state/ssh_port_active.state")
	if err != nil {
		return 0
	}
	return validatePort(strings.TrimSpace(string(data)))
}

// sshFromConfLocal reads SSH_PORT= from /etc/nftban/nftban.conf.local.
func sshFromConfLocal(exec executor.Executor) int {
	data, err := exec.ReadFile("/etc/nftban/nftban.conf.local")
	if err != nil {
		return 0
	}
	for _, line := range strings.Split(string(data), "\n") {
		if strings.HasPrefix(line, "SSH_PORT=") {
			val := strings.TrimPrefix(line, "SSH_PORT=")
			return validatePort(strings.TrimSpace(val))
		}
	}
	return 0
}

// validatePort returns the port if it's a valid number in 1-65535, else 0.
func validatePort(s string) int {
	n, err := strconv.Atoi(s)
	if err != nil || n < 1 || n > 65535 {
		return 0
	}
	return n
}

// safeField returns the nth whitespace-separated field, or empty string.
func safeField(line string, n int) string {
	fields := strings.Fields(line)
	if n < len(fields) {
		return fields[n]
	}
	return ""
}
