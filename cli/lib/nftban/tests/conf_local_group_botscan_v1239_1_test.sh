#!/usr/bin/env bash
# =============================================================================
# NFTBan v1.239.1 B1 — nftban.conf.local keeps root:nftban 0640 after every
# shell writer, and BotScan's resolver (run AS nftban) reads the new value
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="conf_local_group_botscan_v1239_1_test"
# meta:type="test"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-03"
# meta:description="v1.239.1 B1 (v1.239.0 RC R1/R2: `nftban config set` left nftban.conf.local root:root 0640, the User=nftban BotScan scanner could not read it, 'BotScan enforcement paused'). REAL CHAIN on a lab host as root: each shell writer of the central nftban.conf.local (core/nftban_config.sh nftban_config_set create/new-section/existing-section, nftban_config_reset, nftban_config_reset_all, nftban_config_set_global create; core/nftban_feeds.sh nftban_feeds_set_property) runs against a temp config tree → stat = root:nftban 0640 (fhs-spec file_permissions /etc/nftban *.local) → nftban_botscan_action_mode_resolve run AS nftban (runuser) returns the written mode with state 'valid', never 'paused'. The installer writer (render/config.go updateConfLocal) is covered by internal/installer/render/conf_local_group_v1239_1_test.go. Temp tree only; the host /etc/nftban is never touched."
# meta:input="None (temp config tree under /tmp)"
# meta:output="Pass/fail assertions; exit 0 all-pass, 1 any failure, 2 precondition missing"
# meta:depends="bash,runuser,stat,getent,awk"
# meta:inventory.files="cli/lib/nftban/core/nftban_config.sh,cli/lib/nftban/core/nftban_feeds.sh,cli/lib/nftban/lib/module_authority.sh"
# meta:inventory.binaries="runuser"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR"
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="root"
# meta:ta.id="conf_local_group_botscan_v1239_1_test"
# meta:ta.owner="botscan"
# meta:ta.module="botscan-action-mode"
# meta:ta.execution_class="ROOT_LAB"
# meta:ta.gate="lab-manual"
# meta:ta.hermetic="false"
# meta:ta.requires_root="true"
# meta:ta.requires_network="false"
# meta:ta.requires_systemd="false"
# meta:ta.requires_nftables="false"
# meta:ta.requires_package="false"
# =============================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
CONF_SH="$ROOT/cli/lib/nftban/core/nftban_config.sh"
FEEDS_SH="$ROOT/cli/lib/nftban/core/nftban_feeds.sh"
MA_SH="$ROOT/cli/lib/nftban/lib/module_authority.sh"
PASS=0; FAIL=0
ok(){ printf '  ✓ %s\n' "$1"; PASS=$((PASS+1)); }
no(){ printf '  ✗ %s — %s\n' "$1" "${2:-}"; FAIL=$((FAIL+1)); }

[[ $EUID -eq 0 ]] || { echo "PRECONDITION: needs root (chgrp nftban + runuser)"; exit 2; }
getent group nftban >/dev/null && getent passwd nftban >/dev/null \
    || { echo "PRECONDITION: user/group nftban missing"; exit 2; }
for f in "$CONF_SH" "$FEEDS_SH" "$MA_SH"; do [[ -f "$f" ]] || { echo "PRECONDITION: $f missing"; exit 2; }; done

# Temp tree readable by nftban (a repo under /root is not traversable by nftban).
WORK="$(mktemp -d /tmp/nftban-b1.XXXXXX)"; trap 'rm -rf "$WORK"' EXIT
chmod 0755 "$WORK"
mkdir -p "$WORK/lib"; cp "$MA_SH" "$WORK/lib/module_authority.sh"; chmod 0644 "$WORK/lib/module_authority.sh"
# nftban_feeds_set_property extracted (sourcing nftban_feeds.sh pulls /usr/lib/nftban libs).
awk '/^nftban_feeds_set_property\(\)[[:space:]]*\{/{d=1} d{print} d&&/^}/{exit}' "$FEEDS_SH" > "$WORK/feeds_fn.sh"
grep -q '^nftban_feeds_set_property()' "$WORK/feeds_fn.sh" || { echo "PRECONDITION: could not extract nftban_feeds_set_property"; exit 2; }

