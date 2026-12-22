// =============================================================================
// NFTBan v1.0 - Atomic File Writer
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="writer"
// meta:type="package"
// meta:version="1.0.0"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:description="Atomic file writes using write-temp + fsync + rename pattern"
// meta:inventory.files=""
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================

package stats

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"

	"github.com/itcmsgr/nftban/internal/safety"
)

// WriteJSONAtomic writes data to a file atomically.
// Pattern: write to temp file -> fsync -> rename
// This ensures the file is never partially written.
func WriteJSONAtomic(path string, data interface{}) error {
	// v1.241 FS-NOFOLLOW (D13 B): stats/ and stats/history are root:nftban 2750 (fhs-spec).
	// The directory is created and the file written through internal/safety: random temp in the
	// same directory, fsync, rename, directory fsync; a link at the name or in the path is
	// refused. Was a fixed <path>.tmp opened by name, which followed a link planted there.
	dir := filepath.Dir(path)
	if err := safety.SafeMkdirAll(dir, 0750); err != nil {
		return fmt.Errorf("failed to create directory %s: %w", dir, err)
	}

	// Encode JSON with indentation for readability (same bytes as before: Encoder adds "\n")
	var buf bytes.Buffer
	encoder := json.NewEncoder(&buf)
	encoder.SetIndent("", "  ")
	if err := encoder.Encode(data); err != nil {
		return fmt.Errorf("failed to encode JSON: %w", err)
	}

	if err := safety.SafeWriteFile(path, buf.Bytes(), 0640); err != nil {
		return fmt.Errorf("failed to write %s: %w", path, err)
	}
	return nil
}

// ReadJSON reads a JSON file, tolerating missing/partial files.
// Returns nil, nil if file doesn't exist (not an error).
// Returns data, nil on success.
// Returns nil, error on parse failure.
func ReadJSON(path string, data interface{}) error {
	f, err := os.Open(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil // File doesn't exist - not an error
		}
		return fmt.Errorf("failed to open file %s: %w", path, err)
	}
	defer f.Close()

	if err := json.NewDecoder(f).Decode(data); err != nil {
		return fmt.Errorf("failed to decode JSON from %s: %w", path, err)
	}

	return nil
}

// FileExists checks if a file exists
func FileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// FileModTime returns the modification time of a file
// Returns zero time if file doesn't exist
func FileModTime(path string) (int64, error) {
	info, err := os.Stat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil
		}
		return 0, err
	}
	return info.ModTime().Unix(), nil
}
