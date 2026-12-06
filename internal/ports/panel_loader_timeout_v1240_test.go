// =============================================================================
// NFTBan v1.240 - a hung panel config cannot hold the sync mutex forever
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="panel_loader_timeout_v1240_test"
// meta:type="test"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-06"
// meta:description="RISK-PANEL-CONFIG-BASH-NO-TIMEOUT-UNDER-SYNCMUTEX: the daemon full sync holds syncMutex while LoadAllPorts sources every enabled panel config with bash. A panel config that never returns used to hold the mutex forever. The test holds a stand-in mutex around LoadAllPorts (the sync's order), with a panel config that sleeps in a child process; a second goroutine must get the mutex within a watchdog, LoadAllPorts must fail with ErrPanelConfigTimeout (never a port set without that panel), and a normal panel config must still load (positive control). Temp files only; no host state, no nft."
// meta:input="None"
// meta:output="Test exit code"
// meta:depends="testing,os,path/filepath,sync,time,errors"
// meta:inventory.files=""
// meta:inventory.binaries="bash,sleep"
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package ports

import (
	"errors"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

// writePanelFixture writes a directadmin panel config with body and enables it.
func writePanelFixture(t *testing.T, body string) string {
	t.Helper()
	cfgDir := t.TempDir()
	pdir := filepath.Join(cfgDir, "conf.d", "panels", "directadmin")
	if err := os.MkdirAll(pdir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(pdir, "main.conf"), []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
	state := filepath.Join(cfgDir, "enabled.conf")
	if err := os.WriteFile(state, []byte("directadmin=enabled\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	old := PanelStateFile
	PanelStateFile = state
	t.Cleanup(func() { PanelStateFile = old })
	return cfgDir
}

func TestPanelConfigHang_ReleasesSyncMutex_v1240(t *testing.T) {
	old := panelConfigSourceTimeout
	panelConfigSourceTimeout = 300 * time.Millisecond
	t.Cleanup(func() { panelConfigSourceTimeout = old })

	// The sleep runs as a child of bash and keeps stdout open: killing only bash would not end Output().
	cfgDir := writePanelFixture(t, "NFTBAN_DIRECTADMIN_TCP_IN=2222\nsleep 300\n")

	var syncMutex sync.Mutex // stand-in for the daemon's syncMutex
	held := make(chan struct{})
	type res struct {
		cfg *PortConfig
		err error
		dur time.Duration
	}
	loadDone := make(chan res, 1)
	go func() {
		syncMutex.Lock()
		close(held)
		start := time.Now()
		c, err := LoadAllPorts(cfgDir)
		d := time.Since(start)
		syncMutex.Unlock()
		loadDone <- res{c, err, d}
	}()
	<-held
	if syncMutex.TryLock() {
		t.Fatal("non-vacuity: the loader goroutine must hold the mutex before the second sync waits")
	}

	second := make(chan struct{})
	go func() {
		syncMutex.Lock()
		close(second) // signalled while holding the mutex
		syncMutex.Unlock()
	}()

	select {
	case <-second:
	case <-time.After(20 * time.Second):
		t.Fatal("a second sync is still waiting for syncMutex after 20s: LoadAllPorts did not return (unbounded panel config read)")
	}

	r := <-loadDone
	if !errors.Is(r.err, ErrPanelConfigTimeout) {
		t.Fatalf("hung panel config: want ErrPanelConfigTimeout, got cfg=%v err=%v", r.cfg, r.err)
	}
	if r.cfg != nil {
		t.Fatalf("hung panel config must not yield a port set (it would omit the panel's ports): %+v", r.cfg)
	}
	if r.dur < panelConfigSourceTimeout {
		t.Fatalf("non-vacuity: returned in %v, before the %v deadline: the config did not hang", r.dur, panelConfigSourceTimeout)
	}
	if r.dur > 5*time.Second {
		t.Fatalf("returned after %v: the sleeping child was not killed with the shell", r.dur)
	}
}

func TestPanelConfigNormal_StillLoads_v1240(t *testing.T) {
	cfgDir := writePanelFixture(t, "NFTBAN_DIRECTADMIN_TCP_IN=2222,2087\nNFTBAN_DIRECTADMIN_UDP_IN=53\n")
	cfg, err := LoadPanelConfig(cfgDir, "directadmin")
	if err != nil {
		t.Fatalf("normal panel config: %v", err)
	}
	if len(cfg.TCPIn) != 2 || cfg.TCPIn[0] != 2222 || cfg.TCPIn[1] != 2087 {
		t.Fatalf("TCPIn = %v, want [2222 2087]", cfg.TCPIn)
	}
	if len(cfg.UDPIn) != 1 || cfg.UDPIn[0] != 53 {
		t.Fatalf("UDPIn = %v, want [53]", cfg.UDPIn)
	}
	all, err := LoadAllPorts(cfgDir)
	if err != nil || all == nil {
		t.Fatalf("LoadAllPorts on a normal panel config: cfg=%v err=%v", all, err)
	}
}
