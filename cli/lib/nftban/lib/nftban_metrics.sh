#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="nftban_metrics" meta:type="lib" meta:version="1.39.0" meta:owner="Antonios Voulvoulis <contact@nftban.com>" meta:description="Shared helper functions for metrics stack (Prometheus or VictoriaMetrics)"
# meta:inventory.files=""
# meta:inventory.binaries="systemctl,curl"
# meta:inventory.env_vars="NFTBAN_CONFIG_DIR,NFTBAN_LIB_DIR"
# meta:inventory.config_files="/etc/nftban/nftban.conf"
# meta:inventory.systemd_units="prometheus.service,node_exporter.service,nftban-unified-exporter.timer"
# meta:inventory.network="localhost:9090,localhost:9100,localhost:8428"
# meta:inventory.privileges="root"

set -Eeuo pipefail

# Bootstrap paths
: "${NFTBAN_CONFIG_DIR:=/etc/nftban}"
: "${NFTBAN_DATA_DIR:=/var/lib/nftban}"

# Load main configuration (service names, paths)
if [[ -f "${NFTBAN_CONFIG_DIR}/nftban.conf" ]]; then
    source "${NFTBAN_CONFIG_DIR}/nftban.conf" || true
fi

# Load distro helpers if not already loaded
if ! command -v nftban_distro_get_service &>/dev/null; then
    if [[ -f "${NFTBAN_LIB_DIR}/lib/nftban_distro.sh" ]]; then
        source "${NFTBAN_LIB_DIR}/lib/nftban_distro.sh" || return 1
    fi
fi

# ==============================================================================
# v1.241 (row 1327, owner 2026-12-22): NFTBan publishes ONE file, <NFTBan textfile dir>/nftban.prom
# (unified exporter, the only writer). A node exporter that does not read that directory does not
# serve NFTBan series (Debian/Ubuntu/EPEL prometheus-node-exporter read /var/lib/prometheus/
# node-exporter). The batch-5 symlink into that directory is REVOKED: NFTBan never writes into
# another package's directory or configuration. Instead the INSTALLED exporter is probed
# (read-only) and, only when every fact is known and consistent, the exact ARGS line is PRINTED
# for the operator. Decisions follow from measured capability, never from a distro/version table;
# anything unknown or contradictory = UNKNOWN = status only.
# ==============================================================================

# _nftban_metrics_prom_target : the file the unified exporter publishes (same defaults).
_nftban_metrics_prom_target() {
    printf '%s/%s\n' "${NFTBAN_PROMETHEUS_TEXTFILE_DIR:-/var/lib/node_exporter/textfile_collector}" \
        "${NFTBAN_PROMETHEUS_OUTPUT_FILE:-nftban.prom}"
}

_nftban_metrics_kv() { printf '%s\n' "$@"; }
# _nftban_metrics_read_cmdline <pid> : the NUL-separated argv of a process (fails if unreadable).
_nftban_metrics_read_cmdline() { [[ -r "/proc/$1/cmdline" ]] && cat -- "/proc/$1/cmdline"; }

