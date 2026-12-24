// =============================================================================
// NFTBan v1.0 - nftband Daemon - Unix socket server and peer credential validation
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="nftband"
// meta:type="cmd"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Unix socket server and peer credential validation"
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
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/user"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coreos/go-systemd/v22/activation"
	"github.com/itcmsgr/nftban/internal/constants"
	"github.com/itcmsgr/nftban/internal/metrics"
	"golang.org/x/sys/unix"
)

// nftbanGroupGID caches the nftban group GID for peer validation
var nftbanGroupGID = -1

func init() {
	// Cache nftban group GID at startup
	if grp, err := user.LookupGroup("nftban"); err == nil {
		if gid, err := strconv.Atoi(grp.Gid); err == nil {
			nftbanGroupGID = gid
		}
	}
}

// startSocket starts the Unix socket listener
// Supports two modes:
//  1. Socket activation (systemd): uses pre-created socket from nftband.socket
//  2. Manual start: creates socket directly (for testing/development)
func (d *Daemon) startSocket() error {
	socketPath := daemonSocketPath()

	// Accept-loop serving acknowledgment (closed by acceptSocketConnections when
	// the loop reaches its serving state). Lets us mark ipc_accepting only when the
	// loop is genuinely serving, not merely because the goroutine was launched.
	d.acceptReady = make(chan struct{})

	// Check for systemd socket activation first
	listeners, err := activation.Listeners()
	if err != nil {
		log.Printf("Warning: failed to check systemd activation: %v", err)
	}

	if len(listeners) > 0 && listeners[0] != nil {
		// Systemd socket activation - use the pre-configured socket
		// Socket permissions (0660 root:nftban) are set by nftband.socket unit
		d.socketLn = listeners[0]
		d.lifecycle.setIPCBound(true)
		log.Printf("Using systemd socket activation (socket from nftband.socket)")
		return d.launchAcceptAndWait()
	}
	// v1.147: if activation reported listeners but the fd was mediated to nil
	// under MAC confinement, fall through to manual socket creation rather than
	// storing a nil listener (which would nil-panic on the deferred close).
	if len(listeners) > 0 {
		log.Printf("Warning: systemd reported %d socket(s) but listener[0] is nil (MAC confinement?); creating socket manually", len(listeners))
	}

	// Manual start - create socket ourselves (for testing/development)
	log.Printf("No systemd socket, creating socket manually at %s", socketPath)

	// v1.239: remove the socket file only when it is proven stale (no listener).
	// A live owner (running nftband or the nftband.socket unit) → refuse, untouched.
	stale, err := checkSocketPathFree(socketPath)
	if err != nil {
		return err
	}
	if stale {
		if rerr := os.Remove(socketPath); rerr != nil && !os.IsNotExist(rerr) {
			return fmt.Errorf("remove stale socket %s: %w", socketPath, rerr)
		}
	}

	// v1.239.1 (S2 case 2): the listener unlinks its path at close ONLY while the
	// path is still the socket this process bound (see ownedUnixListener). A plain
	// net.Listen listener unlinks the path unconditionally on Close(), which deleted
	// the live socket systemd had re-created at the same path in the meantime.
	ln, err := listenOwnedUnix(socketPath)
	if err != nil {
		return err
	}
	d.socketLn = ln
	d.lifecycle.setIPCBound(true)

	// Set permissions: 0660 = owner+group read/write
	// Socket owned by root:nftban so CLI users in nftban group can connect
	if err := os.Chmod(socketPath, 0660); err != nil {
		log.Printf("Warning: failed to chmod socket: %v", err)
	}

	// Try to set group ownership to 'nftban' if group exists
	// This allows non-root CLI users in nftban group to connect
	if err := setSocketGroup(socketPath, "nftban"); err != nil {
		log.Printf("Info: socket group not set (nftban group may not exist): %v", err)
	}

	// Handle connections
	return d.launchAcceptAndWait()
}

// daemonSocketPath resolves the control socket path (package var so tests can
// point it at a temp dir; production is getSocketPath).
var daemonSocketPath = getSocketPath

// socketOwnerProbeTimeout bounds the connect test that proves a socket is stale.
const socketOwnerProbeTimeout = 2 * time.Second

