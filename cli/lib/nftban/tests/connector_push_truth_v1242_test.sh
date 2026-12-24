#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.242 - a connector push says success only after delivery
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
#
# meta:name="connector_push_truth_v1242_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-24"
# meta:description="CONNECTOR-PUSH-SAYS-SUCCESS-WITHOUT-DELIVERY. Runs the real push function in the conditional context of the dispatcher, where errexit is off. Syslog, Kafka and file: a missing program, a failed program and an unwritable file give a non-zero exit, a reason and no success line; a delivery still says success. Transports are stubs in a sealed PATH; no network."
#
# meta:inventory.files="cli/lib/nftban/cli/cmd_connector.sh"
# meta:inventory.binaries="bash"
# meta:inventory.env_vars="HBS_SUBJECT_ROOT"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# meta:ta.id="connector_push_truth_v1242_test"
# meta:ta.owner="connector"
# meta:ta.module="connector"
# meta:ta.execution_class="CI_HERMETIC_SHELL"
# meta:ta.gate="ci-bash"
# meta:ta.blocking="true"
# meta:ta.timeout="60"
# meta:ta.hermetic="true"
# meta:ta.requires_root="false"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${HBS_SUBJECT_ROOT:-$(cd "$TEST_DIR/../../../.." && pwd)}"
LIB="$REPO/cli/lib/nftban"
echo "subject: $REPO"
PASS=0; FAIL=0
eq(){ if [[ "$1" == "$2" ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- want '$2', got '$1'"; fi; }
has(){ if [[ "$1" == *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is not in: ${1:0:400}"; fi; }
hasnt(){ if [[ "$1" != *"$2"* ]]; then PASS=$((PASS+1)); echo "  [PASS] $3"; else FAIL=$((FAIL+1)); echo "  [FAIL] $3 -- '$2' is in: ${1:0:400}"; fi; }
SB=$(mktemp -d); trap 'rm -rf "${SB:?}"' EXIT

mkdir -p "$SB/base" "$SB/etc/connectors"
for b in bash sh env date hostname cat grep sed awk tr cut head tail mktemp rm mkdir chmod dirname basename readlink id stat wc sort jq; do
    p=$(command -v "$b" 2>/dev/null) && ln -sf "$p" "$SB/base/$b"
done
conf(){ printf '%s\n' 'CONNECTOR_NAME="t"' 'CONNECTOR_ENABLED="true"' "$@" > "$SB/etc/connectors/t.conf"; }
stub(){ rm -rf "$SB/bin"; mkdir -p "$SB/bin"; [[ "$2" == absent ]] || { printf '#!/bin/sh\ncat > "%s/sent"\nexit %s\n' "$SB" "$2" > "$SB/bin/$1"; chmod 755 "$SB/bin/$1"; }; rm -f "$SB/sent"; }
push(){ PATH="$SB/bin:$SB/base" NFTBAN_LIB_DIR="$LIB" NFTBAN_CONFIG_DIR="$SB/etc" bash -c 'source "$1" >/dev/null 2>&1; if _cmd_connector_push t; then exit 0; else exit $?; fi' _ "$LIB/cli/cmd_connector.sh" 2>&1; echo "rc=$?"; }
check(){ # <label> <tool> <success text>
    local o
    stub "$2" 0; o=$(push); has "$o" "$3" "$1: delivered -> success line"; has "$o" "rc=0" "$1: delivered -> exit 0"
    has "$(cat "$SB/sent" 2>/dev/null)" "Test event from NFTBan" "$1: the program got the event"
    stub "$2" absent; o=$(push); hasnt "$o" "$3" "$1: program missing -> no success line"; hasnt "$o" "rc=0" "$1: program missing -> exit not 0"
    stub "$2" 7; o=$(push); hasnt "$o" "$3" "$1: program failed -> no success line"; has "$o" "Failed to push" "$1: program failed -> reason"; hasnt "$o" "rc=0" "$1: program failed -> exit not 0"
}
conf 'CONNECTOR_TYPE="syslog"' 'CONNECTOR_SYSLOG_HOST="127.0.0.1"' 'CONNECTOR_SYSLOG_PORT="5514"' 'CONNECTOR_SYSLOG_PROTO="tcp"'
check "syslog tcp" nc "Event pushed to syslog"
conf 'CONNECTOR_TYPE="syslog"' 'CONNECTOR_SYSLOG_HOST="127.0.0.1"' 'CONNECTOR_SYSLOG_PORT="5514"' 'CONNECTOR_SYSLOG_PROTO="udp"'
check "syslog udp" nc "Event pushed to syslog"
stub nc 0; has "$(push)" "does not confirm" "syslog udp: the text says that UDP gives no confirmation"
conf 'CONNECTOR_TYPE="kafka"' 'CONNECTOR_KAFKA_BROKERS="127.0.0.1:9092"' 'CONNECTOR_KAFKA_TOPIC="t"'
check "kafka" kafka-console-producer.sh "Event pushed to Kafka"
conf 'CONNECTOR_TYPE="file"' "CONNECTOR_FILE_PATH=\"$SB/out.json\"" 'CONNECTOR_FILE_FORMAT="json"'
o=$(push); has "$o" "Event written to" "file: written -> success line"; has "$(cat "$SB/out.json")" "Test event" "file: the event is in the file"
mkdir "$SB/dir.json"; conf 'CONNECTOR_TYPE="file"' "CONNECTOR_FILE_PATH=\"$SB/dir.json\"" 'CONNECTOR_FILE_FORMAT="json"'
o=$(push); hasnt "$o" "Event written to" "file: not writable -> no success line"; hasnt "$o" "rc=0" "file: not writable -> exit not 0"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
