// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

// v1.239.1 S2 case 2: a manually started nftband must never remove, at its exit,
// a control socket that another listener now owns at the same path (systemd
// re-created /run/nftban/nftband.sock for nftband.socket while the manual daemon
// ran). Its own socket is still removed at exit.
// Hermetic: temp socket dir, no systemd, no /run/nftban, no firewall.

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/stats"
)

func sockInode(t *testing.T, path string) uint64 {
	t.Helper()
	fi, err := os.Lstat(path)
	if err != nil {
		t.Fatalf("lstat %s: %v", path, err)
	}
	return fi.Sys().(*syscall.Stat_t).Ino
}

// startServingDaemon runs a second Daemon accept loop on an externally created
// listener, the way the systemd-activated service receives nftband.socket's fd.
func startServingDaemon(t *testing.T, ln net.Listener) *Daemon {
	t.Helper()
	d := &Daemon{
		stats:       stats.NewCollector(stats.DefaultConfig()),
		connSem:     make(chan struct{}, MaxConcurrentIPCConns),
		lifecycle:   newStartupLifecycle(os.Getpid()),
		socketLn:    ln,
		acceptReady: make(chan struct{}),
	}
	d.ctx, d.cancel = context.WithCancel(context.Background())
	t.Cleanup(func() { d.cancel(); _ = ln.Close() })
	if err := d.launchAcceptAndWait(); err != nil {
		t.Fatalf("serving daemon: %v", err)
	}
	return d
}

// pingOver sends one real IPC request (method "ping") over the socket path and
// returns the daemon's decoded response.
func pingOver(t *testing.T, path string) SocketResponse {
	t.Helper()
	c, err := net.DialTimeout("unix", path, time.Second)
	if err != nil {
		t.Fatalf("IPC connect to %s failed: %v", path, err)
	}
	defer c.Close()
	resp, err := ipcPingExchange(c)
	if err != nil {
		t.Fatalf("%v", err)
	}
	return resp
}

// ipcPingExchange writes a ping request and reads the daemon's one reply.
//
// v1.240 (TEST-NFTBAND-MANUAL-EXIT-FOREIGN-SOCKET-BROKEN-PIPE-FLAKE): for a
// non-root runner the daemon refuses on peer credentials BEFORE it reads the
// request (handleSocketConnection writes the refusal and closes). When that
// close wins the race, the request write fails with EPIPE although the refusal
// is already queued on this end. The reply is what proves the round trip, so a
// failed write is reported only when no reply can be read either.
func ipcPingExchange(c net.Conn) (SocketResponse, error) {
	_ = c.SetDeadline(time.Now().Add(5 * time.Second))
	werr := json.NewEncoder(c).Encode(SocketRequest{Method: "ping"})
	var resp SocketResponse
	if rerr := json.NewDecoder(c).Decode(&resp); rerr != nil {
		if werr != nil {
			return resp, fmt.Errorf("IPC write: %v; IPC read: %v", werr, rerr)
		}
		return resp, fmt.Errorf("IPC read: %v", rerr)
	}
	return resp, nil
}

// Deterministic form of the CI flake: the peer writes its refusal and closes
// before the request is written. The write gets EPIPE; the queued refusal must
// still be returned. Before v1.240 the write error alone failed the test.
func TestIPCPingExchangeReadsReplyAfterPeerClosed(t *testing.T) {
	sock := filepath.Join(t.TempDir(), "refuse.sock")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	closed := make(chan struct{})
	go func() {
		defer close(closed)
		s, aerr := ln.Accept()
		if aerr != nil {
			return
		}
		_ = json.NewEncoder(s).Encode(SocketResponse{Success: false, Error: "unauthorized: not root or member of nftban group"})
		_ = s.Close()
	}()
	c, err := net.DialTimeout("unix", sock, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	<-closed // the peer has replied and closed before anything is written
	resp, err := ipcPingExchange(c)
	if err != nil {
		t.Fatalf("refusal not read after the peer closed: %v", err)
	}
	if resp.Error == "" {
		t.Fatalf("want the queued refusal, got %+v", resp)
	}
}

func requirePong(t *testing.T, resp SocketResponse) {
	t.Helper()
	if os.Geteuid() != 0 {
		// Non-root runner (not in group nftban): the daemon still answered the
		// request (peer-credential refusal), which proves the round trip.
		if resp.Error == "" && !resp.Success {
			t.Fatalf("no daemon answer: %+v", resp)
		}
		return
	}
	if !resp.Success || resp.Data != "pong" {
		t.Fatalf("ping response = %+v, want success pong", resp)
	}
}

// The S2(2) sequence: manual daemon A binds the path; the service socket is then
// created at the same path (old file unlinked, new socket bound) and served by
// daemon B; A exits. The path must still be B's socket and a real request served.
func TestManualDaemonExitLeavesForeignSocket(t *testing.T) {
	sock := filepath.Join(t.TempDir(), "nftband.sock")

	a := newSocketTestDaemon(t, sock)
	if err := a.startSocket(); err != nil {
		t.Fatalf("manual daemon start: %v", err)
	}
	inoA := sockInode(t, sock)

	// systemd starting nftband.socket: unlink the existing path, bind a new socket.
	if err := os.Remove(sock); err != nil {
		t.Fatalf("simulate socket unit (unlink): %v", err)
	}
	live, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatalf("simulate socket unit (bind): %v", err)
	}
	inoB := sockInode(t, sock)
	if inoB == inoA {
		t.Fatalf("precondition: service socket reused the manual daemon's inode %d", inoA)
	}
	startServingDaemon(t, live)
	requirePong(t, pingOver(t, sock)) // precondition: B serves before A exits

	// Manual daemon exit: both shutdown paths close the listener (daemon_lifecycle
	// gracefulShutdown + the deferred close in daemon_init).
	_ = a.socketLn.Close()
	_ = a.socketLn.Close()

	if _, err := os.Lstat(sock); err != nil {
		t.Fatalf("manual daemon exit removed the live service socket: %v", err)
	}
	if got := sockInode(t, sock); got != inoB {
		t.Fatalf("socket inode after manual exit = %d, want the service's %d", got, inoB)
	}
	requirePong(t, pingOver(t, sock))
}

// Non-vacuity: a manual daemon that still owns its path removes it at exit.
func TestManualDaemonExitRemovesOwnSocket(t *testing.T) {
	sock := filepath.Join(t.TempDir(), "nftband.sock")
	a := newSocketTestDaemon(t, sock)
	a.stats = stats.NewCollector(stats.DefaultConfig())
	if err := a.startSocket(); err != nil {
		t.Fatalf("manual daemon start: %v", err)
	}
	requirePong(t, pingOver(t, sock))
	_ = a.socketLn.Close()
	if _, err := os.Lstat(sock); !os.IsNotExist(err) {
		t.Fatalf("own socket not removed at exit: lstat err=%v", err)
	}
}

// A path replaced by something that is not our socket (here a regular file) is
// left in place.
func TestManualDaemonExitLeavesReplacedNonSocket(t *testing.T) {
	sock := filepath.Join(t.TempDir(), "nftband.sock")
	a := newSocketTestDaemon(t, sock)
	if err := a.startSocket(); err != nil {
		t.Fatalf("manual daemon start: %v", err)
	}
	if err := os.Remove(sock); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(sock, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	_ = a.socketLn.Close()
	if _, err := os.Lstat(sock); err != nil {
		t.Fatalf("replaced path removed at exit: %v", err)
	}
}
