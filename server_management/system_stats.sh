#!/usr/bin/env bash
set -euo pipefail

#################################################
#                                               #
#   System & Hardware Inventory Collector       #
#   text | json | csv | prometheus output       #
#                                               #
#################################################
# Author:     Abdelwaheb Abderrahmene SEBA
# Maintainer: Abdelwaheb Abderrahmene SEBA
# Email:      abdelwaheb.seba@gmail.com

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

OUTPUT_FORMAT="${OUTPUT_FORMAT:-text}" # text | json | csv | prometheus
SAVE_TO_FILE="${SAVE_TO_FILE:-no}"
OUTPUT_FILE="${OUTPUT_FILE:-}"
METRIC_PREFIX="${METRIC_PREFIX:-iot}"
COLLECT_PUBLIC_IP="${COLLECT_PUBLIC_IP:-auto}" # auto | yes | no
TEXTFILE_DIR="${TEXTFILE_DIR:-/var/lib/node_exporter/textfile_collector}"
PUSHGATEWAY_URL="${PUSHGATEWAY_URL:-}"
PUSH_JOB="${PUSH_JOB:-infra_ops_toolkit}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Collect system, hardware, security and container facts in a machine-readable
form. Designed to run unattended from a systemd timer and to feed Prometheus
through the node_exporter textfile collector or the Pushgateway.

Options:
  -f, --format FORMAT     Output format: text, json, csv, prometheus (default: text)
  -o, --output FILE       Write output to FILE instead of stdout
      --textfile          Write Prometheus metrics atomically into TEXTFILE_DIR
                          (implies --format prometheus)
      --push              Push Prometheus metrics to PUSHGATEWAY_URL
                          (implies --format prometheus)
      --no-public-ip      Never perform an outbound call to resolve the public IP
  -h, --help              Show this help

Environment:
  OUTPUT_FORMAT           Same as --format
  OUTPUT_FILE             Same as --output
  METRIC_PREFIX           Prometheus metric namespace (default: iot)
  TEXTFILE_DIR            node_exporter textfile collector directory
                          (default: /var/lib/node_exporter/textfile_collector)
  PUSHGATEWAY_URL         e.g. http://prometheus-pushgateway:9091
  PUSH_JOB                Pushgateway job label (default: infra_ops_toolkit)
  COLLECT_PUBLIC_IP       auto | yes | no (default: auto, skipped for metrics)
  LOG_LEVEL               debug | info | warn | error

Examples:
  sudo $(basename "$0") --format json
  sudo $(basename "$0") --format prometheus
  sudo $(basename "$0") --textfile          # feeds node_exporter
  sudo PUSHGATEWAY_URL=http://pgw:9091 $(basename "$0") --push
EOF
}

WRITE_TEXTFILE=false
DO_PUSH=false

while (($#)); do
    case "$1" in
        -f | --format)
            OUTPUT_FORMAT="${2:?--format requires a value}"
            shift 2
            ;;
        -o | --output)
            OUTPUT_FILE="${2:?--output requires a value}"
            SAVE_TO_FILE=yes
            shift 2
            ;;
        --textfile)
            WRITE_TEXTFILE=true
            OUTPUT_FORMAT=prometheus
            shift
            ;;
        --push)
            DO_PUSH=true
            OUTPUT_FORMAT=prometheus
            shift
            ;;
        --no-public-ip)
            COLLECT_PUBLIC_IP=no
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            print_error "Unknown option: $1"
            usage >&2
            exit 2
            ;;
    esac
done

case "$OUTPUT_FORMAT" in
    text | json | csv | prometheus) ;;
    *)
        print_error "Invalid format '${OUTPUT_FORMAT}' (expected text|json|csv|prometheus)"
        exit 2
        ;;
esac

init_script --root

# Metrics runs are unattended: never block on a network round-trip by default.
if [[ "$COLLECT_PUBLIC_IP" == "auto" ]]; then
    if [[ "$OUTPUT_FORMAT" == "prometheus" ]]; then COLLECT_PUBLIC_IP=no; else COLLECT_PUBLIC_IP=yes; fi
fi

[[ -z "$OUTPUT_FILE" && "$SAVE_TO_FILE" == "yes" ]] \
    && OUTPUT_FILE="/tmp/system_stats_$(date +%Y%m%d_%H%M%S).${OUTPUT_FORMAT}"

