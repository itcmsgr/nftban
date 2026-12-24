// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// END-TO-END deadline matrix: drives runInstall / runRepair, not a pure function.
//
// The srv3 defect did NOT live inside any single function. It emerged from the
// interaction between the global context, an exempt rebuild, phase-loop ordering,
// terminal-state transitions, repair semantics and the separate update path. Decision
// tests cannot observe that interaction, so these drive the real loop and assert on the
// STATE FILE and the LOG, not only the returned exit code — the incident's whole shape
// was a correct subprocess result converted into an incorrect installer verdict.
//
// TIME IS SCALED, ORDER IS NOT. Waiting 318 real seconds per case would make this suite
// unrunnable. The harness passes runInstall a ctx that stands in for the global budget,
// and a mock rebuild that occupies a scaled duration. What is reproduced is the ORDERING
// and the deadline STATE at each phase boundary, which is what the defect turned on. A
// genuinely slow run is covered separately on lab2/lab4.
//
// v1.239 TEST-INSTALLER-DEADLINE-E2E-120MS-BUDGET-FLAKES-UNDER-RACE-ON-CI: the budget is
// a SIMULATED clock (budgetClockCtx), not the wall clock. Only the mocked rebuild advances
// it, by its scaled duration; Detect, Prepare, Configure and Validate consume no simulated
// time. With a wall-clock 120 ms budget, Detect+Prepare under -race on a loaded runner
// consumed the whole budget before the rebuild ran ("installer deadline expired after phase
// Prepare"; lab4 under a 5% CPU quota: 9/20 runs). The boundary cases now turn only on
// rebuild duration vs budget, which is what they assert. Expiry before any phase is
// still covered (budget 0), and production code is unchanged.
package main

import (
	"context"
	"fmt"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/itcmsgr/nftban/internal/healthresource"
	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/fhs"
	"github.com/itcmsgr/nftban/internal/installer/logging"
	"github.com/itcmsgr/nftban/internal/installer/state"
	"github.com/itcmsgr/nftban/internal/installer/switchop"
	coresafety "github.com/itcmsgr/nftban/internal/safety"
	"github.com/itcmsgr/nftban/pkg/version"
)

// scaled budget: 120ms stands in for the 300s global budget. It is measured on the
// simulated clock of budgetClockCtx, never on the wall clock.
const testBudget = 120 * time.Millisecond

// budgetClockCtx is the installer's global-budget context with an injected clock. It
// expires (Done closed, Err = DeadlineExceeded) once the simulated time consumed reaches
// budget; advance is called only by the rebuild simulation. Deadline reports none: the
// phase loop and the phases read only Err/Done, and a wall-clock deadline here would
// reintroduce the runner-speed dependence. A budget of 0 is expired from the start.
type budgetClockCtx struct {
	context.Context // Value() only; never cancelled
	mu              sync.Mutex
	budget          time.Duration
	elapsed         time.Duration
	done            chan struct{}
	err             error
}

func newBudgetClockCtx(budget time.Duration) *budgetClockCtx {
	c := &budgetClockCtx{Context: context.Background(), budget: budget, done: make(chan struct{})}
	c.advance(0)
	return c
}

// advance consumes d of simulated time and expires the context at the budget.
func (c *budgetClockCtx) advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.elapsed += d
	if c.err == nil && c.elapsed >= c.budget {
		c.err = context.DeadlineExceeded
		close(c.done)
	}
}

func (c *budgetClockCtx) Deadline() (time.Time, bool) { return time.Time{}, false }
func (c *budgetClockCtx) Done() <-chan struct{}       { return c.done }
func (c *budgetClockCtx) Err() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.err
}

