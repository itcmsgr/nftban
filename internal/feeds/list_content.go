// =============================================================================
// NFTBan v1.242 - is this text an address list
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="feeds/list_content"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-29"
// meta:description="Decides from its content, never from its length compared with an earlier one, whether a downloaded or stored text is an address list: HTML, binary data, a text without a single address, mostly unusable lines or fewer entries than the file itself declares are refused."
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package feeds

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// Lines that are not addresses were skipped without a word, so a broken download with 8 usable lines
// replaced a list of 70,000, and an enabled feed whose stored file was damaged was left out as if it
// had been switched off. The size is no criterion: a list of 5 entries can be right, and so can one
// that is much shorter than yesterday's.
//
// A text is an address list when
//   - it holds no NUL byte and no line that starts with "<" (HTML, XML);
//   - it has at least one address or network;
//   - at most one data line in ten is something else. Up to three such lines are accepted while they
//     are fewer than the addresses: some short lists have a heading without a comment sign.
//
// A stored list whose number of entries is known must still have them (DamagedList.Usable).

// DamagedList says why a stored or downloaded list is not (or not completely) what it was.
type DamagedList struct {
	Problem string
	Usable  bool // entries are missing, the ones that are left can be loaded
}

func (e *DamagedList) Error() string { return e.Problem }

// ListCheck counts the lines of one text. The zero value is ready.
type ListCheck struct {
	Valid, Invalid int
	firstInvalid   string
	problem        string
}

// Line takes the next line. valid says whether it gives an address or network.
func (c *ListCheck) Line(line string, valid bool) {
	line = strings.TrimSpace(line)
	switch {
	case strings.IndexByte(line, 0) >= 0:
		c.problem = "it holds binary data"
	case valid:
		c.Valid++
	case line == "" || line[0] == '#' || line[0] == ';':
	case line[0] == '<':
		c.problem = "it is a web page or XML"
	default:
		if c.Invalid++; c.Invalid == 1 {
			c.firstInvalid = line[:min(len(line), 40)]
		}
	}
}

// Err is nil when the text is an address list, else a *DamagedList.
func (c *ListCheck) Err() error {
	switch {
	case c.problem != "":
		return &DamagedList{Problem: "not an address list: " + c.problem}
	case c.Valid == 0:
		return &DamagedList{Problem: "not an address list: no valid IPs found"}
	case c.Invalid <= 3 && c.Invalid < c.Valid, c.Invalid*10 <= c.Valid+c.Invalid:
		return nil
	}
	return c.mostlyInvalid()
}

// OwnFileErr is the rule for a file that the administrator writes by hand (blacklist.d): without
// entries it is empty on purpose, and a typing error does not make it damaged.
func (c *ListCheck) OwnFileErr() error {
	switch {
	case c.problem != "":
		return c.Err()
	case c.Invalid > c.Valid:
		return c.mostlyInvalid()
	}
	return nil
}

func (c *ListCheck) mostlyInvalid() error {
	return &DamagedList{Problem: fmt.Sprintf("not an address list: %d of %d lines are no address (first: %q)",
		c.Invalid, c.Valid+c.Invalid, c.firstInvalid)}
}

// CheckList reads a whole stored list. expected is the number of entries it was written with (0: not
// known); a comment line that starts with mark gives it too. The error is a *DamagedList when the
// content is the problem, any other error means that the list could not be read.
func CheckList(r io.Reader, expected int, mark string) error {
	var c ListCheck
	sc := bufio.NewScanner(r)
	for sc.Scan() {
		line := sc.Text()
		if v, ok := strings.CutPrefix(line, mark); ok && mark != "" {
			if n, err := strconv.Atoi(strings.TrimSpace(v)); err == nil {
				expected = n
			}
			continue
		}
		c.Line(line, ParseFeedLineSilent(line) != nil)
	}
	if err := sc.Err(); errors.Is(err, bufio.ErrTooLong) {
		return &DamagedList{Problem: "not an address list: " + err.Error()}
	} else if err != nil {
		return err
	}
	if err := c.Err(); err != nil {
		return err
	}
	if n := c.Valid + c.Invalid; n < expected {
		return &DamagedList{Problem: fmt.Sprintf("incomplete: %d of %d entries are left", n, expected), Usable: true}
	}
	return nil
}

// checkFeedFile checks the stored list of a feed against its content and against the number of entries
// in the record of its last successful refresh.
func checkFeedFile(feedsDir, name string) error {
	f, err := os.Open(filepath.Join(feedsDir, name+".txt")) // #nosec G304 -- file under the feeds directory
	if err != nil {
		return err
	}
	defer f.Close()
	rec, _, _ := ReadRefresh(feedsDir, name) // no or an unreadable record: the number is not known
	return CheckList(f, rec.LastSuccessEntries, "")
}