# ---------------------------------------------------------------------------
# Collection
# ---------------------------------------------------------------------------
gather_system_info() {
    OS_FAMILY="$(detect_os)"
    OS_ID="$(detect_os_id)"
    OS_INFO="$(detect_os_pretty)"
    OS_VERSION="$(detect_os_version)"
    OS_CODENAME="$(detect_os_codename)"
    ARCH="$(detect_arch)"
    KERNEL="$(uname -r)"
    HOSTNAME_FQDN="$(get_fqdn)"

    # Uptime straight from the kernel, locale independent, unlike `uptime -p`.
    UPTIME_SECONDS="$(awk '{printf "%d", $1}' /proc/uptime 2>/dev/null || echo 0)"
    UPTIME="$(uptime -p 2>/dev/null || printf '%d seconds' "$UPTIME_SECONDS")"
    BOOT_TIME="$(date -u -d "@$(($(date +%s) - UPTIME_SECONDS))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo unknown)"

    read -r LOAD_1 LOAD_5 LOAD_15 _ </proc/loadavg
    LOAD_AVG="${LOAD_1} ${LOAD_5} ${LOAD_15}"

    # Memory in bytes from /proc/meminfo (kB units): avoids `free` output drift.
    MEM_TOTAL_KB="$(awk '/^MemTotal:/{print $2}' /proc/meminfo)"
    MEM_AVAILABLE_KB="$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)"
    MEM_FREE_KB="$(awk '/^MemFree:/{print $2}' /proc/meminfo)"
    SWAP_TOTAL_KB="$(awk '/^SwapTotal:/{print $2}' /proc/meminfo)"
    SWAP_FREE_KB="$(awk '/^SwapFree:/{print $2}' /proc/meminfo)"
    MEM_USED_KB=$((MEM_TOTAL_KB - MEM_AVAILABLE_KB))
    SWAP_USED_KB=$((SWAP_TOTAL_KB - SWAP_FREE_KB))

    TOTAL_MEM="$((MEM_TOTAL_KB / 1024)) MB"
    USED_MEM="$((MEM_USED_KB / 1024)) MB"
    FREE_MEM="$((MEM_FREE_KB / 1024)) MB"
    AVAILABLE_MEM="$((MEM_AVAILABLE_KB / 1024)) MB"

    # CPU. Parse `lscpu -J`/`lscpu -p` where available; the human-readable field
    # names changed in util-linux 2.38 ("CPU MHz" -> "CPU(s) scaling MHz").
    CPU_MODEL="$(awk -F: '/^model name/{gsub(/^[ \t]+/,"",$2); print $2; exit}' /proc/cpuinfo)"
    [[ -z "$CPU_MODEL" ]] && CPU_MODEL="$(LC_ALL=C lscpu 2>/dev/null | awk -F: '/Model name/{gsub(/^[ \t]+/,"",$2); print $2; exit}')"
    [[ -z "$CPU_MODEL" ]] && CPU_MODEL="unknown"

    CPU_COUNT="$(nproc --all 2>/dev/null || grep -c '^processor' /proc/cpuinfo)"
    CPU_ONLINE="$(nproc 2>/dev/null || echo "$CPU_COUNT")"
    CPU_SOCKETS="$(LC_ALL=C lscpu 2>/dev/null | awk -F: '/^Socket\(s\)/{gsub(/ /,"",$2); print $2; exit}')"
    CPU_CORES="$(LC_ALL=C lscpu 2>/dev/null | awk -F: '/^Core\(s\) per socket/{gsub(/ /,"",$2); print $2; exit}')"
    CPU_THREADS="$(LC_ALL=C lscpu 2>/dev/null | awk -F: '/^Thread\(s\) per core/{gsub(/ /,"",$2); print $2; exit}')"
    : "${CPU_SOCKETS:=1}" "${CPU_CORES:=$CPU_COUNT}" "${CPU_THREADS:=1}"

    # Current frequency: cpufreq sysfs first, then lscpu (either field spelling),
    # then /proc/cpuinfo.
    CPU_MHZ=""
    if [[ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq ]]; then
        CPU_MHZ="$(awk '{printf "%.2f", $1/1000}' /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq)"
    fi
    if [[ -z "$CPU_MHZ" ]]; then
        CPU_MHZ="$(LC_ALL=C lscpu 2>/dev/null | awk -F: '/CPU MHz|scaling MHz|CPU max MHz/{gsub(/ /,"",$2); print $2; exit}')"
    fi
    [[ -z "$CPU_MHZ" ]] && CPU_MHZ="$(awk -F: '/^cpu MHz/{gsub(/ /,"",$2); print $2; exit}' /proc/cpuinfo)"
    CPU_MHZ="$(to_number "${CPU_MHZ:-0}")"

    # Aggregate CPU utilisation since boot (userspace + system / total).
    CPU_UTIL_PCT="$(awk '/^cpu /{idle=$5+$6; total=0; for(i=2;i<=NF;i++) total+=$i; if(total>0) printf "%.2f", 100*(total-idle)/total; else print 0; exit}' /proc/stat)"

    # RAM hardware detail: dmidecode needs root and is absent in most VMs.
    RAM_TYPE="N/A"
    RAM_SPEED="N/A"
    if command_exists dmidecode && ! is_container; then
        RAM_TYPE="$(dmidecode --type 17 2>/dev/null | awk -F: '/^\tType:/{gsub(/ /,"",$2); if($2!="Unknown"&&$2!="None"){print $2; exit}}')"
        RAM_SPEED="$(dmidecode --type 17 2>/dev/null | awk -F: '/^\tSpeed:/{gsub(/^ /,"",$2); if($2!="Unknown"){print $2; exit}}')"
        : "${RAM_TYPE:=N/A}" "${RAM_SPEED:=N/A}"
    fi

    # Disk: POSIX output keeps the columns stable across coreutils versions.
    read -r _ DISK_TOTAL_KB DISK_USED_KB DISK_AVAIL_KB DISK_PERCENT _ < <(df -P -k / | tail -n1)
    DISK_PERCENT="${DISK_PERCENT%\%}"
    DISK_TOTAL="$((DISK_TOTAL_KB / 1024 / 1024)) GB"
    DISK_USED="$((DISK_USED_KB / 1024 / 1024)) GB"
    DISK_AVAILABLE="$((DISK_AVAIL_KB / 1024 / 1024)) GB"
    INODE_PERCENT="$(df -P -i / | tail -n1 | awk '{gsub(/%/,"",$5); print $5}')"

    # Network
    PRIVATE_IPS=""
    if command_exists ip; then
        PRIVATE_IPS="$(ip -4 -o addr show scope global 2>/dev/null \
            | awk '{split($4,a,"/"); print a[1]}' | tr '\n' ',' | sed 's/,$//')"
    elif command_exists hostname; then
        PRIVATE_IPS="$(hostname -I 2>/dev/null | tr ' ' ',' | sed 's/,*$//')"
    fi
    [[ -z "$PRIVATE_IPS" ]] && PRIVATE_IPS="N/A"
    PRIMARY_IFACE="$(get_primary_interface 2>/dev/null || echo N/A)"
    [[ -z "$PRIMARY_IFACE" ]] && PRIMARY_IFACE="N/A"

    PUBLIC_IP="N/A"
    if [[ "$COLLECT_PUBLIC_IP" == "yes" ]]; then
        PUBLIC_IP="$(get_public_ip 2>/dev/null || echo N/A)"
    fi

    # Platform
    if command_exists systemd-detect-virt; then
        VIRT_TYPE="$(systemd-detect-virt 2>/dev/null || echo none)"
    elif command_exists virt-what; then
        VIRT_TYPE="$(virt-what 2>/dev/null | head -n1 || echo none)"
    else
        VIRT_TYPE="unknown"
    fi
    is_container && IN_CONTAINER="yes" || IN_CONTAINER="no"

    # Security posture
    SELINUX_STATUS="$(selinux_status)"
    APPARMOR_STATUS="$(apparmor_status)"
    FIREWALL="$(detect_firewall)"
    SECURE_BOOT="unknown"
    if command_exists mokutil; then
        SECURE_BOOT="$(mokutil --sb-state 2>/dev/null | awk '/SecureBoot/{print tolower($2); exit}' || echo unknown)"
    elif [[ -d /sys/firmware/efi ]]; then
        SECURE_BOOT="efi-unknown"
    else
        SECURE_BOOT="legacy-bios"
    fi
    FIPS_ENABLED="$([[ -r /proc/sys/crypto/fips_enabled ]] && cat /proc/sys/crypto/fips_enabled || echo 0)"

    # Pending security updates (cheap, cache-only, never hits the network).
    PENDING_UPDATES="-1"
    case "$OS_FAMILY" in
        debian)
            if command_exists apt-get; then
                # `grep -c` prints its count and *also* exits 1 when that
                # count is zero, so `|| echo 0` would append a second line and
                # corrupt the JSON. `|| true` swallows the status only.
                PENDING_UPDATES="$(apt-get -s -o Debug::NoLocking=true upgrade 2>/dev/null | grep -c '^Inst ' || true)"
            fi
            ;;
        rhel)
            if command_exists dnf || command_exists dnf5; then
                PENDING_UPDATES="$("$(get_package_manager)" -C --quiet check-update 2>/dev/null | grep -cE '^[a-zA-Z0-9]' || true)"
            fi
            ;;
    esac

    # Whatever the package manager did, the value has to be a bare integer:
    # it is emitted unquoted into both JSON and the Prometheus exposition.
    [[ "$PENDING_UPDATES" =~ ^[0-9]+$ ]] || PENDING_UPDATES="-1"

    # Reboot required?
    REBOOT_REQUIRED="no"
    if [[ -f /var/run/reboot-required || -f /run/reboot-required ]]; then
        REBOOT_REQUIRED="yes"
    elif command_exists needs-restarting && needs-restarting -r >/dev/null 2>&1; then
        :
    elif command_exists needs-restarting; then
        REBOOT_REQUIRED="yes"
    fi

    # Container runtimes
    DOCKER_VERSION="N/A"
    command_exists docker && DOCKER_VERSION="$(docker --version 2>/dev/null | awk '{gsub(/,$/,"",$3); print $3}' || echo installed)"
    PODMAN_VERSION="N/A"
    command_exists podman && PODMAN_VERSION="$(podman --version 2>/dev/null | awk '{print $3}' || echo installed)"
    KUBELET_VERSION="N/A"
    command_exists kubelet && KUBELET_VERSION="$(kubelet --version 2>/dev/null | awk '{print $2}' || echo installed)"

    # systemd
    if has_systemd; then
        SERVICES_RUNNING="$(systemctl list-units --type=service --state=running --no-pager --no-legend 2>/dev/null | wc -l)"
        SERVICES_FAILED="$(systemctl list-units --type=service --state=failed --no-pager --no-legend 2>/dev/null | wc -l)"
    else
        SERVICES_RUNNING="0"
        SERVICES_FAILED="0"
    fi

    LOGGED_IN_USERS="$(who 2>/dev/null | wc -l)"
    PROCESS_COUNT="$(find /proc -maxdepth 1 -regex '/proc/[0-9]+' 2>/dev/null | wc -l)"
    COLLECTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    COLLECTED_EPOCH="$(date +%s)"
}