// rebuildSim describes how the mocked rebuild behaves.
type rebuildSim struct {
	dur  time.Duration // scaled wall-clock the rebuild occupies
	exit int           // its exit code

	// v1.230.0 Gate 6R knobs. Zero values keep the pre-existing behaviour: a
	// successful rebuild that also advances the effective convergence generation,
	// exactly as nftban_plan_txn_commit does on a real COMPLETE.
	//
	// claimOnly models T3 — the rebuild reports COMPLETE while the kernel-side
	// generation does NOT move. That combination is impossible if the shell is
	// correct, which is precisely why it is the check that cannot be satisfied by
	// trusting the rebuild's own claim.
	claimOnly bool
	// projectionInvalid models T4 — a published projection that `nft -c` rejects.
	projectionInvalid bool
	// noProjection models a run where the authoritative render did not establish the
	// projection IN THIS RUN.
	noProjection bool
	// deferred models the LEGITIMATE pre-daemon deferral: the shell publishes
	// disposition DEFERRED_RUNTIME with an uncommitted transaction and rc=1 (the pair
	// RebuildResult.ContradictsExitCode requires), and the effective convergence
	// generation is deliberately NOT advanced — which is what the deferral MEANS.
	//
	// ⛔ It is set INDEPENDENTLY of exit: the caller must pass exit:1 with it, because
	// a fixture that emitted DEFERRED_RUNTIME beside rc=0 would be rejected as a
	// contract violation and would prove nothing about the deferral.
	deferred bool
}

type e2eResult struct {
	sf             *state.StateFile
	rc             int
	log            string
	reachedRebuild bool   // the mocked rebuild was actually invoked
	stateDir       string // so a caller can re-read the PERSISTED record, not only the struct
}

