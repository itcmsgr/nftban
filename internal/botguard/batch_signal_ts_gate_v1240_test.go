// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="botguard_batch_signal_ts_gate_v1240_test" meta:type="test" meta:version="1.0.0" meta:package="botguard" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="v1.240 BUG-BOTGUARD-BATCH-SIGNAL-STALE-GATE-USES-WRITE-TIME-ADMITS-TS0-AND-FUTURE: the batch-signal consumer and the warm-up replay quarantine an undated signal (ts missing or 0) and a future-dated signal (beyond the clock-step skew) as malformed instead of admitting them past the WarmupMaxAge gate; a fresh dated signal is still applied (control). Hermetic: in-memory recording backend, temp signal file, reserved documentation IPs, no traffic or firewall change."
// meta:inventory.files="batch_signal_ts_gate_v1240_test.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""

package botguard

import (
	"context"
	"fmt"
	"net/netip"
	"os"
	"testing"
	"time"
)

func tsGateLine(ip string, ts int64, withTS bool) string {
	if !withTS {
		return fmt.Sprintf(`{"ip":%q,"score":80,"action":"ban","request_class":"scanner","family":"ipv4","reasons":["scanner"]}`+"\n", ip)
	}
	return fmt.Sprintf(`{"ip":%q,"score":80,"action":"ban","request_class":"scanner","family":"ipv4","ts":%d,"reasons":["scanner"]}`+"\n", ip, ts)
}

func TestBatchSignalTSGate_ConsumerQuarantinesUndatedAndFuture_V1240(t *testing.T) {
	m, b, qf := newDisabledConsumer(t)
	const freshIP = "203.0.113.61"
	const noTSIP = "203.0.113.62"
	const zeroTSIP = "203.0.113.63"
	const futureIP = "203.0.113.64"
	now := time.Now()

	lines := tsGateLine(freshIP, now.Unix(), true) +
		tsGateLine(noTSIP, 0, false) +
		tsGateLine(zeroTSIP, 0, true) +
		tsGateLine(futureIP, now.Add(24*time.Hour).Unix(), true)
	if err := os.WriteFile(qf, []byte(lines), 0o600); err != nil {
		t.Fatalf("write queue: %v", err)
	}

	m.processBatchSignals()

	if !waitBanned(b, "blacklist_manual_ipv4", freshIP) {
		t.Fatalf("control: fresh dated signal must be applied; sets=%v", b.adds)
	}
	for _, ip := range []string{noTSIP, zeroTSIP, futureIP} {
		if b.has("blacklist_manual_ipv4", ip) {
			t.Fatalf("%s (undated or future ts) must be quarantined, never applied; sets=%v", ip, b.adds)
		}
	}
	if got := m.stats.BatchSignalsMalformed; got != 3 {
		t.Fatalf("BatchSignalsMalformed=%d want 3 (no-ts, ts=0, future)", got)
	}
	if got := m.stats.BatchSignalsApplied; got != 1 {
		t.Fatalf("BatchSignalsApplied=%d want 1", got)
	}
}

func TestBatchSignalTSGate_WarmupSkipsUndatedAndFuture_V1240(t *testing.T) {
	future := warmupFixedNow.Add(24 * time.Hour).Unix()
	m, _ := writeSignalFile(t,
		sigLineTS("198.51.100.61", "scanner", "ban", recentTS()),
		sigLineTS("198.51.100.62", "scanner", "ban", 0),
		sigLineTS("198.51.100.63", "scanner", "ban", future),
	)
	st := m.warmupFromBatchSignals(context.Background(), warmupLimitsForTest())
	if st.Accepted != 1 || st.SkippedMalformed != 2 {
		t.Fatalf("want accepted=1 skipped_malformed=2, got %+v", st)
	}
	for _, ip := range []string{"198.51.100.62", "198.51.100.63"} {
		if _, ok := m.decisionCache.Peek(netip.MustParseAddr(ip)); ok {
			t.Fatalf("%s (undated or future ts) must not warm the decision cache", ip)
		}
	}
}

func TestBatchSignalTSValid_SkewBoundary_V1240(t *testing.T) {
	const now = int64(1_700_000_000)
	skew := int64(batchSignalTSMaxSkew / time.Second)
	cases := []struct {
		ts   int64
		want bool
	}{
		{0, false}, {-1, false}, {now - 3600, true}, {now, true},
		{now + skew, true}, {now + skew + 1, false},
	}
	for _, c := range cases {
		if got := batchSignalTSValid(c.ts, now); got != c.want {
			t.Fatalf("batchSignalTSValid(%d) = %v want %v", c.ts, got, c.want)
		}
	}
}
