// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
//
// meta:name="nftband_apply_ruleset_verified_content_v1241_test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="v1.241 firewall integrity (RC1; design FS_SECURITY_RUN_ROOT_FILES §2.4a). A fake nft on PATH records its argv and stdin. apply_ruleset (applyRulesetFile) is driven over sandbox roots; between the file check and the apply the test REPLACES the file's name with different content (rename over it, as an owner of the directory could). The kernel side (fake nft) must receive the VERIFIED content on stdin (`nft -f -`), never the replaced file, in apply and in check mode; the enforcement-set scan runs on the same verified bytes (an add-element planted by the swap is neither scanned nor applied, a verified add-element is refused). The by-name transport (Content nil) is shown to load the replaced file, which is the defect. A directory owned by another uid (the service account's /run/nftban) is refused as a root; a path outside the allowed roots is refused. Temp files only; no real nft, no firewall change."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars="PATH"
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"

package main

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itcmsgr/nftban/internal/nftbackend"
)

const (
	verifiedContent = "delete element ip nftban blacklist_ipv4 { 192.0.2.10 }\n"
	swappedContent  = "flush ruleset\n"
)

// fakeNft puts an nft on PATH that records its "argv" and the script it loaded ("stdin": what
// it read from stdin for -f -, or from the named file) into the returned dir, and exits 0.
func fakeNft(t *testing.T) string {
	t.Helper()
	bin := t.TempDir()
	rec := t.TempDir()
	// Like nft: reads the script from stdin for "-f -", else opens the named file.
	// Other nft calls the daemon makes after an apply (list table ...) are answered empty and
	// not recorded.
	script := "#!/bin/sh\n" +
		"f=''; p=''; for a in \"$@\"; do [ \"$p\" = -f ] && f=\"$a\"; p=\"$a\"; done\n" +
		"[ -n \"$f\" ] || exit 0\nprintf '%s\\n' \"$*\" > '" + rec + "/argv'\n" +
		"if [ \"$f\" = - ]; then cat > '" + rec + "/stdin'; else cat -- \"$f\" > '" + rec + "/stdin'; fi\nexit 0\n"
	if err := os.WriteFile(filepath.Join(bin, "nft"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	return rec
}

func readRec(t *testing.T, rec, name string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(rec, name))
	if err != nil {
		t.Fatalf("fake nft did not run (%s): %v", name, err)
	}
	return string(b)
}

// sandbox: a root-owned (test: owner uid injected) writers root with one verified fragment.
func applySandbox(t *testing.T) (root, frag string) {
	t.Helper()
	saved := applyRulesetOwnerUID
	t.Cleanup(func() { applyRulesetOwnerUID = saved })
	applyRulesetOwnerUID = os.Getuid()
	root = t.TempDir()
	if err := os.Chmod(root, 0o710); err != nil {
		t.Fatal(err)
	}
	frag = filepath.Join(root, "nftban_flush_feeds_v4.abc.nft")
	if err := os.WriteFile(frag, []byte(verifiedContent), 0o600); err != nil {
		t.Fatal(err)
	}
	return root, frag
}

// swapName replaces the NAME frag with a different file (rename over it), as the owner of a
// directory can do between a check and a re-open.
func swapName(t *testing.T, frag, content string) {
	t.Helper()
	other := frag + ".swap"
	if err := os.WriteFile(other, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(other, frag); err != nil {
		t.Fatal(err)
	}
}

func TestApplyRuleset_KernelGetsVerifiedContentAfterNameSwap(t *testing.T) {
	for _, check := range []bool{false, true} {
		rec := fakeNft(t)
		root, frag := applySandbox(t)
		applyRulesetAfterVerify = func(string) { swapName(t, frag, swappedContent) }
		t.Cleanup(func() { applyRulesetAfterVerify = nil })

		d := &Daemon{backend: &nftbackend.Backend{}, ctx: context.Background()}
		resp := d.applyRulesetFile(frag, frag, check, []string{root})
		if !resp.Success {
			t.Fatalf("check=%v: apply failed: %s", check, resp.Error)
		}
		argv := strings.TrimSpace(readRec(t, rec, "argv"))
		want := "-f -"
		if check {
			want = "-c -f -"
		}
		if argv != want {
			t.Errorf("check=%v: nft argv = %q, want %q (content on stdin, never the path)", check, argv, want)
		}
		if got := readRec(t, rec, "stdin"); got != verifiedContent {
			t.Errorf("check=%v: kernel received %q after the name swap, want the verified %q", check, got, verifiedContent)
		}
		if b, _ := os.ReadFile(frag); string(b) != swappedContent {
			t.Fatalf("check=%v: the swap did not happen (fixture)", check)
		}
	}
}

// The enforcement-set scan runs on the verified bytes: a swap that plants an add-element is not
// what is scanned or applied, and a verified add-element is refused before nft runs.
func TestApplyRuleset_EnforcementScanUsesVerifiedContent(t *testing.T) {
	rec := fakeNft(t)
	root, frag := applySandbox(t)
	applyRulesetAfterVerify = func(string) {
		swapName(t, frag, "add element ip nftban blacklist_ipv4 { 198.51.100.7 }\n")
	}
	t.Cleanup(func() { applyRulesetAfterVerify = nil })
	d := &Daemon{backend: &nftbackend.Backend{}, ctx: context.Background()}
	if resp := d.applyRulesetFile(frag, frag, false, []string{root}); !resp.Success {
		t.Fatalf("verified delete-element refused: %s", resp.Error)
	}
	if got := readRec(t, rec, "stdin"); got != verifiedContent {
		t.Errorf("kernel received %q, want the verified %q", got, verifiedContent)
	}

	rec2 := fakeNft(t)
	applyRulesetAfterVerify = nil
	if err := os.WriteFile(frag, []byte("add element ip nftban blacklist_ipv4 { 198.51.100.7 }\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	resp := d.applyRulesetFile(frag, frag, false, []string{root})
	if resp.Success || !strings.Contains(resp.Error, "enforcement set blacklist_ipv4") {
		t.Errorf("verified add-element into an enforcement set: got success=%v err=%q, want refused", resp.Success, resp.Error)
	}
	if _, err := os.Stat(filepath.Join(rec2, "stdin")); err == nil {
		t.Error("nft ran for a refused add-element")
	}
}

// The defect this change closes: a by-name load (Content nil, the pre-v1.241 transport) reads
// whatever the name points to when nft opens it.
func TestApplyRuleset_ByNameTransportLoadsTheReplacedFile(t *testing.T) {
	rec := fakeNft(t)
	_, frag := applySandbox(t)
	swapName(t, frag, swappedContent)
	b := &nftbackend.Backend{}
	if err := b.ApplyRuleset(context.Background(), nftbackend.ApplyRulesetRequest{FilePath: frag}); err != nil {
		t.Fatal(err)
	}
	if argv := strings.TrimSpace(readRec(t, rec, "argv")); argv != "-f "+frag {
		t.Fatalf("by-name argv = %q", argv)
	}
	if got := readRec(t, rec, "stdin"); got != swappedContent {
		t.Errorf("by-name load read %q, want the replaced %q (this transport is the defect)", got, swappedContent)
	}
}

// Roots: a directory owned by another uid (the service account's /run/nftban) is refused, and
// a path outside every allowed root is refused before anything is read.
func TestApplyRuleset_RootsServiceAccountDirRefused(t *testing.T) {
	rec := fakeNft(t)
	root, frag := applySandbox(t)
	applyRulesetOwnerUID = os.Getuid() + 1 // the directory's owner is now "not root"
	d := &Daemon{backend: &nftbackend.Backend{}, ctx: context.Background()}
	resp := d.applyRulesetFile(frag, frag, false, []string{root})
	if resp.Success || !strings.Contains(resp.Error, "must be root") {
		t.Errorf("directory of another owner: success=%v err=%q, want refused", resp.Success, resp.Error)
	}
	resp = d.applyRulesetFile(frag, frag, false, []string{t.TempDir()})
	if resp.Success || !strings.Contains(resp.Error, "file path must be within") {
		t.Errorf("outside the roots: success=%v err=%q, want refused", resp.Success, resp.Error)
	}
	if _, err := os.Stat(filepath.Join(rec, "argv")); err == nil {
		t.Error("nft ran for a refused file")
	}
	if applyRulesetWritersDir != "/run/nftban-writers" {
		t.Errorf("applyRulesetWritersDir = %q, want /run/nftban-writers", applyRulesetWritersDir)
	}
}
