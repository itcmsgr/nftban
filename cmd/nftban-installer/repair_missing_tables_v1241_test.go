// SPDX-License-Identifier: MPL-2.0
package main

import (
	"context"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/internal/installer/switchop"
)

// kernelHost is a completed install whose kernel the test then changes. In-memory mock: no nft
// command runs. A rebuild puts both tables and the input chains back.
type kernelHost struct {
	*recoveryHost
	noChain    string // family whose input chain is missing
	unreadable bool   // every nft query fails
}

func newKernelHost(t *testing.T, st state.InstallState) *kernelHost {
	t.Helper()
	h := &kernelHost{recoveryHost: newRecoveryHost(t)}
	if sf, _, out := h.runTransaction(t); sf.State != state.StateCommitted {
		t.Fatalf("setup: state = %s\n%s", sf.State, out)
	}
	h.record(t, st)
	rebuild := h.m.RunHook
	h.m.RunHook = func(name string, args []string) (executor.Result, bool) {
		if name == "nft" && h.unreadable {
			return executor.Result{ExitCode: 1, Stderr: "Operation not permitted"}, true
		}
		if name == "nft" && len(args) == 5 && args[1] == "chain" && args[4] == "input" &&
			(h.noChain == args[2] || !h.m.NftTables[args[2]+":nftban"]) {
			return executor.Result{ExitCode: 1}, true
		}
		r, ok := rebuild(name, args)
		if ok && r.ExitCode == 0 {
			h.m.NftTables["ip:nftban"], h.m.NftTables["ip6:nftban"], h.noChain = true, true, ""
		}
		return r, ok
	}
	return h
}

func (h *kernelHost) record(t *testing.T, st state.InstallState) {
	t.Helper()
	rec := state.NewStateFile(h.dir)
	if err := rec.Read(); err != nil {
		t.Fatal(err)
	}
	rec.State = st
	if err := rec.WriteAtomic(); err != nil {
		t.Fatal(err)
	}
}

func (h *kernelHost) dropTables() {
	delete(h.m.NftTables, "ip:nftban")
	delete(h.m.NftTables, "ip6:nftban")
}

func (h *kernelHost) generation() string {
	return string(h.m.Files[switchop.ConvergenceGenerationPath])
}

// mustNotSucceed checks the exit code and that no line claims a success.
func mustNotSucceed(t *testing.T, rc int, out string, want ...string) {
	t.Helper()
	if rc == state.ExitCommitted {
		t.Errorf("rc = 0 without protection")
	}
	for _, bad := range []string{"nothing to repair", "State: COMMITTED", "completed (state", "completed with warnings"} {
		if strings.Contains(out, bad) {
			t.Errorf("output says %q", bad)
		}
	}
	for _, w := range want {
		if !strings.Contains(out, w) {
			t.Errorf("output does not contain %q", w)
		}
	}
	if t.Failed() {
		t.Logf("rc = %d\n%s", rc, out)
	}
}

func TestRepair_HealthyCommitted_ChangesNothing(t *testing.T) {
	h := newKernelHost(t, state.StateCommitted)
	before, n := h.generation(), len(h.m.Commands)
	sf, rc, out := h.runRepairMechanism(t)
	if rc != state.ExitCommitted || sf.State != state.StateCommitted || !strings.Contains(out, "nothing to repair") {
		t.Fatalf("rc = %d state = %s\n%s", rc, sf.State, out)
	}
	if h.generation() != before {
		t.Error("a rebuild ran")
	}
	for _, c := range h.m.Commands[n:] {
		if s := strings.Join(append([]string{c.Name}, c.Args...), " "); strings.HasPrefix(s, "nft ") && !strings.HasPrefix(s, "nft list ") {
			t.Errorf("the kernel was changed: %s", s)
		}
	}
}

func TestRepair_LostRules_AreLoaded(t *testing.T) {
	for _, st := range []state.InstallState{state.StateCommitted, state.StateSwitchComplete, state.StateDegraded} {
		for name, lose := range map[string]func(*kernelHost){
			"both tables": func(h *kernelHost) { h.dropTables() },
			"only ip":     func(h *kernelHost) { delete(h.m.NftTables, "ip:nftban") },
			"only ip6":    func(h *kernelHost) { delete(h.m.NftTables, "ip6:nftban") },
			"ip chain":    func(h *kernelHost) { h.noChain = "ip" },
			"ip6 chain":   func(h *kernelHost) { h.noChain = "ip6" },
		} {
			t.Run(string(st)+"/"+name, func(t *testing.T) {
				h := newKernelHost(t, st)
				lose(h)
				before := h.generation()
				sf, rc, out := h.runRepairMechanism(t)
				if rc != state.ExitCommitted || sf.State != state.StateCommitted || readRules(h.m) != rulesPresent || h.generation() == before {
					t.Fatalf("rc = %d state = %s rules = %d\n%s", rc, sf.State, readRules(h.m), out)
				}
			})
		}
	}
}

