// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="nftband_apply_ruleset_owner_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="v1.239 apply_ruleset input check: a root-owned (test: owner uid injected) 0644 file passes; a group-writable file, a symlink, a group-writable parent directory and a file of another owner are refused; v1.241: the accepted file's content is returned from the verified descriptor. Temp files only; no nft, no firewall change."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestVerifyApplyRulesetFile_OwnerModeSymlink(t *testing.T) {
	saved := applyRulesetOwnerUID
	t.Cleanup(func() { applyRulesetOwnerUID = saved })
	applyRulesetOwnerUID = os.Getuid() // stands in for root: fixtures are owned by the test user

	root := t.TempDir()
	rules := filepath.Join(root, "rules.d")
	if err := os.Mkdir(rules, 0o750); err != nil {
		t.Fatal(err)
	}
	write := func(path string, mode os.FileMode) string {
		t.Helper()
		if err := os.WriteFile(path, []byte("flush chain ip nftban input\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(path, mode); err != nil {
			t.Fatal(err)
		}
		return path
	}
	ok := write(filepath.Join(rules, "ok.nft"), 0o644)
	groupWritable := write(filepath.Join(rules, "gw.nft"), 0o664)
	link := filepath.Join(rules, "link.nft")
	if err := os.Symlink(ok, link); err != nil {
		t.Fatal(err)
	}

	content, err := verifyApplyRulesetFile(ok, root)
	if err != nil {
		t.Fatalf("owner-controlled 0644 file refused: %v", err)
	}
	if string(content) != "flush chain ip nftban input\n" {
		t.Errorf("v1.241: content read from the verified descriptor = %q", content)
	}
	if _, err := verifyApplyRulesetFile(groupWritable, root); err == nil {
		t.Error("group-writable file accepted")
	}
	if _, err := verifyApplyRulesetFile(link, root); err == nil {
		t.Error("symbolic link accepted")
	}

	// A group-writable parent directory lets a group member replace the file: refused.
	if err := os.Chmod(rules, 0o770); err != nil {
		t.Fatal(err)
	}
	if _, err := verifyApplyRulesetFile(ok, root); err == nil {
		t.Error("file in a group-writable directory accepted")
	}
	if err := os.Chmod(rules, 0o750); err != nil {
		t.Fatal(err)
	}

	// Owned by someone other than the required owner: refused.
	applyRulesetOwnerUID = os.Getuid() + 1
	if _, err := verifyApplyRulesetFile(ok, root); err == nil {
		t.Error("file of another owner accepted")
	}
}
