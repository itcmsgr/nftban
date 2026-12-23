// SPDX-License-Identifier: MPL-2.0
package main

import (
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/state"
)

// hostWithoutTables is a host whose installer stopped at SWITCH_COMPLETE and whose NFTBan tables
// were removed afterwards. In-memory mock: no nft command runs.
func hostWithoutTables(t *testing.T) *recoveryHost {
	t.Helper()
	h := newRecoveryHost(t)
	if sf, _, out := h.runTransaction(t); sf.State != state.StateCommitted {
		t.Fatalf("setup: state = %s\n%s", sf.State, out)
	}
	rec := state.NewStateFile(h.dir)
	if err := rec.Read(); err != nil {
		t.Fatal(err)
	}
	rec.State = state.StateSwitchComplete
	if err := rec.WriteAtomic(); err != nil {
		t.Fatal(err)
	}
	delete(h.m.NftTables, "ip:nftban")
	delete(h.m.NftTables, "ip6:nftban")
	rebuild := h.m.RunHook
	h.m.RunHook = func(name string, args []string) (executor.Result, bool) {
		if name == "nft" && strings.Join(args, " ") == "list chain ip nftban input" && !h.m.NftTables["ip:nftban"] {
			return executor.Result{ExitCode: 1}, true
		}
		r, ok := rebuild(name, args)
		if ok && r.ExitCode == 0 {
			h.m.NftTables["ip:nftban"], h.m.NftTables["ip6:nftban"] = true, true
		}
		return r, ok
	}
	return h
}

// A run that ends without the NFTBan tables must say so and name the command that loads them.
func TestReport_RulesNotLoaded_NamesTheRebuild(t *testing.T) {
	h := hostWithoutTables(t)
	sf := state.NewStateFile(h.dir)
	_ = sf.Read()
	sf.State = state.StateDegraded
	if err := sf.WriteAtomic(); err != nil {
		t.Fatal(err)
	}
	h.cfg.recordedVersion = ""
	_, rc, out := h.runRepairMechanism(t)
	if rc != state.ExitDegraded {
		t.Fatalf("rc = %d, want %d\n%s", rc, state.ExitDegraded, out)
	}
	for _, want := range []string{"rules are not loaded", "Load the rules: nftban firewall rebuild"} {
		if !strings.Contains(out, want) {
			t.Errorf("report does not contain %q\n%s", want, out)
		}
	}
	for _, bad := range []string{"completed with warnings", "To fix: /usr/lib/nftban/bin/nftban-installer --repair"} {
		if strings.Contains(out, bad) {
			t.Errorf("report still says %q", bad)
		}
	}
}

// Another DEGRADED result keeps its text.
func TestRulesMissing(t *testing.T) {
	if rulesMissing([]string{"ssh_in_set", "whitelist_convergence_ok"}) {
		t.Error("no table assertion failed, want false")
	}
	for _, n := range []string{"nftban_table_ip", "nftban_table_ip6", "nftban_input_chain"} {
		if !rulesMissing([]string{"ssh_in_set", n}) {
			t.Errorf("%s: want true", n)
		}
	}
}