CFG="$WORK/etc"; LC="$CFG/nftban.conf.local"
new_tree(){
    rm -rf "$CFG"; mkdir -p "$CFG/conf.d/botscan"
    chown root:nftban "$CFG" "$CFG/conf.d" "$CFG/conf.d/botscan"; chmod 0750 "$CFG" "$CFG/conf.d" "$CFG/conf.d/botscan"
    printf 'BOTSCAN_ACTION_MODE="both"\n' > "$CFG/conf.d/botscan/main.conf"
    chown root:nftban "$CFG/conf.d/botscan/main.conf"; chmod 0640 "$CFG/conf.d/botscan/main.conf"
}
seed_lc(){  # a correct starting file, as the package/installer leaves it
    printf '# operator\nSSH_PORT=22\n' > "$LC"; chown root:nftban "$LC"; chmod 0640 "$LC"
}
# Run a writer exactly as the CLI does: root, the real file sourced, NFTBAN_CONFIG_DIR set.
w(){ ( export NFTBAN_CONFIG_DIR="$CFG"; unset NFTBAN_LOCAL_CONF
       # shellcheck source=/dev/null
       source "$CONF_SH" >/dev/null 2>&1
       # shellcheck source=/dev/null
       source "$WORK/feeds_fn.sh"; "$@" ) >/dev/null 2>"$WORK/err"; }
# Next real step: BotScan's resolver, run AS nftban.
resolve(){ runuser -u nftban -- env NFTBAN_CONFIG_DIR="$CFG" bash -c \
    "source '$WORK/lib/module_authority.sh' >/dev/null 2>&1; nftban_botscan_action_mode_resolve" 2>/dev/null; }
check(){  # check <id> <expected mode> <expected state>
    local id="$1" want="$2" wst="$3" st r m src s
    st="$(stat -c '%U:%G %a' "$LC" 2>/dev/null)"
    [[ "$st" == "root:nftban 640" ]] && ok "$id stat $st (fhs *.local)" || no "$id stat" "got '$st', want 'root:nftban 640'"
    r="$(resolve)"; IFS=$'\t' read -r m _ src s <<<"$r"
    if [[ "$m" == "$want" && "$s" == "$wst" ]]; then ok "$id scanner (as nftban) resolves mode=$m state=$s"
    else no "$id scanner (as nftban)" "got mode=$m state=$s src=$src (want $want/$wst; 'paused/unreadable' = the RC defect)"; fi
}

echo "== B1: shell writers of nftban.conf.local → stat → BotScan resolver as nftban =="
new_tree; seed_lc
w nftban_config_set botscan BOTSCAN_ACTION_MODE=alert;  check "W1 config_set (new section, mv :370)" alert valid
w nftban_config_set botscan BOTSCAN_ACTION_MODE=ban;    check "W2 config_set (existing section, mv :414)" ban valid
w nftban_config_reset botscan BOTSCAN_ACTION_MODE;      check "W3 config_reset (mv :460)" both valid
w nftban_config_set botscan BOTSCAN_ACTION_MODE=alert
w nftban_config_reset_all botscan;                      check "W4 config_reset_all (mv :507)" both valid
new_tree
w nftban_config_set botscan BOTSCAN_ACTION_MODE=alert;  check "W5 config_set creates the file (mv :354)" alert valid
new_tree
w nftban_config_set_global BOTSCAN_ACTION_MODE alert;   check "W6 config_set_global creates the file (cat >)" alert valid
new_tree; seed_lc
w nftban_config_set_global BOTSCAN_ACTION_MODE ban;     check "W7 config_set_global in place (sed -i)" ban valid
w nftban_feeds_set_property SPAMHAUS ENABLED true        # first call adds the section (>>)
w nftban_feeds_set_property SPAMHAUS ENABLED false;     check "W8 feeds_set_property (mv :326)" ban valid
grep -q '^FEED_SPAMHAUS_ENABLED="false"' "$LC" && ok "W8 feed value written" || no "W8 feed value" "$(cat "$LC")"

# Non-vacuity: a root:root file must make the same resolver report paused (the RC symptom).
chgrp root "$LC"; r="$(resolve)"; IFS=$'\t' read -r m _ _ s <<<"$r"
[[ "$m" == paused && "$s" == unreadable ]] && ok "N1 control: root:root file → resolver as nftban = paused/unreadable (RC symptom reproduced)" \
    || no "N1 control did not reproduce the RC symptom" "mode=$m state=$s"

echo
echo "=== PASS=$PASS FAIL=$FAIL ==="
[[ $FAIL -eq 0 ]]