// checkSocketPathFree decides whether this process may bind socketPath.
//
// v1.239 (BUG-DOWNGRADE-OLD-BINARY-IGNORES-AUTHORITY-CHECK-SECOND-DAEMON-DELETES-SOCKET):
// a second nftband (manual start, or a start while the service runs) used to
// unlink the live daemon's socket unconditionally and bind its own, whose close
// at exit then removed the path: the live daemon kept running with no IPC.
// Now the path is a connect test first:
//   - connect succeeds    → a live listener owns it: error, file untouched
//   - ENOENT              → free (stale=false)
//   - ECONNREFUSED        → a socket file with no listener: stale=true (caller removes)
//   - anything else       → cannot prove stale: error, file untouched (fail closed)
func checkSocketPathFree(socketPath string) (stale bool, err error) {
	conn, derr := net.DialTimeout("unix", socketPath, socketOwnerProbeTimeout)
	if derr == nil {
		_ = conn.Close()
		return false, fmt.Errorf("refusing to start: %s is served by a live listener "+
			"(a running nftband or the nftband.socket unit); a second nftband must not "+
			"replace it, the live socket is left untouched", socketPath)
	}
	switch {
	case errors.Is(derr, unix.ENOENT):
		return false, nil
	case errors.Is(derr, unix.ECONNREFUSED):
		return true, nil
	default:
		return false, fmt.Errorf("refusing to start: cannot prove %s is stale (%v); "+
			"the socket is left untouched", socketPath, derr)
	}
}

// ownedUnixListener is the manually created control-socket listener. It records
// the identity (device + inode) of the socket file it bound and, on Close, removes
// the path only while the path is still that same socket file.
//
// v1.239.1 (S2 case 2): Go's *net.UnixListener created by net.Listen unlinks its
// path on Close() unconditionally. When the manual nftband was started first and
// systemd then (re)created /run/nftban/nftband.sock for nftband.socket, the manual
// daemon's exit removed the path, i.e. the socket the running service was serving:
// the CLI lost IPC until a restart. The path is now left alone when it is no longer
// ours (another inode, not a socket, or absent).
//
// Residual window: Linux has no "unlink if inode is X"; another process replacing
// the path between the Lstat and the Remove below (microseconds, at our own exit)
// is not covered.
type ownedUnixListener struct {
	*net.UnixListener
	path      string
	dev       uint64
	ino       uint64
	closeOnce sync.Once
	closeErr  error
}

// listenOwnedUnix binds a Unix stream socket at path with unlink-on-close disabled
// and records the identity of the socket file it created.
func listenOwnedUnix(path string) (*ownedUnixListener, error) {
	ln, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, err
	}
	ln.SetUnlinkOnClose(false)
	var st unix.Stat_t
	if err := unix.Lstat(path, &st); err != nil {
		// Cannot identify the file just bound: close without unlinking (the path
		// is never removed without proof that it is ours) and fail the start.
		_ = ln.Close()
		return nil, fmt.Errorf("cannot identify the socket just bound at %s: %w", path, err)
	}
	return &ownedUnixListener{UnixListener: ln, path: path, dev: uint64(st.Dev), ino: st.Ino}, nil
}

// Close stops accepting and removes the socket path only if it is still the
// socket file this listener bound. Safe to call more than once.
func (l *ownedUnixListener) Close() error {
	l.closeOnce.Do(func() {
		l.closeErr = l.UnixListener.Close()
		l.removePathIfStillOurs()
	})
	return l.closeErr
}

// stillOwnsPath reports whether the path is still the socket file this listener bound.
func (l *ownedUnixListener) stillOwnsPath() bool {
	var st unix.Stat_t
	if err := unix.Lstat(l.path, &st); err != nil {
		return false
	}
	return st.Mode&unix.S_IFMT == unix.S_IFSOCK && uint64(st.Dev) == l.dev && st.Ino == l.ino
}

func (l *ownedUnixListener) removePathIfStillOurs() {
	if !l.stillOwnsPath() {
		if _, err := os.Lstat(l.path); err == nil {
			log.Printf("Socket %s now belongs to another listener; left in place at exit", l.path)
		}
		return
	}
	if err := os.Remove(l.path); err != nil && !os.IsNotExist(err) {
		log.Printf("Warning: could not remove own socket %s at exit: %v", l.path, err)
	}
}

// socketActivated reports whether systemd passed this process its listening
// socket (LISTEN_PID/LISTEN_FDS). Read before activation.Listeners() unsets them.
func socketActivated() bool {
	return os.Getenv("LISTEN_PID") == strconv.Itoa(os.Getpid()) && os.Getenv("LISTEN_FDS") != ""
}

