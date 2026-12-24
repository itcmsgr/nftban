// =============================================================================
// NFTBan v1.236 - upgrade handover: stop only a daemon whose binary was replaced
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-services-quiesce-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-10-23"
// meta:description="QuiesceReplacedDaemon stops nftband (socket, then service) only when its /proc/<pid>/exe is '(deleted)'; leaves a current-binary daemon and an inactive one alone"
// meta:inventory.files="internal/installer/services/quiesce_v1236_test.go"
// meta:inventory.privileges="none"
// =============================================================================
package services

import (
	"errors"
	"slices"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
)

func quiesceMock(active bool, exe string) *executor.MockExecutor {
	m := executor.NewMockExecutor()
	m.Services["nftband.service"] = active
	m.Services["nftband.socket"] = active
	m.RunResults["systemctl:show:-p:MainPID:--value:nftband.service"] = executor.Result{Stdout: "4242\n"}
	m.RunResults["readlink:/proc/4242/exe"] = executor.Result{Stdout: exe + "\n"}
	return m
}

func TestQuiesceStopsReplacedBinary(t *testing.T) {
	m := quiesceMock(true, "/usr/lib/nftban/bin/nftband (deleted)")
	if stopped, _ := QuiesceReplacedDaemon(m, newTestLogger()); !stopped {
		t.Fatal("a daemon running a replaced binary must be stopped before the rebuild")
	}
	if m.ServiceActive("nftband.service") || m.ServiceActive("nftband.socket") {
		t.Fatal("service and socket must both be stopped")
	}
}

func TestQuiesceLeavesCurrentBinaryRunning(t *testing.T) {
	m := quiesceMock(true, "/usr/lib/nftban/bin/nftband")
	if stopped, _ := QuiesceReplacedDaemon(m, newTestLogger()); stopped {
		t.Fatal("a daemon running the installed binary takes the boundary and must be left running")
	}
	if !m.ServiceActive("nftband.service") {
		t.Fatal("the current daemon was stopped")
	}
}

func TestQuiesceInactiveIsNoop(t *testing.T) {
	m := quiesceMock(false, "/usr/lib/nftban/bin/nftband (deleted)")
	if stopped, _ := QuiesceReplacedDaemon(m, newTestLogger()); stopped {
		t.Fatal("nothing to stop when the daemon is not active")
	}
}

// v1.242 UPDATE-12: the exporter holds the stop of the daemon back, so its timer and the exporter
// are stopped first; restore starts what was active before and nothing else.
func TestQuiesceStopsExporterFirstAndRestores(t *testing.T) {
	for _, timerActive := range []bool{true, false} {
		m := quiesceMock(true, "/usr/lib/nftban/bin/nftband (deleted)")
		m.Services[ExporterTimer] = timerActive
		stopped, restore := QuiesceReplacedDaemon(m, newTestLogger())
		if !stopped || m.ServiceActive(ExporterTimer) {
			t.Fatalf("daemon stopped=%t, exporter timer active=%t", stopped, m.ServiceActive(ExporterTimer))
		}
		var stops []string
		for _, c := range m.Commands {
			if c.Name == "systemctl" && len(c.Args) == 2 && c.Args[0] == "stop" {
				stops = append(stops, c.Args[1])
			}
		}
		want := []string{ExporterTimer, ExporterService, "nftband.socket", "nftband.service"}
		if !slices.Equal(stops, want) {
			t.Fatalf("stop order %v, want %v", stops, want)
		}
		restore()
		if !m.ServiceActive("nftband.socket") || !m.ServiceActive("nftband.service") {
			t.Fatal("the daemon was active before and must be started again")
		}
		if m.ServiceActive(ExporterTimer) != timerActive {
			t.Fatalf("exporter timer active=%t after restore, was %t before", m.ServiceActive(ExporterTimer), timerActive)
		}
	}
}

type stopFails struct{ *executor.MockExecutor }

func (s stopFails) ServiceStop(unit string) error {
	if unit == "nftband.service" {
		return errors.New("stop timed out")
	}
	return s.MockExecutor.ServiceStop(unit)
}

// A failed step: the daemon could not be stopped. The socket and the timer that were stopped
// before it must still be started again.
func TestQuiesceFailedStopIsRestored(t *testing.T) {
	m := quiesceMock(true, "/usr/lib/nftban/bin/nftband (deleted)")
	m.Services[ExporterTimer] = true
	stopped, restore := QuiesceReplacedDaemon(stopFails{m}, newTestLogger())
	if stopped || m.ServiceActive("nftband.socket") || m.ServiceActive(ExporterTimer) {
		t.Fatalf("fixture: stopped=%t", stopped)
	}
	restore()
	if !m.ServiceActive("nftband.socket") || !m.ServiceActive(ExporterTimer) {
		t.Fatal("socket and exporter timer were active before and must be started again")
	}
}
