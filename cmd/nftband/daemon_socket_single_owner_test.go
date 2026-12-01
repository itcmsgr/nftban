// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>

package main

// v1.239 (BUG-DOWNGRADE-OLD-BINARY-IGNORES-AUTHORITY-CHECK-SECOND-DAEMON-DELETES-SOCKET):
// a second nftband must never remove or replace a live daemon's control socket.
// Hermetic: temp socket dir, no systemd, no /run/nftban, no firewall.

import (
	"context"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func newSocketTestDaemon(t *testing.T, sockPath string) *Daemon {
	t.Helper()
	orig := daemonSocketPath
	daemonSocketPath = func() string { return sockPath }
	t.Cleanup(func() { daemonSocketPath = orig })
	d := &Daemon{
		connSem:   make(chan struct{}, MaxConcurrentIPCConns),
		lifecycle: newStartupLifecycle(os.Getpid()),
	}
	d.ctx, d.cancel = context.WithCancel(context.Background())
	t.Cleanup(func() {
		d.cancel()
		if d.socketLn != nil {
			_ = d.socketLn.Close()
		}
	})
	return d
}

// A live listener holds the socket → the second start refuses and the live
// listener (the same one, not a replacement) still receives connections.
func TestSecondDaemonRefusesLiveSocket(t *testing.T) {
	sock := filepath.Join(t.TempDir(), "nftband.sock")
	live, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatalf("live listener: %v", err)
	}
	defer live.Close()

	d := newSocketTestDaemon(t, sock)
	if err := d.startSocket(); err == nil {
		t.Fatalf("second start succeeded on a live socket (live socket replaced)")
	}
	if d.socketLn != nil {
		t.Fatalf("second start bound a listener on the live path")
	}

	accepted := make(chan struct{})
	go func() {
		if c, aerr := live.Accept(); aerr == nil {
			_ = c.Close()
			close(accepted)
		}
	}()
	c, err := net.DialTimeout("unix", sock, time.Second)
	if err != nil {
		t.Fatalf("live socket not connectable after refused start: %v", err)
	}
	_ = c.Close()
	select {
	case <-accepted:
	case <-time.After(2 * time.Second):
		t.Fatalf("connection did not reach the ORIGINAL live listener")
	}
}

// A stale socket file (no listener) → cleaned and replaced; the new socket serves.
func TestStaleSocketIsReplaced(t *testing.T) {
	sock := filepath.Join(t.TempDir(), "nftband.sock")
	old, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatalf("listener: %v", err)
	}
	old.(*net.UnixListener).SetUnlinkOnClose(false)
	_ = old.Close()
	if _, err := os.Stat(sock); err != nil {
		t.Fatalf("stale socket file missing: %v", err)
	}

	d := newSocketTestDaemon(t, sock)
	if err := d.startSocket(); err != nil {
		t.Fatalf("start over a stale socket failed: %v", err)
	}
	c, err := net.DialTimeout("unix", sock, time.Second)
	if err != nil {
		t.Fatalf("new socket not connectable: %v", err)
	}
	_ = c.Close()
}

// The probe itself: an absent path (or absent parent dir) is free, not stale.
func TestCheckSocketPathFree(t *testing.T) {
	dir := t.TempDir()
	if stale, err := checkSocketPathFree(filepath.Join(dir, "absent.sock")); err != nil || stale {
		t.Fatalf("absent path: stale=%v err=%v, want free", stale, err)
	}
	if _, err := checkSocketPathFree(filepath.Join(dir, "nodir", "x.sock")); err != nil {
		t.Fatalf("missing parent dir: %v, want free", err)
	}
}
