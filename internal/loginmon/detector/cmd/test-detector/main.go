// =============================================================================
// NFTBan v1.0.30 - Detector Test Tool
// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// Purpose: Test detector against real log lines from stdin
//
// meta:name="test-detector"
// meta:type="package"
// meta:version="1.0.0"
// meta:package="main"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-01-12"
// meta:description="CLI tool to test detector against real log lines"
//
// Usage: <lines> | go run main.go [-source journal|exim_mainlog|postfix_file|directadmin_log|
//        plesk_panel|cpanel_access|web_access|roundcube_log|vsftpd_file|proftpd_file]
// v1.239: a line is parsed only by the detectors of its source (default journal, where a
// line is "<program>[<pid>]: <message>" or a syslog line). Journal provenance (trusted
// journald fields) is checked by the daemon, not by this tool.
//
// meta:inventory.files="main.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges=""
// =============================================================================

package main

import (
	"bufio"
	"flag"
	"fmt"
	"os"

	"github.com/itcmsgr/nftban/internal/loginmon/detector"
)

func main() {
	srcName := flag.String("source", "journal", "input source of the lines")
	flag.Parse()
	src, ok := detector.ParseSource(*srcName)
	if !ok {
		fmt.Fprintf(os.Stderr, "unknown -source %q\n", *srcName)
		os.Exit(2)
	}
	r := detector.NewRegistry()

	fmt.Printf("Registered detectors: %v (source=%s)\n", r.Detectors(), src)
	fmt.Println("---")

	scanner := bufio.NewScanner(os.Stdin)
	lineCount := 0
	matchCount := 0

	for scanner.Scan() {
		line := scanner.Bytes()
		lineCount++

		res := r.DetectFrom(src, line)
		switch {
		case res.Matched:
			v := res.Verdict
			matchCount++
			reasonName := detector.ReasonName[v.Reason]
			kind := "MATCH"
			if v.Success {
				kind = "SUCCESS" // v1.238: confirmed login, clears the score
			}
			fmt.Printf("[%s] IP=%s User=%q Reason=%s Score=%d Service=%s\n",
				kind, v.IP, v.User, reasonName, v.ScoreDelta, v.Service)
			fmt.Printf("        Line: %s\n", string(line))
		case res.Reject == detector.RejectAmbiguousPeer:
			fmt.Printf("[REJECT ambiguous_peer]\n        Line: %s\n", string(line))
		case res.Reject == detector.RejectUntagged:
			fmt.Printf("[REJECT untagged_auth_line]\n        Line: %s\n", string(line))
		}
	}

	fmt.Println("---")
	if lineCount > 0 {
		fmt.Printf("Processed %d lines, %d matches (%.2f%%)\n",
			lineCount, matchCount, float64(matchCount)/float64(lineCount)*100)
	}
}