// driveInstall runs the real runInstall loop against the all-pass fixture, with the
// rebuild replaced by a controllable simulation.
func driveInstall(t *testing.T, budget time.Duration, sim rebuildSim) e2eResult {
	t.Helper()
	inj, m, cleanup := newAllAssertionsPassFixture(t)
	defer cleanup()

	dir := t.TempDir()
	t.Setenv("NFTBAN_MIN_DISK_FREE_MB", "1")
	m.Files["/etc/ssh/sshd_config"] = []byte("Port 22\n")

	// The rebuild publishes its result record under /run/nftban-writers/rebuild-results, which is
	// not writable in CI. Without this the Switch phase fails with "cannot allocate rebuild
	// result directory" and every case below fails for a reason unrelated to deadlines —
	// passing locally as root and failing in CI.
	t.Cleanup(switchop.SetRebuildResultBaseDirForTest(t.TempDir()))

	// Satisfy the Prepare dependency gate. WITHOUT THIS the run dies in Prepare with
	// FAILED_RENDER and never reaches Switch — every assertion below would then pass
	// vacuously, "proving" the deadline logic while never executing a rebuild. The
	// harness asserts it actually reached the rebuild (see reachedRebuild).
	for _, c := range []string{
		"jq", "curl", "socat", "bc", "gawk", "getfacl", "tar", "nft", "systemctl",
		"install", "chown", "chmod", "setcap", "sed", "grep", "awk",
	} {
		m.ExistingCommands[c] = true
	}
	m.Files["/etc/os-release"] = []byte("ID=ubuntu\nVERSION_ID=\"24.04\"\n")

	// v1.230.0 Gate 6R fixture surface. A real host has a published boot projection
	// and an effective convergence generation; without them the convergence contract
	// would report NOT_CONVERGED for reasons unrelated to what each case is testing.
	// ⛔ The projection is /etc/nftban/generated/nftban-boot.nft — NOT the retired
	// legacy include /etc/nftban/nftables.conf.
	if !sim.noProjection {
		m.Files[switchop.BootProjectionPath] = []byte("table ip nftban {\n}\n")
	}
	m.Files[switchop.ConvergenceGenerationPath] = []byte("7\n")
	m.NftTables["ip:nftban"] = true
	m.NftTables["ip6:nftban"] = true
	if sim.projectionInvalid {
		m.NftCheckErr = fmt.Errorf("syntax error, unexpected junk")
	}

	// The global budget, on the simulated clock (see budgetClockCtx).
	ctx := newBudgetClockCtx(budget)

	// Intercept the rebuild: occupy `dur`, then return `exit`.
	invoked := false
	m.RunHook = func(name string, args []string) (executor.Result, bool) {
		// The authoritative render fails, so bootProjectionReady is FALSE for this run.
		// ⛔ Modelled through the AUTHORITATIVE OPERATION, not by deleting a file:
		// readiness is established by the render succeeding in this run, never by
		// os.Stat / existence / mtime.
		if sim.noProjection && name == fhs.NftbanCLI && len(args) >= 2 && args[0] == "firewall" && args[1] == "render-boot" {
			return executor.Result{ExitCode: 1, Stderr: "render refused"}, true
		}
		if name == fhs.NftbanCLI && len(args) >= 2 && args[0] == "firewall" && args[1] == "rebuild" {
			invoked = true
			// Real sleep keeps the measured REBUILD_DURATION_MS non-zero (R7 tests); the
			// budget is consumed on the simulated clock, independent of runner speed.
			time.Sleep(sim.dur)
			ctx.advance(sim.dur)
			// Publish the result record the real shell writes. The consumer validates a
			// schema_version and a disposition; a bare {"status":"ok"} is rejected as
			// "no usable result contract", which would make every case here fail for a
			// reason unrelated to deadlines.
			opID, resultPath, witnessPath := "", "", ""
			for i := 0; i < len(args)-1; i++ {
				switch args[i] {
				case "--result-file":
					resultPath = args[i+1]
				case "--operation-id":
					opID = args[i+1]
				case "--execution-witness":
					witnessPath = args[i+1]
				}
			}
			// v1.230.0 Gate 6R: THIS SIMULATION IS A REBUILD THAT EXECUTED.
			// The real wrapper writes the execution witness the moment the convergence
			// lock is held, before the core runs. Omitting it here would model a rebuild
			// that never started, and every failing case below would be reclassified as
			// REBUILD_NOT_EXECUTED — proving nothing about deadlines.
			if witnessPath != "" && opID != "" {
				_ = os.WriteFile(witnessPath, []byte("operation_id="+opID+"\n"), 0o640)
			}
			// The generation advances only where a real COMPLETE would advance it.
			// ⛔ claimOnly deliberately withholds it while still reporting COMPLETE.
			if sim.exit == 0 && !sim.claimOnly {
				m.Files[switchop.ConvergenceGenerationPath] = []byte("8\n")
			}
			if resultPath != "" {
				// ⛔ THE DISPOSITION MUST BE ONE THE CONTRACT DEFINES. This fixture used
				// to emit "FAILED", which is NOT in the enum — the consumer rejected it as
				// an unknown disposition, so these cases were passing through the
				// malformed-record branch rather than through a real failure verdict.
				disp, committed, txReason, rollback := "COMPLETE", "true", "COMMITTED", "false"
				if sim.exit != 0 {
					disp, committed, txReason, rollback = "REGRESSION", "false", "FAILURE", "true"
				}
				// v1.230.0 OWNER RULING: the legitimate pre-daemon deferral. Checked
				// AFTER the failure branch so it wins over the rc!=0 default — a
				// deferral is reported with rc=1, which is also a failing rc.
				if sim.deferred {
					disp, committed, txReason, rollback = "DEFERRED_RUNTIME", "false", "DEFERRED_CONVERGENCE", "false"
				}
				body := fmt.Sprintf(`{"schema_version":"1","operation_id":%q,`+
					`"context":"install-deferred","disposition":%q,"reason_codes":["TEST"],`+
					`"rollback_performed":%s,"modified":true,"enforcement_unchanged":false,`+
					`"transaction":{"committed":%s,"reason":%q},`+
					`"retry":{"reason":"NONE"},"pre_status":"protected",`+
					`"post_status":"protected","emitted_at":"2026-08-30T00:00:00Z"}`,
					opID, disp, rollback, committed, txReason)
				_ = os.WriteFile(resultPath, []byte(body), 0o640)
			}
			return executor.Result{ExitCode: sim.exit}, true
		}
		return executor.Result{}, false
	}

	sf := state.NewStateFile(dir)
	sf.Version = version.Version
	sf.SSHPort = 22
	cfg := &config{mode: "upgrade", stateDir: dir, inject: inj}
	globalPhaseData = phaseData{}
	// ⛔ v1.234.0 FLAKE ROOT CAUSE (TestE2E_RebuildJustInsideBudget_NoFalseFailure, CI
	// run 36540654722; lab2 -race: 7/400 on origin/main a32f6caa). Mirror the production
	// wiring at main.go ("globalPhaseData.inject = cfg.inject"): runInstall does not do it,
	// main() does. Without it the DATA injection never reached phaseValidate, so the
	// "all assertions pass" fixture ran the REAL logrotate validator and the REAL health
	// verdict, VALIDATE_1 failed for host reasons, and the run crossed the auto-fix retry's
	// ctx check with ~20 ms of a 120 ms budget left — a timing coin-flip unrelated to
	// deadline handling. The health live read is seeded with the canonical profile for the
	// same reason (recovery_contract_v1230_test.go does both).
	globalPhaseData.inject = cfg.inject
	hp := coresafety.HealthServiceMemoryLimits()
	m.RunResults[healthShowKey()] = executor.Result{
		Stdout: showOut(hp.MemoryHigh, hp.MemoryMax, 64, healthresource.DropinFile),
	}
	logPath := dir + "/installer.log"
	log := logging.New(logPath, false)

	rc := runInstall(ctx, m, sf, cfg, log)

	b, _ := os.ReadFile(logPath)
	return e2eResult{sf: sf, rc: rc, log: string(b), reachedRebuild: invoked, stateDir: dir}
}