# ---------------------------------------------------------------------------
# Renderers
# ---------------------------------------------------------------------------
display_text() {
    printf '%s\n' "===== SYSTEM ====="
    printf '  %-24s %s\n' "OS" "$OS_INFO"
    printf '  %-24s %s\n' "Family / ID" "${OS_FAMILY} / ${OS_ID} ${OS_VERSION} (${OS_CODENAME})"
    printf '  %-24s %s\n' "Architecture" "$ARCH"
    printf '  %-24s %s\n' "Kernel" "$KERNEL"
    printf '  %-24s %s\n' "Hostname" "$HOSTNAME_FQDN"
    printf '  %-24s %s\n' "Uptime" "$UPTIME"
    printf '  %-24s %s\n' "Booted at" "$BOOT_TIME"
    printf '  %-24s %s\n' "Load average" "$LOAD_AVG"
    printf '  %-24s %s\n' "Virtualization" "$VIRT_TYPE"
    printf '  %-24s %s\n' "In container" "$IN_CONTAINER"
    echo
    printf '%s\n' "===== SECURITY ====="
    printf '  %-24s %s\n' "SELinux" "$SELINUX_STATUS"
    printf '  %-24s %s\n' "AppArmor" "$APPARMOR_STATUS"
    printf '  %-24s %s\n' "Firewall" "$FIREWALL"
    printf '  %-24s %s\n' "Secure Boot" "$SECURE_BOOT"
    printf '  %-24s %s\n' "FIPS mode" "$FIPS_ENABLED"
    printf '  %-24s %s\n' "Pending updates" "$PENDING_UPDATES"
    printf '  %-24s %s\n' "Reboot required" "$REBOOT_REQUIRED"
    echo
    printf '%s\n' "===== CPU ====="
    printf '  %-24s %s\n' "Model" "$CPU_MODEL"
    printf '  %-24s %s\n' "Logical CPUs" "${CPU_ONLINE} online / ${CPU_COUNT} total"
    printf '  %-24s %s\n' "Sockets" "$CPU_SOCKETS"
    printf '  %-24s %s\n' "Cores/socket" "$CPU_CORES"
    printf '  %-24s %s\n' "Threads/core" "$CPU_THREADS"
    printf '  %-24s %s\n' "Frequency (MHz)" "$CPU_MHZ"
    printf '  %-24s %s\n' "Utilisation" "${CPU_UTIL_PCT}%"
    echo
    printf '%s\n' "===== MEMORY ====="
    printf '  %-24s %s\n' "Total" "$TOTAL_MEM"
    printf '  %-24s %s\n' "Used" "$USED_MEM"
    printf '  %-24s %s\n' "Free" "$FREE_MEM"
    printf '  %-24s %s\n' "Available" "$AVAILABLE_MEM"
    printf '  %-24s %s\n' "Swap used/total" "$((SWAP_USED_KB / 1024)) MB / $((SWAP_TOTAL_KB / 1024)) MB"
    printf '  %-24s %s\n' "RAM type" "$RAM_TYPE"
    printf '  %-24s %s\n' "RAM speed" "$RAM_SPEED"
    echo
    printf '%s\n' "===== STORAGE (/) ====="
    printf '  %-24s %s\n' "Total" "$DISK_TOTAL"
    printf '  %-24s %s\n' "Used" "${DISK_USED} (${DISK_PERCENT}%)"
    printf '  %-24s %s\n' "Available" "$DISK_AVAILABLE"
    printf '  %-24s %s\n' "Inode usage" "${INODE_PERCENT}%"
    echo
    printf '%s\n' "===== FILESYSTEMS ====="
    df -h -x tmpfs -x devtmpfs -x overlay 2>/dev/null \
        | awk 'NR==1{printf "  %-28s %8s %8s %8s %6s\n","FILESYSTEM","SIZE","USED","AVAIL","USE%"; next}
             {printf "  %-28s %8s %8s %8s %6s\n",$1,$2,$3,$4,$5}'
    echo
    printf '%s\n' "===== NETWORK ====="
    printf '  %-24s %s\n' "Primary interface" "$PRIMARY_IFACE"
    printf '  %-24s %s\n' "Private IPs" "$PRIVATE_IPS"
    printf '  %-24s %s\n' "Public IP" "$PUBLIC_IP"
    echo
    printf '%s\n' "===== WORKLOAD ====="
    printf '  %-24s %s\n' "Docker" "$DOCKER_VERSION"
    printf '  %-24s %s\n' "Podman" "$PODMAN_VERSION"
    printf '  %-24s %s\n' "kubelet" "$KUBELET_VERSION"
    printf '  %-24s %s\n' "Services running" "$SERVICES_RUNNING"
    printf '  %-24s %s\n' "Services failed" "$SERVICES_FAILED"
    printf '  %-24s %s\n' "Processes" "$PROCESS_COUNT"
    printf '  %-24s %s\n' "Logged-in users" "$LOGGED_IN_USERS"
    echo
    printf '  collected at %s\n' "$COLLECTED_AT"
}