# _nftban_metrics_exporter_probe [unit] : D1-D7, read-only (no write, no restart). Prints
# key=value lines: state= NO_EXPORTER|UNKNOWN|TEXTFILE_OFF|INTEGRATED|MULTI|SINGLE, unit=,
# dir= (one line per directory the running exporter reads), printable=0|1, envfile=,
# newargs= (MULTI+printable only), reason= (UNKNOWN only).
_nftban_metrics_exporter_probe() {
    local unit="${1:-}" u pid exe own help="" hb="" cap="" a i ext
    local IFS=$' \t\n'   # the CLI may run with another IFS; word splitting of ARGS is systemd's
    local -a argv=() dirs=() cand=()
    own=$(_nftban_metrics_prom_target); own="${own%/*}"
    # D1 the active exporter unit (existing name list of nftban_metrics_start_stack)
    if [[ -z "$unit" ]]; then
        u=$(nftban_distro_get_service node_exporter 2>/dev/null) || u=""
        [[ -n "$u" ]] && cand+=("$u")
        cand+=(prometheus-node-exporter node_exporter node-exporter)
        for u in "${cand[@]}"; do
            systemctl is-active --quiet "$u" 2>/dev/null && { unit="$u"; break; }
        done
        [[ -n "$unit" ]] || { _nftban_metrics_kv "state=NO_EXPORTER"; return 0; }
    fi
    _nftban_metrics_kv "unit=$unit"
    # D2 what RUNS: the main process' argv; the executable is argv[0] as systemd started it (the
    # INSTALLED path, readable by an operator too), else /proc/<pid>/exe (root only)
    pid=$(systemctl show -p MainPID --value "$unit" 2>/dev/null) || pid=""
    if [[ ! "$pid" =~ ^[1-9][0-9]*$ ]] || ! mapfile -d '' -t argv < <(_nftban_metrics_read_cmdline "$pid") \
       || [[ ${#argv[@]} -eq 0 ]]; then
        _nftban_metrics_kv "state=UNKNOWN" "reason=main process of $unit not readable"; return 0
    fi
    exe="${argv[0]}"
    [[ "$exe" == /* && -x "$exe" ]] || exe=$(readlink "/proc/$pid/exe" 2>/dev/null) || exe=""
    if [[ -z "$exe" || ! -x "$exe" ]]; then
        _nftban_metrics_kv "state=UNKNOWN" "reason=executable of $unit not readable"; return 0
    fi
    # D3 textfile collector on?
    ext=0
    for a in "${argv[@]:1}"; do
        [[ "$a" == --no-collector.textfile ]] && { _nftban_metrics_kv "state=TEXTFILE_OFF"; return 0; }
        [[ "$a" == --collector.textfile ]] && ext=1
    done
    for a in "${argv[@]:1}"; do
        [[ "$a" == --collector.disable-defaults && $ext -eq 0 ]] && { _nftban_metrics_kv "state=TEXTFILE_OFF"; return 0; }
    done
    # D4 the directories it reads: argv, else the default its own --help prints
    for (( i = 1; i < ${#argv[@]}; i++ )); do
        a="${argv[i]}"
        if [[ "$a" == --collector.textfile.directory=* ]]; then dirs+=("${a#*=}")
        elif [[ "$a" == --collector.textfile.directory ]]; then (( i + 1 < ${#argv[@]} )) && dirs+=("${argv[i+1]}"); i=$(( i + 1 ))
        fi
    done
    help=$(timeout 5 "$exe" --help 2>&1) || true
    # the flag's help block: its line plus the description lines up to the next flag
    hb=$(awk '/^[[:space:]]*--collector\.textfile\.directory[=[:space:]]/ { p = 1; print; next }
              p && /^[[:space:]]*--/ { exit } p { print }' <<<"$help")
    if [[ ${#dirs[@]} -eq 0 ]]; then
        a=$(awk 'NR == 1 { sub(/^[[:space:]]*--collector\.textfile\.directory=?/, ""); sub(/[[:space:]].*$/, ""); gsub(/"/, ""); print }' <<<"$hb")
        [[ -n "$a" ]] || { _nftban_metrics_kv "state=UNKNOWN" "reason=the textfile directory of $unit could not be determined"; return 0; }
        dirs=("$a")
    fi
    for a in "${dirs[@]}"; do _nftban_metrics_kv "dir=$a"; done
    # D5 already reads NFTBan's directory
    for a in "${dirs[@]}"; do
        [[ "${a%/}" == "${own%/}" ]] && { _nftban_metrics_kv "state=INTEGRATED"; return 0; }
    done
    # D6 capability, as the installed binary states it
    if [[ -z "$hb" ]]; then
        _nftban_metrics_kv "state=UNKNOWN" "reason=$exe --help does not describe --collector.textfile.directory"; return 0
    elif grep -q '(repeatable)' <<<"$hb"; then cap=MULTI
    else
        _nftban_metrics_kv "state=SINGLE"; return 0
    fi
    _nftban_metrics_kv "state=$cap"
    # D7 printable: ExecStart = "<path> $ARGS", ONE EnvironmentFile, no drop-in, no ARGS in
    # Environment=, and the file's ARGS = the running arguments (else: edited, not restarted)
    local es envf dropin envv line val
    local -a tok=() keep=()
    es=$(systemctl show -p ExecStart --value "$unit" 2>/dev/null) || es=""
    envf=$(systemctl show -p EnvironmentFiles --value "$unit" 2>/dev/null) || envf=""
    dropin=$(systemctl show -p DropInPaths --value "$unit" 2>/dev/null) || dropin=""
    envv=$(systemctl show -p Environment --value "$unit" 2>/dev/null) || envv=""
    if [[ $(grep -c 'argv\[\]=' <<<"$es") -ne 1 || ! "$es" =~ argv\[\]=[^[:space:]]+[[:space:]]+\$\{?ARGS\}?[[:space:]]*\; ]] \
       || [[ $(grep -c . <<<"$envf") -ne 1 || -n "$dropin" || "$envv" == *ARGS=* ]]; then
        _nftban_metrics_kv "printable=0"; return 0
    fi
    envf="${envf%% (*}"; envf="${envf#-}"
    line=$(grep -E '^[[:space:]]*ARGS=' "$envf" 2>/dev/null | tail -n 1) || line=""
    val="${line#*ARGS=}"
    if [[ "$val" =~ ^\"([^\"]*)\"[[:space:]]*$ || "$val" =~ ^\'([^\']*)\'[[:space:]]*$ ]]; then val="${BASH_REMATCH[1]}"
    elif [[ "$val" =~ [\"\'] ]]; then _nftban_metrics_kv "printable=0"; return 0
    fi
    if [[ -z "$line" || "$val" == *[\$\`\\]* || "$(grep -cE '^[[:space:]]*ARGS=' "$envf")" -ne 1 ]]; then
        _nftban_metrics_kv "printable=0"; return 0
    fi
    read -r -a tok <<<"$val" || true
    if [[ "${tok[*]-}" != "${argv[*]:1}" ]]; then
        _nftban_metrics_kv "printable=0"; return 0
    fi
    for (( i = 0; i < ${#tok[@]}; i++ )); do
        a="${tok[i]}"
        [[ "$a" == --collector.textfile.directory=* ]] && continue
        [[ "$a" == --collector.textfile.directory ]] && { i=$(( i + 1 )); continue; }
        keep+=("$a")
    done
    for a in "${dirs[@]}" "$own"; do keep+=("--collector.textfile.directory=$a"); done
    _nftban_metrics_kv "printable=1" "envfile=$envf" "newargs=${keep[*]}"
}

# _nftban_metrics_exporter_report <probe output> : the operator text (no write, no restart).
_nftban_metrics_exporter_report() {
    local probe="$1" st unit own dirs
    own=$(_nftban_metrics_prom_target); own="${own%/*}"
    st=$(sed -n 's/^state=//p' <<<"$probe"); unit=$(sed -n 's/^unit=//p' <<<"$probe")
    dirs=$(sed -n 's/^dir=//p' <<<"$probe" | paste -sd, - | sed 's/,/, /g')
    case "$st" in
        INTEGRATED) echo "  ✓ $unit reads $own" ;;
        MULTI)
            if [[ "$(sed -n 's/^printable=//p' <<<"$probe")" == 1 ]]; then
                echo "  ℹ️  NFTBan metrics are not scraped by $unit (it reads ${dirs}). Nothing was changed."
                echo "     To add NFTBan's directory, as root, set in $(sed -n 's/^envfile=//p' <<<"$probe"):"
                echo "       ARGS=\"$(sed -n 's/^newargs=//p' <<<"$probe")\""
                echo "     then: systemctl restart $unit"
            else
                echo "  ℹ️  NFTBan metrics are not scraped by $unit (it reads ${dirs}). Nothing was changed."
                echo "     Its start command is customised: add --collector.textfile.directory=$own where you set its arguments, then restart it."
            fi ;;
        SINGLE) echo "  ℹ️  NFTBan metrics produced; integration with this node_exporter not completed; other applications' metrics unaffected" ;;
        TEXTFILE_OFF) echo "  ℹ️  $unit has its textfile collector off: NFTBan metrics are not scraped by it. Nothing was changed." ;;
        UNKNOWN) echo "  ℹ️  Integration with ${unit:-the node exporter} could not be determined ($(sed -n 's/^reason=//p' <<<"$probe")); nothing was changed." ;;
        *) : ;;
    esac
}

# _nftban_metrics_exporter_oneline <probe output> : the same facts as ONE status line; prints
# nothing for INTEGRATED/NO_EXPORTER. The SINGLE text is the owner's wording (2026-12-22).
_nftban_metrics_exporter_oneline() {
    local probe="$1" own unit
    own=$(_nftban_metrics_prom_target); own="${own%/*}"; unit=$(sed -n 's/^unit=//p' <<<"$probe")
    case "$(sed -n 's/^state=//p' <<<"$probe")" in
        MULTI)
            if [[ "$(sed -n 's/^printable=//p' <<<"$probe")" == 1 ]]; then
                printf 'nftban metrics not scraped by the distro exporter: set in %s: ARGS="%s", then: systemctl restart %s\n' \
                    "$(sed -n 's/^envfile=//p' <<<"$probe")" "$(sed -n 's/^newargs=//p' <<<"$probe")" "$unit"
            else
                printf 'nftban metrics not scraped by the distro exporter: add --collector.textfile.directory=%s to the arguments of %s, then restart it\n' "$own" "$unit"
            fi ;;
        SINGLE) echo "NFTBan metrics produced; integration with this node_exporter not completed; other applications' metrics unaffected" ;;
        TEXTFILE_OFF) echo "$unit has its textfile collector off" ;;
        UNKNOWN) echo "integration with ${unit:-the node exporter} could not be determined ($(sed -n 's/^reason=//p' <<<"$probe"))" ;;
        *) : ;;
    esac
}

# _nftban_metrics_remove_old_link <probe output> <verbose> : remove the symlink the batch-5 build
# created (<distro dir>/nftban.prom -> NFTBan's file). Only in a directory the running exporter
# confirmed (probe dir=), only a symlink whose target is byte-equal to NFTBan's file, never a
# regular file or another link, never followed (find -type l -lname ... -delete acts on the
# entry itself). Idempotent: nothing to remove = no output, rc 0.
_nftban_metrics_remove_old_link() {
    local probe="$1" verbose="${2:-true}" target own d gone
    target=$(_nftban_metrics_prom_target); own="${target%/*}"
    [[ "$target" == /* && "$target" != *[\*\?\[\\]* ]] || return 0
    while IFS= read -r d; do
        [[ "$d" == /* && "${d%/}" != "${own%/}" && -d "$d" && ! -L "$d" && "$d" != *[\*\?\[]* ]] || continue
        gone=$(find "$d" -mindepth 1 -maxdepth 1 -name "${target##*/}" -type l -lname "$target" -print -delete 2>/dev/null) || gone=""
        [[ -n "$gone" && "$verbose" == "true" ]] && echo "  ✓ Removed the old NFTBan link $gone"
    done < <(sed -n 's/^dir=//p' <<<"$probe")
    return 0
}

# ==============================================================================
# Shared: Start Prometheus Stack (used by both gui and metrics commands)
# ==============================================================================
nftban_metrics_start_stack() {
    # Start Node Exporter, Prometheus, and NFTBan metrics exporter
    # Returns: 0 on success, 1 on failure

    local verbose="${1:-true}"  # Show output by default

    # Create textfile collector directory with correct ownership (no -R needed)
    install -d -o nftban -g nftban -m 0755 /var/lib/node_exporter/textfile_collector 2>/dev/null || \
        mkdir -p /var/lib/node_exporter/textfile_collector || return 1
    chown nftban:nftban /var/lib/node_exporter/textfile_collector 2>/dev/null || true

    # Start Node Exporter (get service name from distro config, fallback to common names)
    local node_exporter_started=false
    local node_exporter_service=""

    # First try distro config
    node_exporter_service=$(nftban_distro_get_service node_exporter 2>/dev/null || echo "")

    # Build list of services to try (distro config first, then common fallbacks)
    local services_to_try=()
    [[ -n "$node_exporter_service" ]] && services_to_try+=("$node_exporter_service")
    services_to_try+=("prometheus-node-exporter" "node_exporter" "node-exporter")

    for svc in "${services_to_try[@]}"; do
        # Check if service exists (avoid pipefail issues with grep)
        if systemctl list-unit-files "${svc}.service" &>/dev/null; then
            node_exporter_service="$svc"
            systemctl enable "$svc" &>/dev/null || true
            systemctl restart "$svc" &>/dev/null || true
            sleep 1  # Give service time to start
            if systemctl is-active "$svc" &>/dev/null; then
                node_exporter_started=true
                break
            fi
        fi
    done

    if [[ "$node_exporter_started" == "true" ]]; then
        [[ "$verbose" == "true" ]] && echo "  ✓ Node Exporter running ($node_exporter_service)"
        # v1.241: read-only probe; remove only NFTBan's own old link; print, never edit
        local _probe; _probe=$(_nftban_metrics_exporter_probe "$node_exporter_service") || _probe=""
        _nftban_metrics_remove_old_link "$_probe" "$verbose"
        [[ "$verbose" == "true" ]] && _nftban_metrics_exporter_report "$_probe"
    else
        [[ "$verbose" == "true" ]] && echo "  ❌ Node Exporter service not found"
        return 1
    fi

    # Start Prometheus (get service name from distro config)
    local prometheus_service
    prometheus_service=$(nftban_distro_get_service prometheus 2>/dev/null || echo "prometheus")

    # Check if service exists (avoid pipefail issues with grep)
    if systemctl list-unit-files "${prometheus_service}.service" &>/dev/null; then
        systemctl enable "$prometheus_service" &>/dev/null || true
        systemctl restart "$prometheus_service" &>/dev/null || true
        sleep 1  # Give service time to start
        if systemctl is-active "$prometheus_service" &>/dev/null; then
            [[ "$verbose" == "true" ]] && echo "  ✓ Prometheus running ($prometheus_service)"
        else
            [[ "$verbose" == "true" ]] && echo "  ❌ Prometheus failed to start"
            return 1
        fi
    else
        [[ "$verbose" == "true" ]] && echo "  ❌ Prometheus service not found"
        return 1
    fi

    # Start NFTBan metrics exporter timer
    local metrics_timer="${NFTBAN_TIMER_METRICS_EXPORTER:-nftban-unified-exporter.timer}"
    local metrics_svc="${NFTBAN_SERVICE_METRICS_EXPORTER:-nftban-unified-exporter.service}"
    # Use systemctl list-unit-files with specific unit name (avoids pipefail issues with grep)
    if systemctl list-unit-files "$metrics_timer" &>/dev/null; then
        # Enable and start timer (use start, not restart for timers)
        systemctl enable "$metrics_timer" 2>/dev/null || true
        systemctl start "$metrics_timer" 2>/dev/null || true
        # Trigger one immediate collection
        systemctl start "$metrics_svc" 2>/dev/null || true
        if systemctl is-active --quiet "$metrics_timer" 2>/dev/null; then
            [[ "$verbose" == "true" ]] && echo "  ✓ Metrics collection timer enabled (60s interval)"
        else
            [[ "$verbose" == "true" ]] && echo "  ⚠️  Timer failed to start - check: systemctl status $metrics_timer"
        fi
    else
        [[ "$verbose" == "true" ]] && echo "  ⚠️  $metrics_timer not installed"
    fi

    return 0
}

# ==============================================================================
# Shared: Stop Prometheus Stack
# ==============================================================================
nftban_metrics_stop_stack() {
    # Stop Node Exporter, Prometheus, and NFTBan metrics exporter
    # Returns: 0 on success

    local verbose="${1:-true}"  # Show output by default

    # Stop NFTBan metrics exporter
    local metrics_timer="${NFTBAN_TIMER_METRICS_EXPORTER:-nftban-unified-exporter.timer}"
    local metrics_svc="${NFTBAN_SERVICE_METRICS_EXPORTER:-nftban-unified-exporter.service}"
    if systemctl list-unit-files 2>/dev/null | grep -q "$metrics_timer"; then
        systemctl stop "$metrics_timer" &>/dev/null || true
        systemctl stop "$metrics_svc" &>/dev/null || true
        systemctl disable "$metrics_timer" &>/dev/null || true
        [[ "$verbose" == "true" ]] && echo "  ✓ NFTBan metrics exporter stopped"
    fi

    # v1.241: remove the batch-5 link, only NFTBan's own and only while the exporter still runs (its directory is confirmed)
    _nftban_metrics_remove_old_link "$(_nftban_metrics_exporter_probe || true)" "$verbose"

    # Stop Prometheus
    local prometheus_service
    prometheus_service=$(nftban_distro_get_service prometheus 2>/dev/null || echo "prometheus")
    if systemctl list-unit-files "${prometheus_service}.service"; then
        systemctl stop "$prometheus_service" &>/dev/null || true
        systemctl disable "$prometheus_service" &>/dev/null || true
        [[ "$verbose" == "true" ]] && echo "  ✓ Prometheus stopped"
    fi

    # Stop Node Exporter
    local node_exporter_service
    node_exporter_service=$(nftban_distro_get_service node_exporter 2>/dev/null || echo "prometheus-node-exporter")
    if systemctl list-unit-files "${node_exporter_service}.service"; then
        systemctl stop "$node_exporter_service" &>/dev/null || true
        systemctl disable "$node_exporter_service" &>/dev/null || true
        [[ "$verbose" == "true" ]] && echo "  ✓ Node Exporter stopped"
    fi

    return 0
}

# ==============================================================================
# Shared: Check if metrics stack is running
# ==============================================================================
nftban_metrics_is_running() {
    # Check if all 3 services are running
    # Returns: 0 if all running, 1 if any stopped

    local prometheus_service
    prometheus_service=$(nftban_distro_get_service prometheus 2>/dev/null || echo "prometheus")

    local node_exporter_service
    node_exporter_service=$(nftban_distro_get_service node_exporter 2>/dev/null || echo "prometheus-node-exporter")

    local metrics_timer="${NFTBAN_TIMER_METRICS_EXPORTER:-nftban-unified-exporter.timer}"
    if systemctl is-active "$prometheus_service" &>/dev/null && \
       systemctl is-active "$node_exporter_service" &>/dev/null && \
       systemctl is-active "$metrics_timer" &>/dev/null; then
        return 0  # All running
    else
        return 1  # Some stopped
    fi
}

# ==============================================================================
# Shared: Check if metrics dependencies are installed
# ==============================================================================
nftban_metrics_check_deps() {
    # Check if Prometheus and Node Exporter are installed
    # Returns: 0 if all present, 1 if missing
    # Sets global: NFTBAN_METRICS_MISSING array with missing packages

    NFTBAN_METRICS_MISSING=()

    # Check Prometheus
    if ! command -v prometheus &>/dev/null; then
        NFTBAN_METRICS_MISSING+=("prometheus")
    fi

    # Check Node Exporter
    local node_exporter_service
    node_exporter_service=$(nftban_distro_get_service node_exporter 2>/dev/null || echo "prometheus-node-exporter")
    if ! systemctl list-unit-files "${node_exporter_service}.service"; then
        NFTBAN_METRICS_MISSING+=("node-exporter")
    fi

    if [[ ${#NFTBAN_METRICS_MISSING[@]} -gt 0 ]]; then
        return 1  # Missing packages
    else
        return 0  # All present
    fi
}

# ==============================================================================
# Shared: Install metrics dependencies
# ==============================================================================
nftban_metrics_install_deps() {
    # Install Prometheus and Node Exporter based on distro
    # Auto-detects if packages available in repos, falls back to binaries
    # Returns: 0 on success, 1 on failure

    local verbose="${1:-true}"

    # Detect distro
    local distro_id distro_version
    distro_id=$(grep "^ID=" /etc/os-release | cut -d= -f2 | tr -d '"')
    distro_version=$(grep "^VERSION_ID=" /etc/os-release | cut -d= -f2 | tr -d '"')

    [[ "$verbose" == "true" ]] && echo "  📦 Installing dependencies..."

    case "$distro_id" in
        debian|ubuntu)
            # Debian/Ubuntu have Prometheus in repos
            apt-get update -qq &>/dev/null || true
            if apt-get install -y prometheus prometheus-node-exporter &>/dev/null; then
                [[ "$verbose" == "true" ]] && echo "  ✓ Dependencies installed from APT repositories"
                return 0
            else
                [[ "$verbose" == "true" ]] && echo "  ⚠️  APT install failed, trying binary installation..."
                nftban_metrics_install_from_binaries "$verbose"
                return $?
            fi
            ;;
        centos|rhel|rocky|almalinux)
            # RHEL-family: Check if Prometheus available in repos
            if dnf search prometheus 2>/dev/null | grep -q "^prometheus\."; then
                # Available in repos (Fedora or custom repos)
                if dnf install -y prometheus golang-github-prometheus-node-exporter &>/dev/null || \
                   dnf install -y prometheus node-exporter &>/dev/null; then
                    [[ "$verbose" == "true" ]] && echo "  ✓ Dependencies installed from DNF repositories"
                    return 0
                fi
            fi

            # Not available in repos - install from binaries
            [[ "$verbose" == "true" ]] && echo "  ℹ️  Prometheus not available in $distro_id $distro_version repositories"
            [[ "$verbose" == "true" ]] && echo "  📥 Installing from official GitHub releases..."
            nftban_metrics_install_from_binaries "$verbose"
            return $?
            ;;
        fedora)
            # Fedora has Prometheus in repos
            if dnf install -y prometheus golang-github-prometheus-node-exporter &>/dev/null; then
                [[ "$verbose" == "true" ]] && echo "  ✓ Dependencies installed from DNF repositories"
                return 0
            else
                [[ "$verbose" == "true" ]] && echo "  ⚠️  DNF install failed, trying binary installation..."
                nftban_metrics_install_from_binaries "$verbose"
                return $?
            fi
            ;;
        *)
            [[ "$verbose" == "true" ]] && echo "  ⚠️  Unknown distribution: $distro_id"
            [[ "$verbose" == "true" ]] && echo "  📥 Attempting binary installation..."
            nftban_metrics_install_from_binaries "$verbose"
            return $?
            ;;
    esac
}

# ==============================================================================
# Shared: Install Prometheus from official binaries
# ==============================================================================
nftban_metrics_install_from_binaries() {
    # Install Prometheus and Node Exporter from official GitHub releases
    # Used when packages not available in distribution repositories
    # Returns: 0 on success, 1 on failure

    local verbose="${1:-true}"

    # Latest stable versions (update periodically)
    local prom_ver="2.54.1"
    local node_ver="1.8.2"
    # R17: Use mktemp for secure temp dirs (v1.19.12)
    local tmp_dir
    tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/nftban-metrics-install.XXXXXXXXXX")

    [[ "$verbose" == "true" ]] && echo ""
    [[ "$verbose" == "true" ]] && echo "  📦 Binary Installation Details:"
    [[ "$verbose" == "true" ]] && echo "     Prometheus: v${prom_ver}"
    [[ "$verbose" == "true" ]] && echo "     Node Exporter: v${node_ver}"
    [[ "$verbose" == "true" ]] && echo ""

    # v1.241: the download called wget only; a host without wget (Rocky 9 cloud image) failed
    # with "wget: command not found". wget as before when present, else curl; neither = a
    # clear message (no package is installed for this).
    local -a fetch=()
    if command -v wget >/dev/null 2>&1; then
        fetch=(wget -q)
    elif command -v curl >/dev/null 2>&1; then
        fetch=(curl -fsSLO)
    else
        [[ "$verbose" == "true" ]] && echo "  ❌ Cannot download Prometheus/Node Exporter: neither wget nor curl is installed (install one, then re-run: nftban metrics enable)"
        rm -rf "$tmp_dir"
        return 1
    fi

    # Create temp directory
    mkdir -p "$tmp_dir" || return 1
    cd "$tmp_dir" || return 1

    # Download Prometheus
    [[ "$verbose" == "true" ]] && echo "  ⬇️  Downloading Prometheus..."
    if ! "${fetch[@]}" "https://github.com/prometheus/prometheus/releases/download/v${prom_ver}/prometheus-${prom_ver}.linux-amd64.tar.gz"; then
        [[ "$verbose" == "true" ]] && echo "  ❌ Failed to download Prometheus"
        rm -rf "$tmp_dir"
        return 1
    fi

    # Download Node Exporter
    [[ "$verbose" == "true" ]] && echo "  ⬇️  Downloading Node Exporter..."
    if ! "${fetch[@]}" "https://github.com/prometheus/node_exporter/releases/download/v${node_ver}/node_exporter-${node_ver}.linux-amd64.tar.gz"; then
        [[ "$verbose" == "true" ]] && echo "  ❌ Failed to download Node Exporter"
        rm -rf "$tmp_dir"
        return 1
    fi

    # Extract archives
    [[ "$verbose" == "true" ]] && echo "  📦 Extracting archives..."
    tar xzf "prometheus-${prom_ver}.linux-amd64.tar.gz" || return 1
    tar xzf "node_exporter-${node_ver}.linux-amd64.tar.gz" || return 1

    # Install Prometheus binaries
    [[ "$verbose" == "true" ]] && echo "  📂 Installing binaries..."
    install -m 0755 "prometheus-${prom_ver}.linux-amd64/prometheus" /usr/local/bin/prometheus
    install -m 0755 "prometheus-${prom_ver}.linux-amd64/promtool" /usr/local/bin/promtool
    install -m 0755 "node_exporter-${node_ver}.linux-amd64/node_exporter" /usr/local/bin/node_exporter

    # Create Prometheus user if doesn't exist
    if ! id prometheus &>/dev/null; then
        useradd --system --no-create-home --shell /usr/sbin/nologin prometheus 2>/dev/null || true
    fi

    # Create directories with correct ownership (no -R needed for fresh dirs)
    install -d -o prometheus -g prometheus -m 0755 /etc/prometheus 2>/dev/null || mkdir -p /etc/prometheus
    install -d -o prometheus -g prometheus -m 0755 /var/lib/prometheus 2>/dev/null || mkdir -p /var/lib/prometheus
    install -d -o nftban -g nftban -m 0755 /var/lib/node_exporter/textfile_collector 2>/dev/null || \
        mkdir -p /var/lib/node_exporter/textfile_collector || return 1

    chown prometheus:prometheus /etc/prometheus /var/lib/prometheus 2>/dev/null || true
    chown nftban:nftban /var/lib/node_exporter /var/lib/node_exporter/textfile_collector 2>/dev/null || true

    # Create minimal Prometheus config if doesn't exist
    if [[ ! -f /etc/prometheus/prometheus.yml ]]; then
        cat > /etc/prometheus/prometheus.yml << 'PROMCONFIG'
global:
  scrape_interval: 15s
  evaluation_interval: 15s

scrape_configs:
  - job_name: 'prometheus'
    static_configs:
      - targets: ['localhost:9090']

  - job_name: 'node'
    static_configs:
      - targets: ['localhost:9100']

  - job_name: 'nftban'
    static_configs:
      - targets: ['localhost:9100']
    metric_relabel_configs:
      - source_labels: [__name__]
        regex: 'nftban_.*'
        action: keep
PROMCONFIG
        chown prometheus:prometheus /etc/prometheus/prometheus.yml
    fi

    # Create systemd services
    nftban_metrics_create_systemd_services "$verbose"

    # Cleanup
    cd / || return 1
    rm -rf "$tmp_dir"

    [[ "$verbose" == "true" ]] && echo "  ✅ Binary installation complete"
    [[ "$verbose" == "true" ]] && echo ""
    [[ "$verbose" == "true" ]] && echo "  ℹ️  Installed to /usr/local/bin/"
    [[ "$verbose" == "true" ]] && echo "     prometheus --version: $(prometheus --version 2>&1 | head -1)"
    [[ "$verbose" == "true" ]] && echo "     node_exporter --version: $(node_exporter --version 2>&1 | head -1)"

    return 0
}

# ==============================================================================
# Shared: Create systemd services for binary installation
# ==============================================================================
nftban_metrics_create_systemd_services() {
    # Create systemd service files for manually installed binaries
    # Called by nftban_metrics_install_from_binaries()

    local verbose="${1:-true}"

    [[ "$verbose" == "true" ]] && echo "  ⚙️  Creating systemd services..."

    # Prometheus service
    cat > /etc/systemd/system/prometheus.service << 'PROMSERVICE'
[Unit]
Description=Prometheus Time Series Database
Documentation=https://prometheus.io/docs/introduction/overview/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=prometheus
Group=prometheus
ExecStart=/usr/local/bin/prometheus \
  --config.file=/etc/prometheus/prometheus.yml \
  --storage.tsdb.path=/var/lib/prometheus/ \
  --web.console.templates=/etc/prometheus/consoles \
  --web.console.libraries=/etc/prometheus/console_libraries \
  --web.listen-address=0.0.0.0:9090

Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
PROMSERVICE

    # Node Exporter service (HLD: upstream name is node_exporter.service)
    cat > /etc/systemd/system/node_exporter.service << 'NODESERVICE'
[Unit]
Description=Prometheus Node Exporter
Documentation=https://github.com/prometheus/node_exporter
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=nftban
Group=nftban
ExecStart=/usr/local/bin/node_exporter \
  --collector.textfile.directory=/var/lib/node_exporter/textfile_collector

Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
NODESERVICE

    # Reload systemd
    systemctl daemon-reload

    [[ "$verbose" == "true" ]] && echo "  ✓ Systemd services created"
}

# ==============================================================================
# VictoriaMetrics: Start Stack
# ==============================================================================
nftban_metrics_start_stack_victoriametrics() {
    # Start Node Exporter, VictoriaMetrics, and NFTBan metrics exporter
    # Returns: 0 on success, 1 on failure

    local verbose="${1:-true}"  # Show output by default

    # Create textfile collector directory with correct ownership (no -R needed)
    install -d -o nftban -g nftban -m 0755 /var/lib/node_exporter/textfile_collector 2>/dev/null || \
        mkdir -p /var/lib/node_exporter/textfile_collector || return 1
    chown nftban:nftban /var/lib/node_exporter/textfile_collector 2>/dev/null || true

    # Start Node Exporter (get service name from distro config, fallback to common names)
    local node_exporter_started=false
    local node_exporter_service=""

    # First try distro config
    node_exporter_service=$(nftban_distro_get_service node_exporter 2>/dev/null || echo "")

    # Build list of services to try (distro config first, then common fallbacks)
    local services_to_try=()
    [[ -n "$node_exporter_service" ]] && services_to_try+=("$node_exporter_service")
    services_to_try+=("prometheus-node-exporter" "node_exporter" "node-exporter")

    for svc in "${services_to_try[@]}"; do
        # Check if service exists (avoid pipefail issues with grep)
        if systemctl list-unit-files "${svc}.service" &>/dev/null; then
            node_exporter_service="$svc"
            systemctl enable "$svc" &>/dev/null || true
            systemctl restart "$svc" &>/dev/null || true
            sleep 1  # Give service time to start
            if systemctl is-active "$svc" &>/dev/null; then
                node_exporter_started=true
                break
            fi
        fi
    done

    if [[ "$node_exporter_started" == "true" ]]; then
        [[ "$verbose" == "true" ]] && echo "  ✓ Node Exporter running ($node_exporter_service)"
        # v1.241: read-only probe; remove only NFTBan's own old link; print, never edit
        local _probe; _probe=$(_nftban_metrics_exporter_probe "$node_exporter_service") || _probe=""
        _nftban_metrics_remove_old_link "$_probe" "$verbose"
        [[ "$verbose" == "true" ]] && _nftban_metrics_exporter_report "$_probe"
    else
        [[ "$verbose" == "true" ]] && echo "  ❌ Node Exporter service not found"
        return 1
    fi

    # Start VictoriaMetrics
    if systemctl list-unit-files "victoriametrics.service" &>/dev/null; then
        systemctl enable victoriametrics &>/dev/null || true
        systemctl restart victoriametrics &>/dev/null || true
        if systemctl is-active victoriametrics &>/dev/null; then
            [[ "$verbose" == "true" ]] && echo "  ✓ VictoriaMetrics running"
        else
            [[ "$verbose" == "true" ]] && echo "  ❌ VictoriaMetrics failed to start"
            return 1
        fi
    else
        [[ "$verbose" == "true" ]] && echo "  ❌ VictoriaMetrics service not found"
        return 1
    fi

    # Start NFTBan metrics exporter timer
    local metrics_timer="${NFTBAN_TIMER_METRICS_EXPORTER:-nftban-unified-exporter.timer}"
    local metrics_svc="${NFTBAN_SERVICE_METRICS_EXPORTER:-nftban-unified-exporter.service}"
    # Use systemctl list-unit-files with specific unit name (avoids pipefail issues with grep)
    if systemctl list-unit-files "$metrics_timer" &>/dev/null; then
        # Enable and start timer (use start, not restart for timers)
        systemctl enable "$metrics_timer" 2>/dev/null || true
        systemctl start "$metrics_timer" 2>/dev/null || true
        # Trigger one immediate collection
        systemctl start "$metrics_svc" 2>/dev/null || true
        if systemctl is-active --quiet "$metrics_timer" 2>/dev/null; then
            [[ "$verbose" == "true" ]] && echo "  ✓ Metrics collection timer enabled (60s interval)"
        else
            [[ "$verbose" == "true" ]] && echo "  ⚠️  Timer failed to start - check: systemctl status $metrics_timer"
        fi
    else
        [[ "$verbose" == "true" ]] && echo "  ⚠️  $metrics_timer not installed"
    fi

    return 0
}

# ==============================================================================
# VictoriaMetrics: Stop Stack
# ==============================================================================
nftban_metrics_stop_stack_victoriametrics() {
    # Stop VictoriaMetrics, Node Exporter, and NFTBan metrics exporter
    # Returns: 0 on success

    local verbose="${1:-true}"  # Show output by default

    # Stop NFTBan metrics exporter
    local metrics_timer="${NFTBAN_TIMER_METRICS_EXPORTER:-nftban-unified-exporter.timer}"
    local metrics_svc="${NFTBAN_SERVICE_METRICS_EXPORTER:-nftban-unified-exporter.service}"
    if systemctl list-unit-files 2>/dev/null | grep -q "$metrics_timer"; then
        systemctl stop "$metrics_timer" &>/dev/null || true
        systemctl stop "$metrics_svc" &>/dev/null || true
        systemctl disable "$metrics_timer" &>/dev/null || true
        [[ "$verbose" == "true" ]] && echo "  ✓ NFTBan metrics exporter stopped"
    fi

    # v1.241: remove the batch-5 link, only NFTBan's own and only while the exporter still runs (its directory is confirmed)
    _nftban_metrics_remove_old_link "$(_nftban_metrics_exporter_probe || true)" "$verbose"

    # Stop VictoriaMetrics
    if systemctl list-unit-files "victoriametrics.service" &>/dev/null; then
        systemctl stop victoriametrics &>/dev/null || true
        systemctl disable victoriametrics &>/dev/null || true
        [[ "$verbose" == "true" ]] && echo "  ✓ VictoriaMetrics stopped"
    fi

    # Stop Node Exporter
    local node_exporter_service
    node_exporter_service=$(nftban_distro_get_service node_exporter 2>/dev/null || echo "prometheus-node-exporter")
    if systemctl list-unit-files "${node_exporter_service}.service"; then
        systemctl stop "$node_exporter_service" &>/dev/null || true
        systemctl disable "$node_exporter_service" &>/dev/null || true
        [[ "$verbose" == "true" ]] && echo "  ✓ Node Exporter stopped"
    fi

    return 0
}

# ==============================================================================
# VictoriaMetrics: Check if stack is running
# ==============================================================================
nftban_metrics_is_running_victoriametrics() {
    # Check if all 3 services are running
    # Returns: 0 if all running, 1 if any stopped

    local node_exporter_service
    node_exporter_service=$(nftban_distro_get_service node_exporter 2>/dev/null || echo "prometheus-node-exporter")

    local metrics_timer="${NFTBAN_TIMER_METRICS_EXPORTER:-nftban-unified-exporter.timer}"
    if systemctl is-active victoriametrics &>/dev/null && \
       systemctl is-active "$node_exporter_service" &>/dev/null && \
       systemctl is-active "$metrics_timer" &>/dev/null; then
        return 0  # All running
    else
        return 1  # Some stopped
    fi
}

# ==============================================================================
# VictoriaMetrics: Install VictoriaMetrics binary
# ==============================================================================
nftban_metrics_install_victoriametrics() {
    # Install VictoriaMetrics from official binary releases
    # Returns: 0 on success, 1 on failure

    local verbose="${1:-true}"

    [[ "$verbose" == "true" ]] && echo "  📥 Installing VictoriaMetrics..."

    # Check if already installed
    if [[ -f /usr/local/bin/victoria-metrics-prod ]]; then
        [[ "$verbose" == "true" ]] && echo "  ✓ VictoriaMetrics already installed"
        return 0
    fi

    # Run installation script
    if [[ -f "${NFTBAN_LIB_DIR}/setup/install_victoriametrics.sh" ]]; then
        if bash "${NFTBAN_LIB_DIR}/setup/install_victoriametrics.sh"; then
            [[ "$verbose" == "true" ]] && echo "  ✅ VictoriaMetrics installed successfully"
            return 0
        else
            [[ "$verbose" == "true" ]] && echo "  ❌ VictoriaMetrics installation failed"
            return 1
        fi
    else
        [[ "$verbose" == "true" ]] && echo "  ❌ VictoriaMetrics installation script not found"
        [[ "$verbose" == "true" ]] && echo "     Expected: ${NFTBAN_LIB_DIR}/setup/install_victoriametrics.sh"
        return 1
    fi
}

# ==============================================================================
# VictoriaMetrics: Check health
# ==============================================================================
nftban_metrics_check_victoriametrics_health() {
    # Check if VictoriaMetrics is responding
    # Returns: 0 if healthy, 1 if not

    local vm_url="${NFTBAN_VICTORIAMETRICS_URL:-http://127.0.0.1:8428}"

    if curl -sf "${vm_url}/health" &>/dev/null; then
        return 0
    else
        return 1
    fi
}

# Export all functions
export -f _nftban_metrics_prom_target
export -f _nftban_metrics_kv
export -f _nftban_metrics_read_cmdline
export -f _nftban_metrics_exporter_probe
export -f _nftban_metrics_exporter_report
export -f _nftban_metrics_exporter_oneline
export -f _nftban_metrics_remove_old_link
export -f nftban_metrics_start_stack
export -f nftban_metrics_stop_stack
export -f nftban_metrics_is_running
export -f nftban_metrics_check_deps
export -f nftban_metrics_install_deps
export -f nftban_metrics_install_from_binaries
export -f nftban_metrics_create_systemd_services
export -f nftban_metrics_start_stack_victoriametrics
export -f nftban_metrics_stop_stack_victoriametrics
export -f nftban_metrics_is_running_victoriametrics
export -f nftban_metrics_install_victoriametrics
export -f nftban_metrics_check_victoriametrics_health