func (r e2eResult) says(s string) bool { return strings.Contains(r.log, s) }

// mustHaveReachedRebuild fails loudly when the run never got to Switch. Without it a
// harness that dies in an earlier phase reports every deadline assertion as PASS while
// exercising none of them.
func (r e2eResult) mustHaveReachedRebuild(t *testing.T) {
	t.Helper()
	if !r.reachedRebuild {
		t.Fatalf("VACUOUS: the run never invoked the rebuild, so this case proves nothing "+
			"about deadline handling (state=%s rc=%d)\n%s", r.sf.State, r.rc, r.log)
	}
}

// ---- class 1 & 2: bounded and long-but-healthy -------------------------------

// A rebuild well inside the budget must simply succeed.
func TestE2E_RebuildFastWithinBudget_NoFalseFailure(t *testing.T) {
	r := driveInstall(t, testBudget, rebuildSim{dur: 5 * time.Millisecond, exit: 0})
	r.mustHaveReachedRebuild(t)
	if r.sf.State == state.StateFailedRebuild {
		t.Fatalf("fast successful rebuild recorded FAILED_REBUILD (rc=%d)\n%s", r.rc, r.log)
	}
}

// Just inside the budget — the boundary case that must NOT tip into failure.
func TestE2E_RebuildJustInsideBudget_NoFalseFailure(t *testing.T) {
	r := driveInstall(t, testBudget, rebuildSim{dur: 100 * time.Millisecond, exit: 0})
	r.mustHaveReachedRebuild(t)
	// Fixture precondition: this case leaves 20 ms of simulated budget after the rebuild,
	// so it is only meaningful when validation passes on the first pass. A VALIDATE_1
	// failure here is a non-hermetic fixture, not a deadline verdict — say so instead of
	// flaking.
	if r.says("VALIDATE_1:") {
		t.Fatalf("TEST_INVALID: the all-pass fixture failed VALIDATE_1 (non-hermetic host dependency)\n%s", r.log)
	}
	if r.sf.State == state.StateFailedRebuild {
		t.Fatalf("rebuild just inside budget recorded FAILED_REBUILD (rc=%d)\n%s", r.rc, r.log)
	}
	// Just inside means the budget never expired: no credit was needed or granted.
	if r.says("granting a single fresh budget") {
		t.Errorf("rebuild inside the budget was treated as having outlived it\n%s", r.log)
	}
}

// THE PRODUCTION SHAPE. Rebuild outlives the global budget and SUCCEEDS. Before the fix
// this produced FAILED_REBUILD naming a phase that never ran, on a healthy host.
func TestE2E_RebuildOutlivesBudgetButSucceeds_NoFalseFailure(t *testing.T) {
	r := driveInstall(t, testBudget, rebuildSim{dur: 200 * time.Millisecond, exit: 0})
	r.mustHaveReachedRebuild(t)
	if r.sf.State == state.StateFailedRebuild {
		t.Fatalf("SRV3 REGRESSION: successful rebuild that outlived the budget was recorded "+
			"FAILED_REBUILD (rc=%d)\n%s", r.rc, r.log)
	}
	if !r.says("exempt by policy and completed successfully") {
		t.Errorf("no credit evidence logged; the run must record WHY it continued\n%s", r.log)
	}
	if !r.says("granting a single fresh budget") {
		t.Errorf("post-exempt continuation not logged as bounded\n%s", r.log)
	}
	// attribution must never name a phase that did not run
	if r.says("during phase Configure") {
		t.Errorf("mis-attribution regressed: named a phase that never started\n%s", r.log)
	}
}