# Every string goes through json_escape so quotes in e.g. CPU model names
# cannot produce invalid JSON.
display_json() {
    cat <<EOF
{
  "schema_version": "2",
  "collected_at": "$(json_escape "$COLLECTED_AT")",
  "collector": {"name": "infra-ops-toolkit", "version": "$(json_escape "$IOT_VERSION")"},
  "system": {
    "os": "$(json_escape "$OS_INFO")",
    "os_family": "$(json_escape "$OS_FAMILY")",
    "os_id": "$(json_escape "$OS_ID")",
    "os_version": "$(json_escape "$OS_VERSION")",
    "os_codename": "$(json_escape "$OS_CODENAME")",
    "architecture": "$(json_escape "$ARCH")",
    "kernel": "$(json_escape "$KERNEL")",
    "hostname": "$(json_escape "$HOSTNAME_FQDN")",
    "uptime": "$(json_escape "$UPTIME")",
    "uptime_seconds": ${UPTIME_SECONDS},
    "boot_time": "$(json_escape "$BOOT_TIME")",
    "load_average": {"1m": ${LOAD_1}, "5m": ${LOAD_5}, "15m": ${LOAD_15}},
    "virtualization": "$(json_escape "$VIRT_TYPE")",
    "in_container": $([[ "$IN_CONTAINER" == yes ]] && echo true || echo false)
  },
  "security": {
    "selinux": "$(json_escape "$SELINUX_STATUS")",
    "apparmor": "$(json_escape "$APPARMOR_STATUS")",
    "firewall": "$(json_escape "$FIREWALL")",
    "secure_boot": "$(json_escape "$SECURE_BOOT")",
    "fips_enabled": ${FIPS_ENABLED},
    "pending_updates": ${PENDING_UPDATES},
    "reboot_required": $([[ "$REBOOT_REQUIRED" == yes ]] && echo true || echo false)
  },
  "cpu": {
    "model": "$(json_escape "$CPU_MODEL")",
    "logical_count": ${CPU_COUNT},
    "online_count": ${CPU_ONLINE},
    "sockets": ${CPU_SOCKETS},
    "cores_per_socket": ${CPU_CORES},
    "threads_per_core": ${CPU_THREADS},
    "mhz": ${CPU_MHZ},
    "utilization_percent": ${CPU_UTIL_PCT}
  },
  "memory": {
    "total_bytes": $((MEM_TOTAL_KB * 1024)),
    "used_bytes": $((MEM_USED_KB * 1024)),
    "free_bytes": $((MEM_FREE_KB * 1024)),
    "available_bytes": $((MEM_AVAILABLE_KB * 1024)),
    "swap_total_bytes": $((SWAP_TOTAL_KB * 1024)),
    "swap_used_bytes": $((SWAP_USED_KB * 1024)),
    "ram_type": "$(json_escape "$RAM_TYPE")",
    "ram_speed": "$(json_escape "$RAM_SPEED")"
  },
  "disk": {
    "root_total_bytes": $((DISK_TOTAL_KB * 1024)),
    "root_used_bytes": $((DISK_USED_KB * 1024)),
    "root_available_bytes": $((DISK_AVAIL_KB * 1024)),
    "root_used_percent": ${DISK_PERCENT},
    "root_inode_used_percent": ${INODE_PERCENT}
  },
  "network": {
    "primary_interface": "$(json_escape "$PRIMARY_IFACE")",
    "private_ips": "$(json_escape "$PRIVATE_IPS")",
    "public_ip": "$(json_escape "$PUBLIC_IP")"
  },
  "workload": {
    "docker": "$(json_escape "$DOCKER_VERSION")",
    "podman": "$(json_escape "$PODMAN_VERSION")",
    "kubelet": "$(json_escape "$KUBELET_VERSION")",
    "services_running": ${SERVICES_RUNNING},
    "services_failed": ${SERVICES_FAILED},
    "processes": ${PROCESS_COUNT},
    "logged_in_users": ${LOGGED_IN_USERS}
  }
}
EOF
}

