// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="rulefp_baseline_schema_v1242_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-24"
// meta:description="FLEET-01, existing hosts: a baseline written by v1.138 - v1.241 (schema rulefp-1) is BASELINE_OUTDATED, never OK and never MISMATCH, and a check never rewrites it. A mismatch names the first changed line; a baseline text that does not belong to its digest is not used."
// meta:inventory.files="internal/rulefp/testdata/volatile_*.txt"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package rulefp

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestVerify_OldSchemaIsOutdated(t *testing.T) {
	text := fixture(t, "1.1.7", "full")
	for name, content := range map[string]string{
		"v1.241.1 file":                    `{"schema":"rulefp-1","digest":"89df3c2a947fe5eb8aedc1a7800485d61b5af2f46f4156b49c3f4ce153b337ca","captured_at":"2026-12-24T17:58:20Z"}`,
		"old schema, digest equal by luck": `{"schema":"rulefp-1","digest":"` + Digest(text) + `","captured_at":"2026-12-24T17:58:20Z"}`,
		"schema of a later version":        `{"schema":"rulefp-99","digest":"` + Digest(text) + `"}`,
		"no schema":                        `{"digest":"` + Digest(text) + `"}`,
	} {
		path := filepath.Join(t.TempDir(), "b.json")
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		if st, _, _ := Verify(path, text); st != StatusBaselineOutdated {
			t.Errorf("%s: got %s, want BASELINE_OUTDATED", name, st)
		}
		if _, ok := FirstDifference(path, text+"x"); ok {
			t.Errorf("%s: a difference was named against a baseline that cannot be compared", name)
		}
		if after, _ := os.ReadFile(path); string(after) != content {
			t.Errorf("%s: the check changed the baseline", name)
		}
		// A trusted capture is the way out.
		if err := CaptureBaseline(path, text); err != nil {
			t.Fatal(err)
		}
		if st, _, _ := Verify(path, fixture(t, "1.1.7", "empty")); st != StatusOK {
			t.Errorf("%s: after a new capture got %s, want OK", name, st)
		}
	}
}

func TestVerify_StructuralChangesAreMismatchWithALine(t *testing.T) {
	path := filepath.Join(t.TempDir(), "b.json")
	if err := CaptureBaseline(path, fixture(t, "1.1.7", "empty")); err != nil {
		t.Fatal(err)
	}
	full := fixture(t, "1.1.7", "full")
	for _, c := range structuralChanges {
		live := strings.Replace(full, c.old, c.changed, 1)
		if st, _, _ := Verify(path, live); st != StatusMismatch {
			t.Errorf("%s: got %s, want MISMATCH", c.name, st)
		}
		if d, ok := FirstDifference(path, live); !ok || d.Baseline == d.Live {
			t.Errorf("%s: no changed line named (%+v)", c.name, d)
		}
	}
}

func TestFirstDifference(t *testing.T) {
	path := filepath.Join(t.TempDir(), "b.json")
	if err := CaptureBaseline(path, baseRuleset); err != nil {
		t.Fatal(err)
	}
	if d, ok := FirstDifference(path, churnedRuleset); ok {
		t.Errorf("same structure: named a difference %+v", d)
	}
	want := Difference{Where: "table ip nftban, chain input", Baseline: "ip saddr @whitelist_manual accept", Live: "ip saddr 6.6.6.6 accept"}
	if d, ok := FirstDifference(path, injectedAccept); !ok || d != want {
		t.Errorf("got %+v %v, want %+v", d, ok, want)
	}
	// The live ruleset ends early.
	if d, ok := FirstDifference(path, strings.TrimSuffix(baseRuleset, "}\n")); !ok || d.Live != "" || d.Baseline != "}" {
		t.Errorf("shorter live ruleset: got %+v %v", d, ok)
	}
	// A text that does not belong to the digest is not evidence.
	b, _ := os.ReadFile(path)
	if err := os.WriteFile(path, []byte(strings.Replace(string(b), "@whitelist_manual accept", "@whitelist_manual drop", 1)), 0o600); err != nil {
		t.Fatal(err)
	}
	if d, ok := FirstDifference(path, injectedAccept); ok {
		t.Errorf("edited baseline text was used: %+v", d)
	}
	if st, _, _ := Verify(path, injectedAccept); st != StatusMismatch {
		t.Errorf("edited baseline text: got %s, want MISMATCH", st)
	}
}

// The first apply of a ruleset file after an update must not replace the old baseline: it would
// accept every change that is already in the tables.
func TestCaptureAfterApply_KeepsAnOutdatedBaseline(t *testing.T) {
	path := filepath.Join(t.TempDir(), "b.json")
	const old = `{"schema":"rulefp-1","digest":"89df3c2a","captured_at":"2026-12-24T17:58:20Z"}`
	if err := os.WriteFile(path, []byte(old), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := CaptureAfterApply(context.Background(), path); !errors.Is(err, ErrBaselineOutdated) {
		t.Errorf("outdated baseline: got %v, want ErrBaselineOutdated", err)
	}
	if after, _ := os.ReadFile(path); string(after) != old {
		t.Errorf("outdated baseline was replaced: %s", after)
	}
	// No baseline, or a current one: a capture is tried (it may fail here, without nft).
	for _, name := range []string{"missing", "current"} {
		p := filepath.Join(t.TempDir(), name)
		if name == "current" {
			if err := CaptureBaseline(p, baseRuleset); err != nil {
				t.Fatal(err)
			}
		}
		if err := CaptureAfterApply(context.Background(), p); errors.Is(err, ErrBaselineOutdated) {
			t.Errorf("%s baseline: reported as outdated", name)
		}
	}
}