func TestRepair_RulesNotLoaded_IsNoSuccess(t *testing.T) {
	for _, st := range []state.InstallState{state.StateCommitted, state.StateSwitchComplete, state.StateDegraded} {
		t.Run(string(st)+"/service stopped", func(t *testing.T) {
			h := newKernelHost(t, st)
			h.dropTables()
			h.m.Services["nftables"] = false
			before := h.generation()
			_, rc, out := h.runRepairMechanism(t)
			mustNotSucceed(t, rc, out, "rules are not loaded", "nftables.service is not active", "nftban nftables start")
			if h.generation() != before || h.m.Services["nftables"] {
				t.Error("the firewall was started")
			}
		})
		t.Run(string(st)+"/kernel unreadable", func(t *testing.T) {
			h := newKernelHost(t, st)
			h.unreadable = true
			before := h.generation()
			_, rc, out := h.runRepairMechanism(t)
			mustNotSucceed(t, rc, out, "could not be read", "nft list tables")
			if h.generation() != before {
				t.Error("a rebuild ran without a readable kernel")
			}
		})
		t.Run(string(st)+"/detect fails", func(t *testing.T) {
			h := newKernelHost(t, st)
			h.dropTables()
			t.Setenv("NFTBAN_MIN_DISK_FREE_MB", "999999999999")
			_, rc, out := h.runRepairMechanism(t)
			mustNotSucceed(t, rc, out, "rules are not loaded", "Load the rules: nftban firewall rebuild")
		})
		t.Run(string(st)+"/another firewall is active", func(t *testing.T) {
			h := newKernelHost(t, st)
			h.dropTables()
			h.m.Services["firewalld.service"] = true
			before := h.generation()
			_, rc, out := h.runRepairMechanism(t)
			mustNotSucceed(t, rc, out, "rules are not loaded", "NFTBan does not change it", "resolve the firewall conflict manually")
			if h.generation() != before || !h.m.Services["firewalld.service"] {
				t.Error("the other firewall was taken over")
			}
		})
	}
}

// Beside an active UFW the repair stops, also with the variable of earlier versions.
func TestRepair_LostRules_TakeoverNotGranted(t *testing.T) {
	for name, approve := range map[string]string{"refused": "", "old variable": "1"} {
		t.Run(name, func(t *testing.T) {
			h := newKernelHost(t, state.StateCommitted)
			rec := state.NewStateFile(h.dir)
			_ = rec.Read()
			rec.Authority = "ABORT"
			if err := rec.WriteAtomic(); err != nil {
				t.Fatal(err)
			}
			h.dropTables()
			h.m.Services["ufw.service"] = true
			h.m.Files["/etc/ufw/ufw.conf"] = []byte("ENABLED=yes\n")
			if approve != "" {
				h.m.Env["NFTBAN_TAKEOVER"] = approve
			}
			before := h.generation()
			sf, rc, out := h.runRepairMechanism(t)
			mustNotSucceed(t, rc, out)
			if rc != state.ExitAborted || sf.State != state.StateFailedAbort || h.generation() != before {
				t.Errorf("rc = %d state = %s rebuild = %v\n%s", rc, sf.State, h.generation() != before, out)
			}
		})
	}
}

func TestRepair_OffByChoice(t *testing.T) {
	for _, st := range []state.InstallState{state.StateCommitted, state.StateSwitchComplete} {
		t.Run(string(st), func(t *testing.T) {
			h := newKernelHost(t, st)
			h.dropTables()
			h.m.Files["/etc/nftban/conf.d/services.conf.local"] = []byte("NFTBAN_ENABLED=\"false\"\n")
			before := h.generation()
			_, rc, out := h.runRepairMechanism(t)
			mustNotSucceed(t, rc, out, "off by choice", "does not protect", "nftban enable")
			if h.generation() != before || h.m.NftTables["ip:nftban"] {
				t.Error("the firewall was turned on")
			}
		})
	}
}

func TestRevalidate_Committed_ReadsTheKernel(t *testing.T) {
	run := func(h *kernelHost) int {
		globalPhaseData = phaseData{}
		log := logging.New(filepath.Join(h.dir, "rv.log"), false)
		defer log.Close()
		sf := state.NewStateFile(h.dir)
		_ = sf.Read()
		return runRevalidate(context.Background(), h.m, sf, h.cfg, log)
	}
	h := newKernelHost(t, state.StateCommitted)
	if rc := run(h); rc != state.ExitCommitted {
		t.Errorf("healthy: rc = %d", rc)
	}
	h.noChain = "ip6"
	if rc := run(h); rc != state.ExitDegraded {
		t.Errorf("ip6 input chain missing: rc = %d, want %d", rc, state.ExitDegraded)
	}
	h.record(t, state.StateCommitted)
	h.noChain, h.unreadable = "", true
	if rc := run(h); rc != state.ExitDegraded {
		t.Errorf("kernel unreadable: rc = %d, want %d", rc, state.ExitDegraded)
	}
	h.record(t, state.StateCommitted)
	h.m.Files["/etc/nftban/conf.d/services.conf.local"] = []byte("NFTBAN_ENABLED=\"false\"\n")
	if rc := run(h); rc != state.ExitRefused {
		t.Errorf("off by choice: rc = %d, want %d", rc, state.ExitRefused)
	}
}