csv_row() { printf '%s,%s,"%s"\n' "$1" "$2" "${3//\"/\"\"}"; }

display_csv() {
    echo 'category,metric,value'
    csv_row System "OS" "$OS_INFO"
    csv_row System "OS Family" "$OS_FAMILY"
    csv_row System "OS Version" "$OS_VERSION"
    csv_row System "Architecture" "$ARCH"
    csv_row System "Kernel" "$KERNEL"
    csv_row System "Hostname" "$HOSTNAME_FQDN"
    csv_row System "Uptime Seconds" "$UPTIME_SECONDS"
    csv_row System "Load 1m" "$LOAD_1"
    csv_row System "Load 5m" "$LOAD_5"
    csv_row System "Load 15m" "$LOAD_15"
    csv_row System "Virtualization" "$VIRT_TYPE"
    csv_row Security "SELinux" "$SELINUX_STATUS"
    csv_row Security "AppArmor" "$APPARMOR_STATUS"
    csv_row Security "Firewall" "$FIREWALL"
    csv_row Security "Secure Boot" "$SECURE_BOOT"
    csv_row Security "FIPS" "$FIPS_ENABLED"
    csv_row Security "Pending Updates" "$PENDING_UPDATES"
    csv_row Security "Reboot Required" "$REBOOT_REQUIRED"
    csv_row CPU "Model" "$CPU_MODEL"
    csv_row CPU "Logical Count" "$CPU_COUNT"
    csv_row CPU "Sockets" "$CPU_SOCKETS"
    csv_row CPU "Cores per Socket" "$CPU_CORES"
    csv_row CPU "Threads per Core" "$CPU_THREADS"
    csv_row CPU "MHz" "$CPU_MHZ"
    csv_row CPU "Utilization %" "$CPU_UTIL_PCT"
    csv_row Memory "Total Bytes" "$((MEM_TOTAL_KB * 1024))"
    csv_row Memory "Used Bytes" "$((MEM_USED_KB * 1024))"
    csv_row Memory "Available Bytes" "$((MEM_AVAILABLE_KB * 1024))"
    csv_row Memory "Swap Total Bytes" "$((SWAP_TOTAL_KB * 1024))"
    csv_row Memory "RAM Type" "$RAM_TYPE"
    csv_row Memory "RAM Speed" "$RAM_SPEED"
    csv_row Disk "Root Total Bytes" "$((DISK_TOTAL_KB * 1024))"
    csv_row Disk "Root Used Bytes" "$((DISK_USED_KB * 1024))"
    csv_row Disk "Root Used %" "$DISK_PERCENT"
    csv_row Disk "Root Inode Used %" "$INODE_PERCENT"
    csv_row Network "Primary Interface" "$PRIMARY_IFACE"
    csv_row Network "Private IPs" "$PRIVATE_IPS"
    csv_row Network "Public IP" "$PUBLIC_IP"
    csv_row Workload "Docker" "$DOCKER_VERSION"
    csv_row Workload "Podman" "$PODMAN_VERSION"
    csv_row Workload "Kubelet" "$KUBELET_VERSION"
    csv_row Workload "Services Running" "$SERVICES_RUNNING"
    csv_row Workload "Services Failed" "$SERVICES_FAILED"
    csv_row Workload "Processes" "$PROCESS_COUNT"
    csv_row Workload "Logged-in Users" "$LOGGED_IN_USERS"
}