// acceptReadyTimeout bounds how long startSocket waits for the accept loop to reach
// its serving state before treating the socket as not-serving. It is a package var
// so tests can shorten it; production keeps the daemon-startup wait.
var acceptReadyTimeout = constants.DaemonStartupWait

// launchAcceptAndWait starts the accept loop and blocks (bounded) until the loop
// signals it reached its serving state, then marks ipc_accepting. A socket that is
// bound but never reaches serving state is a real defect: return a clear error
// rather than an unbounded wait or a false "accepting".
func (d *Daemon) launchAcceptAndWait() error {
	go d.acceptSocketConnections()
	select {
	case <-d.acceptReady:
		d.lifecycle.setIPCAccepting(true)
		return nil
	case <-time.After(acceptReadyTimeout):
		return fmt.Errorf("IPC accept loop did not reach serving state within %s", acceptReadyTimeout)
	}
}

// setSocketGroup sets the group ownership of a file
func setSocketGroup(path, groupName string) error {
	grp, err := user.LookupGroup(groupName)
	if err != nil {
		return err
	}
	gid, err := strconv.Atoi(grp.Gid)
	if err != nil {
		return err
	}
	return os.Chown(path, -1, gid)
}

// validatePeerCredentials checks if the connecting process is authorized
// Returns: (uid, gid, error) - error if unauthorized
func validatePeerCredentials(conn net.Conn) (uint32, uint32, error) {
	// Get the underlying Unix socket file descriptor
	unixConn, ok := conn.(*net.UnixConn)
	if !ok {
		return 0, 0, fmt.Errorf("not a Unix socket connection")
	}

	// Get raw connection to access file descriptor
	rawConn, err := unixConn.SyscallConn()
	if err != nil {
		return 0, 0, fmt.Errorf("failed to get raw connection: %w", err)
	}

	var cred *unix.Ucred
	var credErr error

	err = rawConn.Control(func(fd uintptr) {
		cred, credErr = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED) // #nosec G115 -: fd always fits in int
	})
	if err != nil {
		return 0, 0, fmt.Errorf("failed to control socket: %w", err)
	}
	if credErr != nil {
		return 0, 0, fmt.Errorf("failed to get peer credentials: %w", credErr)
	}

	// Validate: allow root (uid 0) or members of nftban group
	if cred.Uid == 0 {
		// Root is always allowed
		return cred.Uid, cred.Gid, nil
	}

	// Check if caller's primary group is nftban
	if nftbanGroupGID >= 0 && int(cred.Gid) == nftbanGroupGID {
		return cred.Uid, cred.Gid, nil
	}

	// Check supplementary groups - lookup user and check group membership
	u, err := user.LookupId(strconv.Itoa(int(cred.Uid)))
	if err == nil {
		groups, err := u.GroupIds()
		if err == nil {
			for _, gidStr := range groups {
				if gid, _ := strconv.Atoi(gidStr); nftbanGroupGID >= 0 && gid == nftbanGroupGID {
					return cred.Uid, cred.Gid, nil
				}
			}
		}
	}

	return cred.Uid, cred.Gid, fmt.Errorf("unauthorized: uid=%d gid=%d is not root and not in nftban group", cred.Uid, cred.Gid)
}

// acceptSocketConnections handles incoming socket connections
func (d *Daemon) acceptSocketConnections() {
	// Signal that the accept loop reached its serving state (once). startSocket
	// blocks on this before marking ipc_accepting, so a bound-but-not-serving
	// socket is never reported as accepting.
	if d.acceptReady != nil {
		d.acceptReadyOnce.Do(func() { close(d.acceptReady) })
	}
	for {
		conn, err := d.socketLn.Accept()
		acceptTime := time.Now()
		if err != nil {
			// v1.19.21 FIX: Suppress shutdown errors
			// Check for closed listener (graceful shutdown) or context cancellation
			if errors.Is(err, net.ErrClosed) {
				return // graceful shutdown - listener closed
			}
			select {
			case <-d.ctx.Done():
				return // graceful shutdown - context cancelled
			default:
				log.Printf("Socket accept error: %v", err)
				continue
			}
		}

		// Rate limit: acquire semaphore slot (non-blocking check first)
		select {
		case d.connSem <- struct{}{}:
			// Got a slot - record wait time and update metrics
			waitTime := time.Since(acceptTime).Seconds()
			metrics.RecordIPCConnectionWait(waitTime)

			// Track active connections
			active := atomic.AddInt64(&d.activeConns, 1)
			metrics.SetIPCConnectionsActive(int(active))
			metrics.SetIPCSemaphoreAvailable(MaxConcurrentIPCConns - int(active))

			// Track peak connections
			d.activeConnsMu.Lock()
			if active > d.peakConns {
				d.peakConns = active
				metrics.SetIPCConnectionsPeak(int(active))
			}
			d.activeConnsMu.Unlock()

			// Handle connection
			go func(c net.Conn) {
				defer func() {
					<-d.connSem // Release slot
					newActive := atomic.AddInt64(&d.activeConns, -1)
					metrics.SetIPCConnectionsActive(int(newActive))
					metrics.SetIPCSemaphoreAvailable(MaxConcurrentIPCConns - int(newActive))
				}()
				d.handleSocketConnection(c)
			}(conn)
		default:
			// At capacity, reject connection and record metric
			metrics.RecordIPCRejection("at_capacity")
			log.Printf("IPC rate limit: rejecting connection (max %d concurrent, peak %d)", MaxConcurrentIPCConns, atomic.LoadInt64(&d.peakConns))
			conn.Close()
		}
	}
}