// ---- class 5: attribution ----------------------------------------------------

// Rebuild FAILS: that is a real failure and must stay one.
func TestE2E_RebuildGenuinelyFails_StaysAFailure(t *testing.T) {
	r := driveInstall(t, testBudget, rebuildSim{dur: 5 * time.Millisecond, exit: 2})
	r.mustHaveReachedRebuild(t)
	if !r.sf.State.IsFailed() {
		t.Fatalf("a genuinely failing rebuild was not recorded as failed: state=%s rc=%d\n%s",
			r.sf.State, r.rc, r.log)
	}
	if r.says("exempt by policy and completed successfully") {
		t.Errorf("credit granted for a FAILED exempt operation — it must never buy budget\n%s", r.log)
	}
}

// Rebuild outlives the budget AND fails: no credit, and the failure is attributed.
func TestE2E_RebuildOutlivesBudgetAndFails_NoCredit(t *testing.T) {
	r := driveInstall(t, testBudget, rebuildSim{dur: 200 * time.Millisecond, exit: 2})
	r.mustHaveReachedRebuild(t)
	if !r.sf.State.IsFailed() {
		t.Fatalf("failing rebuild past the budget was not recorded as failed: %s\n%s",
			r.sf.State, r.log)
	}
	if r.says("exempt by policy and completed successfully") {
		t.Errorf("credit granted to a failed rebuild\n%s", r.log)
	}
}

// Budget already gone before anything ran: the first phase must not be blamed.
func TestE2E_ExpiredBeforeAnyPhase_DoesNotBlameFirstPhase(t *testing.T) {
	r := driveInstall(t, 0, rebuildSim{dur: time.Millisecond, exit: 0})
	if !r.says("was not entered") {
		t.Errorf("expiry before any phase did not state that the phase was not entered\n%s", r.log)
	}
	if r.says("during phase Detect") {
		t.Errorf("blamed Detect, which never started\n%s", r.log)
	}
	if r.sf.State == state.StateCommitted {
		t.Errorf("run with an already-expired budget was recorded COMMITTED")
	}
}

// ---- repair path -------------------------------------------------------------

// A repair killed by the deadline must write an explicit terminal state, never leave
// whatever happened to be on disk.
func TestE2E_RepairExpired_WritesExplicitTerminalState(t *testing.T) {
	inj, m, cleanup := newAllAssertionsPassFixture(t)
	defer cleanup()
	dir := t.TempDir()
	t.Setenv("NFTBAN_MIN_DISK_FREE_MB", "1")
	m.Files["/etc/ssh/sshd_config"] = []byte("Port 22\n")
	sf := state.NewStateFile(dir)
	sf.State = state.StateDegraded
	sf.Version = version.Version
	sf.SSHPort = 22
	cfg := &config{repair: true, stateDir: dir, inject: inj}
	globalPhaseData = phaseData{}
	logPath := dir + "/installer.log"
	log := logging.New(logPath, false)

	ctx, cancel := context.WithTimeout(context.Background(), 1*time.Nanosecond)
	defer cancel()
	_ = runRepair(ctx, m, sf, cfg, log)

	b, _ := os.ReadFile(logPath)
	out := string(b)
	if !strings.Contains(out, "repair") || !strings.Contains(out, "was not entered") {
		t.Errorf("expired repair did not log an attributed outcome\n%s", out)
	}
	if sf.State == state.StateDegraded {
		t.Errorf("expired repair left the PRE-EXISTING state (%s) — indistinguishable from "+
			"a repair that never started; it must record its own outcome", sf.State)
	}
}