# Prometheus text exposition format (v0.0.4). Consumed by the node_exporter
# textfile collector or pushed to a Pushgateway.
display_prometheus() {
    local p="$METRIC_PREFIX"

    metric "${p}_build_info" 1 \
        "Version and platform of the collector and the host it ran on." gauge \
        "version=${IOT_VERSION}" "os_id=${OS_ID}" "os_version=${OS_VERSION}" \
        "os_codename=${OS_CODENAME}" "kernel=${KERNEL}" "arch=${ARCH}" \
        "virtualization=${VIRT_TYPE}"

    metric "${p}_scrape_timestamp_seconds" "$COLLECTED_EPOCH" \
        "Unix timestamp of the last successful collection." gauge
    metric "${p}_uptime_seconds" "$UPTIME_SECONDS" \
        "Seconds since the host booted." gauge

    metric "${p}_load1" "$LOAD_1" "1-minute load average." gauge
    metric "${p}_load5" "$LOAD_5" "5-minute load average." gauge
    metric "${p}_load15" "$LOAD_15" "15-minute load average." gauge

    metric "${p}_cpu_count" "$CPU_COUNT" "Number of logical CPUs." gauge
    metric "${p}_cpu_online_count" "$CPU_ONLINE" "Number of online logical CPUs." gauge
    metric "${p}_cpu_mhz" "$CPU_MHZ" "Current CPU frequency in MHz." gauge
    metric "${p}_cpu_utilization_percent" "$CPU_UTIL_PCT" \
        "Aggregate non-idle CPU time since boot, as a percentage." gauge
    metric "${p}_cpu_info" 1 "CPU model and topology." gauge \
        "model=${CPU_MODEL}" "sockets=${CPU_SOCKETS}" \
        "cores_per_socket=${CPU_CORES}" "threads_per_core=${CPU_THREADS}"

    metric "${p}_memory_total_bytes" "$((MEM_TOTAL_KB * 1024))" "Total physical memory." gauge
    metric "${p}_memory_used_bytes" "$((MEM_USED_KB * 1024))" "Memory in use (total minus available)." gauge
    metric "${p}_memory_available_bytes" "$((MEM_AVAILABLE_KB * 1024))" "Memory available to new workloads." gauge
    metric "${p}_swap_total_bytes" "$((SWAP_TOTAL_KB * 1024))" "Total swap space." gauge
    metric "${p}_swap_used_bytes" "$((SWAP_USED_KB * 1024))" "Swap space in use." gauge

    metric "${p}_filesystem_size_bytes" "$((DISK_TOTAL_KB * 1024))" \
        "Filesystem size in bytes." gauge "mountpoint=/"
    metric "${p}_filesystem_used_bytes" "$((DISK_USED_KB * 1024))" \
        "Filesystem bytes in use." gauge "mountpoint=/"
    metric "${p}_filesystem_avail_bytes" "$((DISK_AVAIL_KB * 1024))" \
        "Filesystem bytes available." gauge "mountpoint=/"
    metric "${p}_filesystem_used_percent" "$DISK_PERCENT" \
        "Filesystem usage percentage." gauge "mountpoint=/"
    metric "${p}_filesystem_inode_used_percent" "$INODE_PERCENT" \
        "Filesystem inode usage percentage." gauge "mountpoint=/"

    # Security posture as numeric gauges so they can drive alerting rules.
    local selinux_enforcing=0
    [[ "$SELINUX_STATUS" == "Enforcing" ]] && selinux_enforcing=1
    metric "${p}_selinux_enforcing" "$selinux_enforcing" \
        "1 when SELinux is in enforcing mode." gauge "status=${SELINUX_STATUS}"

    local apparmor_enabled=0
    [[ "$APPARMOR_STATUS" == "enabled" ]] && apparmor_enabled=1
    metric "${p}_apparmor_enabled" "$apparmor_enabled" \
        "1 when AppArmor is enabled." gauge

    local firewall_active=0
    case "$FIREWALL" in firewalld | ufw | nftables) firewall_active=1 ;; esac
    metric "${p}_firewall_active" "$firewall_active" \
        "1 when a host firewall is active." gauge "backend=${FIREWALL}"

    metric "${p}_fips_enabled" "$FIPS_ENABLED" "1 when the kernel runs in FIPS mode." gauge
    metric "${p}_pending_updates" "$PENDING_UPDATES" \
        "Packages with a pending upgrade (-1 when unknown)." gauge
    metric "${p}_reboot_required" "$([[ "$REBOOT_REQUIRED" == yes ]] && echo 1 || echo 0)" \
        "1 when the host needs a reboot to finish applying updates." gauge

    metric "${p}_services_running" "$SERVICES_RUNNING" "Running systemd services." gauge
    metric "${p}_services_failed" "$SERVICES_FAILED" "Failed systemd units." gauge
    metric "${p}_processes" "$PROCESS_COUNT" "Processes visible in /proc." gauge
    metric "${p}_logged_in_users" "$LOGGED_IN_USERS" "Interactive login sessions." gauge

    metric "${p}_container_runtime_info" 1 "Detected container runtimes." gauge \
        "docker=${DOCKER_VERSION}" "podman=${PODMAN_VERSION}" "kubelet=${KUBELET_VERSION}"
}