// handleSocketConnection processes a single socket connection
func (d *Daemon) handleSocketConnection(conn net.Conn) {
	defer conn.Close()

	// Set timeout from config (default 300s)
	conn.SetDeadline(time.Now().Add(getIPCSocketTimeout()))

	// SECURITY: Validate peer credentials via SO_PEERCRED
	// Defense-in-depth: socket permissions (0660 root:nftban) + credential check
	uid, gid, err := validatePeerCredentials(conn)
	if err != nil {
		metrics.RecordIPCRejection("auth_failed")
		log.Printf("Socket auth rejected: %v", err)
		d.writeSocketResponse(conn, SocketResponse{
			Success: false,
			Error:   "unauthorized: not root or member of nftban group",
		})
		return
	}
	_ = gid

	// Read request (limit to 1 MB to prevent DoS via oversized payloads)
	decoder := json.NewDecoder(io.LimitReader(conn, 1<<20))
	var req SocketRequest
	if err := decoder.Decode(&req); err != nil {
		metrics.RecordIPCRejection("read_error")
		d.writeSocketResponse(conn, SocketResponse{
			Success: false,
			Error:   "invalid request: " + err.Error(),
		})
		return
	}

	// v1.236 + v1.241 rows 1006/1007: every admitted peer has a role from SO_PEERCRED
	// (daemon_ipc_authz.go): root = all; service account = read + sync; suricata = none;
	// NFTBan user = read + the write methods a supported CLI command sends.
	role := peerRole(uid)
	if !rolePermits(role, req.Method) {
		reason := "role_method"
		if role == roleService {
			reason = "service_account_method"
		}
		metrics.RecordIPCRejection(reason)
		log.Printf("IPC refused: method=%s is not permitted for role %s (uid=%d)", req.Method, role, uid)
		d.writeSocketResponse(conn, SocketResponse{
			Success: false,
			Error:   "refused: method " + req.Method + " is not permitted for role " + string(role),
		})
		return
	}
	// v1.241 row 1006: the NFTBan user may not remove whitelist entries (root unchanged).
	if msg := roleRequestRefusal(role, req.Method, req.Params); msg != "" {
		metrics.RecordIPCRejection("role_method")
		log.Printf("IPC refused: %s (role %s, uid=%d)", msg, role, uid)
		d.writeSocketResponse(conn, SocketResponse{Success: false, Error: msg})
		return
	}

	// Handle request with timing and per-method metrics
	start := time.Now()
	resp := d.handleSocketRequest(req)
	latencySec := time.Since(start).Seconds()
	latencyNs := time.Since(start).Nanoseconds()

	// Record both old-style stats and new Prometheus metrics
	d.stats.RecordIPCRequest(latencyNs, resp.Success)
	metrics.RecordIPCRequest(req.Method, resp.Success, latencySec)

	// Who changed what: an operator's change is recorded with the uid the kernel reports.
	if line := operatorAuditLine(role, uid, req, resp.Success); line != "" {
		log.Print(line)
	}

	// Log slow requests for investigation
	if latencySec > 0.5 {
		log.Printf("IPC slow request: method=%s latency=%.3fs success=%v", req.Method, latencySec, resp.Success)
	}

	d.writeSocketResponse(conn, resp)
}

// writeSocketResponse sends a response to the socket
func (d *Daemon) writeSocketResponse(conn net.Conn, resp SocketResponse) {
	encoder := json.NewEncoder(conn)
	encoder.Encode(resp)
}
