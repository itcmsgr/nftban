// SPDX-License-Identifier: MPL-2.0
package main

import (
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/internal/installer/switchop"
)

// An update whose installer step did not run leaves the record of the version before. --repair,
// which nftban status names for it, must rebuild; before v1.241 it answered "already COMMITTED".
func TestRepair_RecordOfAnotherVersion_RunsTheWholeStep(t *testing.T) {
	for _, st := range []state.InstallState{state.StateCommitted, state.StateDegraded} {
		t.Run(string(st), func(t *testing.T) {
			h := newRecoveryHost(t)
			sf, _, out := h.runTransaction(t)
			if sf.State != state.StateCommitted {
				t.Fatalf("setup: state = %s\n%s", sf.State, out)
			}
			rec := state.NewStateFile(h.dir)
			if err := rec.Read(); err != nil {
				t.Fatal(err)
			}
			rec.State = st
			if err := rec.WriteAtomic(); err != nil {
				t.Fatal(err)
			}
			gen := func() string { return string(h.m.Files[switchop.ConvergenceGenerationPath]) }

			before := gen()
			h.cfg.recordedVersion = "0.0.1"
			sf, rc, out := h.runRepairMechanism(t)
			if sf.State != state.StateCommitted || rc != state.ExitCommitted {
				t.Fatalf("other version: state = %s rc = %d\n%s", sf.State, rc, out)
			}
			if gen() == before {
				t.Errorf("other version: no rebuild ran\n%s", out)
			}

			before = gen()
			h.cfg.recordedVersion = sf.Version
			if _, rc, out = h.runRepairMechanism(t); rc != state.ExitCommitted || gen() != before {
				t.Errorf("same version: rc = %d, rebuild = %v, want a no-op\n%s", rc, gen() != before, out)
			}
		})
	}
}