# ---------------------------------------------------------------------------
# Sinks
# ---------------------------------------------------------------------------

# node_exporter only publishes complete files, so write to a temp file in the
# same directory and rename: a partially written .prom is never scraped.
write_textfile() {
    local content="$1"
    local target="${TEXTFILE_DIR}/${METRIC_PREFIX}_system_stats.prom"

    if is_dry_run; then
        print_info "[DRY RUN] Would write ${target}"
        return 0
    fi

    mkdir -p "$TEXTFILE_DIR"
    local tmp="${target}.$$.tmp"
    printf '%s\n' "$content" >"$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" "$target"
    print_success "Metrics written to ${target}"
}

push_metrics() {
    local content="$1"
    [[ -n "$PUSHGATEWAY_URL" ]] || error_exit "--push requires PUSHGATEWAY_URL to be set"
    require_command curl

    local url="${PUSHGATEWAY_URL%/}/metrics/job/${PUSH_JOB}/instance/${HOSTNAME_FQDN}"
    print_info "Pushing metrics to ${url}"

    if is_dry_run; then
        print_info "[DRY RUN] Would POST $(wc -l <<<"$content") lines to ${url}"
        return 0
    fi

    # Comment lines are stripped: the Pushgateway rejects duplicate HELP/TYPE
    # blocks when several collectors share a metric family.
    if printf '%s\n' "$content" | grep -v '^#' \
        | retry 3 2 curl -fsS --max-time 10 --data-binary @- "$url"; then
        print_success "Metrics pushed to Pushgateway"
    else
        error_exit "Failed to push metrics to ${url}"
    fi
}

main() {
    print_debug "Collecting system facts (format=${OUTPUT_FORMAT})"
    gather_system_info

    local output
    case "$OUTPUT_FORMAT" in
        json) output="$(display_json)" ;;
        csv) output="$(display_csv)" ;;
        prometheus) output="$(display_prometheus)" ;;
        text) output="$(display_text)" ;;
    esac

    if [[ "$WRITE_TEXTFILE" == true ]]; then
        write_textfile "$output"
    elif [[ "$DO_PUSH" == true ]]; then
        push_metrics "$output"
    else
        printf '%s\n' "$output"
    fi

    if [[ "$SAVE_TO_FILE" == "yes" && -n "$OUTPUT_FILE" ]]; then
        printf '%s\n' "$output" >"$OUTPUT_FILE"
        print_success "Output saved to ${OUTPUT_FILE}"
    fi
}

main
