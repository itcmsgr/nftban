// =============================================================================
// NFTBan - exact whitelist write after a text load
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="ruleset_whitelist_exact"
// meta:type="go"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-23"
// meta:description="Writes the whitelist part of a content that was just loaded with nft once more through the exact whitelist writer (setsync), so a stored entry never shares the lifetime of a timed neighbour"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="root (CAP_NET_ADMIN)"
// =============================================================================

package ruleset

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/google/nftables"
	"github.com/itcmsgr/nftban/internal/runtime"
	nftsync "github.com/itcmsgr/nftban/internal/setsync"
)

// WhitelistEntries reads the whitelist statements of a rendered content (writeAdds): the entries
// per family ("ip"/"ip6") and the absolute expiry of the timed ones, counted from renderedAt.
// Everything else in the content is skipped. Using the loaded content itself, and not a second
// read of whitelist.d, keeps what Render carried from the kernel (trust ranges, runtime timed
// entries) and cannot differ from what the load wrote.
func WhitelistEntries(r io.Reader, renderedAt time.Time) (map[string][]string, map[string]time.Time, error) {
	entries := map[string][]string{}
	expiry := map[string]time.Time{}
	br := bufio.NewReader(r) // a statement holds up to 10000 elements: no line length limit
	for {
		line, err := br.ReadString('\n')
		if err != nil && !errors.Is(err, io.EOF) {
			return nil, nil, fmt.Errorf("read content: %w", err)
		}
		for _, f := range families {
			body, ok := strings.CutPrefix(strings.TrimSpace(line), "add element "+f.name+" nftban whitelist_"+f.suffix+" { ")
			if !ok {
				continue
			}
			if body, ok = strings.CutSuffix(body, " }"); !ok {
				return nil, nil, fmt.Errorf("whitelist_%s: incomplete statement", f.suffix)
			}
			for _, el := range strings.Split(body, ", ") {
				key, life, timed := strings.Cut(el, " timeout ")
				if timed {
					left, perr := time.ParseDuration(life)
					if perr != nil || left <= 0 {
						return nil, nil, fmt.Errorf("whitelist_%s: invalid lifetime in %q", f.suffix, el)
					}
					expiry[key] = renderedAt.Add(left)
				}
				entries[f.name] = append(entries[f.name], key)
			}
		}
		if err != nil {
			return entries, expiry, nil
		}
	}
}

// WriteWhitelistExact writes the whitelist part of a content that nft has just loaded once more,
// with the writer the daemon's sync uses. The nft program joins neighbouring addresses into one
// range with one lifetime, so after a text load a stored entry could leave the kernel together
// with a timed neighbour until the next sync. The family's set is replaced in one transaction; on
// an error it keeps the loaded content.
func WriteWhitelistExact(r io.Reader, renderedAt time.Time) (summary string, err error) {
	if now := time.Now(); renderedAt.After(now) {
		renderedAt = now // the clock was set back: never extend a lifetime
	}
	entries, expiry, err := WhitelistEntries(r, renderedAt)
	if err != nil {
		return "", err
	}
	return writeWhitelistExact(entries, expiry)
}

// WriteStoredWhitelistExact writes the stored whitelist (whitelist.d) exactly: the entries and
// lifetimes the daemon's sync writes. For the commit-confirm rollback, whose nft text comes from a
// kernel dump: a render after that load would read the joined ranges back from the kernel, each
// with one lifetime.
func WriteStoredWhitelistExact(configDir string) (summary string, err error) {
	state := runtime.NewRuntimeState(configDir)
	if err := state.LoadWhitelists(); err != nil {
		return "", fmt.Errorf("load whitelists: %w", err)
	}
	v4, v6, expiry := state.GetWhitelistSnapshotWithExpiry()
	return writeWhitelistExact(map[string][]string{"ip": v4, "ip6": v6}, expiry)
}

func writeWhitelistExact(entries map[string][]string, expiry map[string]time.Time) (summary string, err error) {
	nft, err := nftsync.NewNFTManager()
	if err != nil {
		return "", err
	}
	defer nft.Close()
	var parts []string
	var errs []error
	for _, f := range families {
		if len(entries[f.name]) == 0 {
			continue // nothing to write for this family
		}
		tf := nftables.TableFamilyIPv4
		if !f.v4 {
			tf = nftables.TableFamilyIPv6
		}
		werr := func() error {
			table, err := nft.GetOrCreateTable(tf)
			if err != nil {
				return err
			}
			set, err := nft.GetOrCreateIntervalSet(table, "whitelist_"+f.suffix, f.v4)
			if err != nil {
				return err
			}
			st, err := nftsync.SyncWhitelistSetToNFT(nft, set, entries[f.name], expiry)
			if err != nil {
				return err
			}
			parts = append(parts, fmt.Sprintf("%s/%s=%d changed=%d", f.name, set.Name, st.TotalDesired, st.IPsAdded))
			return nil
		}()
		if werr != nil {
			errs = append(errs, fmt.Errorf("%s: %w", f.name, werr)) // the other family is still written
		}
	}
	return strings.Join(parts, " "), errors.Join(errs...)
}
