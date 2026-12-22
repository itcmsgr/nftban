// =============================================================================
// SPDX-License-Identifier: MPL-2.0
// SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
// meta:name="installer-fhs-permissions-report-test"
// meta:type="test"
// meta:owner="Antonios Voulvoulis <contact@nftban.com>"
// meta:created_date="2026-12-22"
// meta:description="SetPermissions reports a result that comes from work that ran; a refused path is named in a warning"
// meta:inventory.files="internal/installer/fhs/permissions.go"
// meta:inventory.binaries=""
// meta:inventory.env_vars=""
// meta:inventory.config_files=""
// meta:inventory.systemd_units=""
// meta:inventory.network=""
// meta:inventory.privileges="none"
// =============================================================================
package fhs

import (
	"errors"
	"testing"

	"github.com/itcmsgr/nftban/internal/installer/executor"
	"github.com/itcmsgr/nftban/internal/installer/logging"
)

type refusingExecutor struct {
	*executor.MockExecutor
	refuse string
}

func (r *refusingExecutor) SetDir(path, owner string, mode uint32, create bool) error {
	if path == r.refuse {
		return errors.New("refused")
	}
	return r.MockExecutor.SetDir(path, owner, mode, create)
}

func hostWithDirs() *executor.MockExecutor {
	m := executor.NewMockExecutor()
	for _, d := range RequiredDirs {
		m.Dirs[d.Path] = true
	}
	for _, f := range []string{NftbanCLI, NftbanCoreBin, NftbandBin} {
		m.Files[f] = []byte("bin")
	}
	return m
}

// Until v1.241 the installer ran a script that only defined a function and logged success.
func TestSetPermissionsDoesTheWorkItReports(t *testing.T) {
	m := hostWithDirs()
	log := logging.New(t.TempDir()+"/i.log", false)
	SetPermissions(m, log)
	if m.CommandCalled("bash") {
		t.Error("SetPermissions ran a shell script")
	}
	for path, owner := range map[string]string{
		DataDir + "/reports/auditors": "root:nftban-auditor",
		NftbanCLI:                     "root:nftban",
		NftbanCoreBin:                 "root:nftban",
		NftbandBin:                    "root:nftban",
	} {
		if !m.CommandCalled("chown", owner, path) {
			t.Errorf("%s was not set to %s", path, owner)
		}
	}
	if log.WarnCount() != 0 {
		t.Errorf("warnings on a good host: %v", log.Warnings())
	}
}

func TestRefusedDirectoryIsReported(t *testing.T) {
	for name, run := range map[string]func(executor.Executor, *logging.Logger){
		"EnsureDirectories": EnsureDirectories, "SetPermissions": SetPermissions,
	} {
		path := DataDir + "/reports/auditors"
		log := logging.New(t.TempDir()+"/i.log", false)
		run(&refusingExecutor{hostWithDirs(), path}, log)
		if log.WarnCount() != 2 { // the path, and the total
			t.Errorf("%s: %d warnings, want 2: %v", name, log.WarnCount(), log.Warnings())
		}
	}
}

func TestEnsureDirectoriesSetsAuditorFiles(t *testing.T) {
	m := hostWithDirs()
	EnsureDirectories(m, logging.New(t.TempDir()+"/i.log", false))
	if !m.CommandCalled("setdirfiles", "root:nftban-auditor", "0660", DataDir+"/reports/auditors") {
		t.Error("files in reports/auditors were not set")
	}
}
