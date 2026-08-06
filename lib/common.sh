#!/usr/bin/env bash
# shellcheck shell=bash
#################################################
#                                               #
#   Infrastructure Operations Toolkit           #
#   Shared Bash library (lib/common.sh)         #
#                                               #
#################################################
# Author:     Abdelwaheb Abderrahmene SEBA
# Maintainer: Abdelwaheb Abderrahmene SEBA
# Email:      abdelwaheb.seba@gmail.com
# Version:    2.0.0
#
# Supported platforms (validated in CI):
#   - RHEL / Rocky / AlmaLinux / CentOS Stream  9, 10
#   - Fedora                                    41+
#   - Ubuntu                                    22.04, 24.04, 26.04 LTS
#   - Debian                                    12 (bookworm), 13 (trixie)
#   - openSUSE Leap / Tumbleweed, SLES 15+      (best effort)
#   - Arch Linux, Alpine 3.20+                  (best effort)
#
# Usage:
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   source "${SCRIPT_DIR}/../lib/common.sh"

# ---------------------------------------------------------------------------
# Guard: library file, never executed directly; idempotent when sourced twice
# ---------------------------------------------------------------------------
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "lib/common.sh is a library and must be sourced, not executed." >&2
    echo "  source \"\$(dirname \"\$0\")/../lib/common.sh\"" >&2
    exit 1
fi

if [[ -n "${IOT_COMMON_LOADED:-}" ]]; then
    return 0
fi
IOT_COMMON_LOADED=1

IOT_VERSION="2.0.0"
IOT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOT_ROOT_DIR="$(cd "${IOT_LIB_DIR}/.." && pwd)"
export IOT_VERSION IOT_LIB_DIR IOT_ROOT_DIR

# ---------------------------------------------------------------------------
# Bash version gate: associative arrays and `${var,,}` need Bash 4.2+
# ---------------------------------------------------------------------------
if ((BASH_VERSINFO[0] < 4)) || { ((BASH_VERSINFO[0] == 4)) && ((BASH_VERSINFO[1] < 2)); }; then
    echo "ERROR: Bash 4.2 or newer required (found ${BASH_VERSION})." >&2
    # shellcheck disable=SC2317  # reached only on an unsupported interpreter
    return 1 2>/dev/null || exit 1
fi

# ---------------------------------------------------------------------------
# Runtime configuration (all overridable from the environment)
# ---------------------------------------------------------------------------
DRY_RUN="${DRY_RUN:-false}"       # true  -> print commands instead of running
ASSUME_YES="${ASSUME_YES:-false}" # true  -> auto-answer prompts (CI / automation)
LOG_LEVEL="${LOG_LEVEL:-info}"    # debug | info | warn | error
LOG_FORMAT="${LOG_FORMAT:-text}"  # text  | json  (json = machine-readable)
LOG_FILE="${LOG_FILE:-}"          # optional append-only log file
NO_COLOR="${NO_COLOR:-}"          # honour https://no-color.org
IOT_SYSLOG="${IOT_SYSLOG:-true}"  # mirror log_* helpers to syslog

# ---------------------------------------------------------------------------
# Colour output: respects NO_COLOR, non-TTY output and dumb terminals
# ---------------------------------------------------------------------------
if [[ -t 1 && -z "${NO_COLOR}" && "${TERM:-dumb}" != "dumb" ]]; then
    COLOR_RESET=$'\033[0m'
    COLOR_RED=$'\033[0;31m'
    COLOR_GREEN=$'\033[0;32m'
    COLOR_YELLOW=$'\033[0;33m'
    COLOR_BLUE=$'\033[0;34m'
    COLOR_MAGENTA=$'\033[0;35m'
    COLOR_CYAN=$'\033[0;36m'
    COLOR_DIM=$'\033[2m'
    COLOR_BOLD=$'\033[1m'
else
    COLOR_RESET='' COLOR_RED='' COLOR_GREEN='' COLOR_YELLOW='' COLOR_BLUE=''
    COLOR_MAGENTA='' COLOR_CYAN='' COLOR_DIM='' COLOR_BOLD=''
fi

# Numeric severity used for LOG_LEVEL filtering
__iot_level_value() {
    case "${1,,}" in
        debug) echo 10 ;;
        info) echo 20 ;;
        warn | warning) echo 30 ;;
        error) echo 40 ;;
        *) echo 20 ;;
    esac
}

__iot_level_enabled() {
    (($(__iot_level_value "$1") >= $(__iot_level_value "$LOG_LEVEL")))
}

# Escape a string so it can be embedded in a JSON document.
json_escape() {
    local s="${1-}"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

# Core emitter. __iot_emit <level> <colour> <label> <message...>
__iot_emit() {
    local level="$1" colour="$2" label="$3"
    shift 3
    local message="$*"
    local stream=1
    [[ "$level" == "error" || "$level" == "warn" ]] && stream=2

    __iot_level_enabled "$level" || return 0

    local rendered
    if [[ "$LOG_FORMAT" == "json" ]]; then
        rendered=$(printf '{"ts":"%s","level":"%s","script":"%s","pid":%d,"host":"%s","message":"%s"}' \
            "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$(json_escape "${0##*/}")" "$$" \
            "$(json_escape "${HOSTNAME:-$(uname -n)}")" "$(json_escape "$message")")
    else
        rendered="${colour}${label}${COLOR_RESET} ${message}"
    fi

    if ((stream == 2)); then
        printf '%s\n' "$rendered" >&2
    else
        printf '%s\n' "$rendered"
    fi

    if [[ -n "$LOG_FILE" ]]; then
        printf '%s [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${level^^}" "$message" >>"$LOG_FILE" 2>/dev/null || true
    fi
}

print_debug() { __iot_emit debug "$COLOR_DIM" "[DEBUG]" "$@"; }
print_info() { __iot_emit info "$COLOR_BLUE" "[INFO]" "$@"; }
print_success() { __iot_emit info "$COLOR_GREEN" "[SUCCESS]" "$@"; }
print_warning() { __iot_emit warn "$COLOR_YELLOW" "[WARNING]" "$@"; }
print_error() { __iot_emit error "$COLOR_RED" "[ERROR]" "$@"; }
print_step() { __iot_emit info "$COLOR_MAGENTA" "[STEP]" "$@"; }

print_header() {
    __iot_level_enabled info || return 0
    if [[ "$LOG_FORMAT" == "json" ]]; then
        __iot_emit info "" "" "$*"
        return 0
    fi
    printf '\n%s=== %s ===%s\n\n' "$COLOR_BOLD" "$*" "$COLOR_RESET"
}

# ---------------------------------------------------------------------------
# Syslog-backed logging (journald friendly)
# ---------------------------------------------------------------------------
__iot_syslog() {
    [[ "$IOT_SYSLOG" == "true" ]] || return 0
    command -v logger >/dev/null 2>&1 || return 0
    logger -t "${0##*/}" -p "$1" -- "$2" 2>/dev/null || true
}

log_debug() {
    print_debug "$@"
    __iot_syslog user.debug "$*"
}
log_info() {
    print_info "$@"
    __iot_syslog user.info "$*"
}
log_success() {
    print_success "$@"
    __iot_syslog user.notice "$*"
}
log_warning() {
    print_warning "$@"
    __iot_syslog user.warning "$*"
}
log_error() {
    print_error "$@"
    __iot_syslog user.err "$*"
}

# ---------------------------------------------------------------------------
# OS / platform detection
# ---------------------------------------------------------------------------

# Read a single key out of /etc/os-release without polluting the caller's shell.
os_release_field() {
    local key="$1" file="${OS_RELEASE_FILE:-/etc/os-release}"
    [[ -r "$file" ]] || return 1
    # shellcheck disable=SC1090  # runtime-resolved path, sourced in a subshell
    (
        set +u
        . "$file" >/dev/null 2>&1
        printf '%s' "${!key-}"
    )
}

# Distribution ID exactly as the vendor reports it (rocky, ubuntu, debian, ...).
detect_os_id() {
    local id
    id="$(os_release_field ID 2>/dev/null)" || id=""
    printf '%s' "${id:-unknown}"
}

# Distribution family: rhel | debian | suse | arch | alpine | unknown
# Falls back to ID_LIKE so unknown downstream rebuilds still resolve correctly.
detect_os() {
    local id like
    id="$(detect_os_id)"

    case "$id" in
        rhel | centos | rocky | almalinux | fedora | ol | oracle | amzn | navylinux | circle | eurolinux)
            echo "rhel"
            return 0
            ;;
        debian | ubuntu | linuxmint | pop | raspbian | elementary | zorin | devuan | kali)
            echo "debian"
            return 0
            ;;
        opensuse* | sles | sled | suse)
            echo "suse"
            return 0
            ;;
        arch | manjaro | endeavouros | garuda | cachyos)
            echo "arch"
            return 0
            ;;
        alpine)
            echo "alpine"
            return 0
            ;;
    esac

    like="$(os_release_field ID_LIKE 2>/dev/null)" || like=""
    case " ${like} " in
        *" rhel "* | *" fedora "* | *" centos "*) echo "rhel" ;;
        *" debian "* | *" ubuntu "*) echo "debian" ;;
        *" suse "* | *" opensuse "*) echo "suse" ;;
        *" arch "*) echo "arch" ;;
        *" alpine "*) echo "alpine" ;;
        *) echo "unknown" ;;
    esac
}

# Full version string, e.g. "10", "24.04", "13"
detect_os_version() {
    local v
    v="$(os_release_field VERSION_ID 2>/dev/null)" || v=""
    printf '%s' "${v:-unknown}"
}

# Major version only, e.g. "10", "24", "13". Always an integer, or "0".
detect_os_major() {
    local v
    v="$(detect_os_version)"
    v="${v%%.*}"
    [[ "$v" =~ ^[0-9]+$ ]] || v="0"
    printf '%s' "$v"
}

# Release codename (noble, trixie, resolute, ...) with lsb_release fallback.
detect_os_codename() {
    local c
    c="$(os_release_field VERSION_CODENAME 2>/dev/null)" || c=""
    if [[ -z "$c" ]] && command -v lsb_release >/dev/null 2>&1; then
        c="$(lsb_release -sc 2>/dev/null)"
    fi
    printf '%s' "${c:-unknown}"
}

# Human readable name, e.g. "Debian GNU/Linux 13 (trixie)"
detect_os_pretty() {
    local p
    p="$(os_release_field PRETTY_NAME 2>/dev/null)" || p=""
    printf '%s' "${p:-$(uname -sr)}"
}

# Normalised CPU architecture: amd64 | arm64 | armhf | ppc64le | s390x | riscv64
detect_arch() {
    case "$(uname -m)" in
        x86_64 | amd64) echo "amd64" ;;
        aarch64 | arm64) echo "arm64" ;;
        armv7l | armv7) echo "armhf" ;;
        ppc64le) echo "ppc64le" ;;
        s390x) echo "s390x" ;;
        riscv64) echo "riscv64" ;;
        *) uname -m ;;
    esac
}

# Debian/RPM style architecture for repository URLs.
detect_arch_rpm() {
    case "$(uname -m)" in
        x86_64 | amd64) echo "x86_64" ;;
        aarch64 | arm64) echo "aarch64" ;;
        *) uname -m ;;
    esac
}

# ---------------------------------------------------------------------------
# Package manager abstraction
# ---------------------------------------------------------------------------

# Returns: dnf5 | dnf | yum | apt-get | zypper | pacman | apk | unknown
# dnf5 is the default front-end on Fedora 41+ and is detected first.
get_package_manager() {
    if command -v dnf5 >/dev/null 2>&1; then
        echo "dnf5"
    elif command -v dnf >/dev/null 2>&1; then
        echo "dnf"
    elif command -v yum >/dev/null 2>&1; then
        echo "yum"
    elif command -v apt-get >/dev/null 2>&1; then
        echo "apt-get"
    elif command -v zypper >/dev/null 2>&1; then
        echo "zypper"
    elif command -v pacman >/dev/null 2>&1; then
        echo "pacman"
    elif command -v apk >/dev/null 2>&1; then
        echo "apk"
    else
        echo "unknown"
    fi
}

# Refresh package metadata (no upgrades).
pkg_refresh() {
    local pm
    pm="$(get_package_manager)"
    print_debug "Refreshing package metadata via ${pm}"
    case "$pm" in
        dnf5 | dnf | yum) run_cmd "$pm" -y makecache ;;
        apt-get) DEBIAN_FRONTEND=noninteractive run_cmd apt-get update -qq ;;
        zypper) run_cmd zypper --non-interactive refresh ;;
        pacman) run_cmd pacman -Sy --noconfirm ;;
        apk) run_cmd apk update ;;
        *)
            print_warning "Unknown package manager; skipping metadata refresh"
            return 1
            ;;
    esac
}

# Install one or more packages, non-interactively, on any supported distro.
pkg_install() {
    (($# > 0)) || {
        print_error "pkg_install: no packages given"
        return 1
    }
    local pm
    pm="$(get_package_manager)"
    print_info "Installing package(s): $*"
    case "$pm" in
        dnf5 | dnf | yum) run_cmd "$pm" install -y "$@" ;;
        apt-get) DEBIAN_FRONTEND=noninteractive run_cmd apt-get install -y --no-install-recommends "$@" ;;
        zypper) run_cmd zypper --non-interactive install --no-recommends "$@" ;;
        pacman) run_cmd pacman -S --noconfirm --needed "$@" ;;
        apk) run_cmd apk add --no-cache "$@" ;;
        *)
            print_error "Cannot install packages: no supported package manager"
            return 1
            ;;
    esac
}

# Remove one or more packages.
pkg_remove() {
    (($# > 0)) || return 1
    local pm
    pm="$(get_package_manager)"
    case "$pm" in
        dnf5 | dnf | yum) run_cmd "$pm" remove -y "$@" ;;
        apt-get) DEBIAN_FRONTEND=noninteractive run_cmd apt-get purge -y "$@" ;;
        zypper) run_cmd zypper --non-interactive remove "$@" ;;
        pacman) run_cmd pacman -Rns --noconfirm "$@" ;;
        apk) run_cmd apk del "$@" ;;
        *) return 1 ;;
    esac
}

# Is a package installed? pkg_is_installed <name>
pkg_is_installed() {
    local name="$1"
    case "$(get_package_manager)" in
        dnf5 | dnf | yum) rpm -q "$name" >/dev/null 2>&1 ;;
        apt-get) dpkg-query -W -f='${Status}' "$name" 2>/dev/null | grep -q '^install ok installed$' ;;
        zypper) rpm -q "$name" >/dev/null 2>&1 ;;
        pacman) pacman -Qi "$name" >/dev/null 2>&1 ;;
        apk) apk info -e "$name" >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

# Enable EPEL where it exists (no-op on Fedora, which already ships the packages).
enable_epel() {
    local id major
    id="$(detect_os_id)"
    major="$(detect_os_major)"
    [[ "$(detect_os)" == "rhel" ]] || return 0
    [[ "$id" == "fedora" ]] && {
        print_debug "Fedora: EPEL not applicable"
        return 0
    }

    if rpm -q epel-release >/dev/null 2>&1; then
        print_debug "EPEL already enabled"
        return 0
    fi

    print_info "Enabling EPEL for ${id} ${major}"
    # RHEL proper also needs CodeReady Builder / crb for many EPEL packages.
    if [[ "$id" == "rhel" ]] && command -v subscription-manager >/dev/null 2>&1; then
        run_cmd subscription-manager repos --enable "codeready-builder-for-rhel-${major}-$(detect_arch_rpm)-rpms" \
            || print_warning "Could not enable CodeReady Builder repository"
    elif command -v dnf >/dev/null 2>&1 || command -v dnf5 >/dev/null 2>&1; then
        run_cmd "$(get_package_manager)" config-manager --set-enabled crb 2>/dev/null \
            || run_cmd "$(get_package_manager)" config-manager --enable crb 2>/dev/null \
            || print_debug "CRB repository not present (expected on Fedora)"
    fi

    pkg_install "https://dl.fedoraproject.org/pub/epel/epel-release-latest-${major}.noarch.rpm" \
        || pkg_install epel-release || {
        print_warning "EPEL could not be enabled automatically"
        return 1
    }
}

# ---------------------------------------------------------------------------
# Repository helpers (modern, apt-key-free)
# ---------------------------------------------------------------------------

# add_apt_repo <name> <key-url> <repo-uri> <suite> [components] [architectures]
#
# Writes a deb822 `.sources` file under /etc/apt/sources.list.d and stores the
# de-armoured signing key under /etc/apt/keyrings. `apt-key` has been removed
# from Debian 12+/Ubuntu 24.04+ and must not be used.
add_apt_repo() {
    local name="$1" key_url="$2" uri="$3" suite="$4"
    local components="${5:-main}" architectures="${6:-$(detect_arch)}"
    local keyring="/etc/apt/keyrings/${name}.gpg"
    local sources="/etc/apt/sources.list.d/${name}.sources"

    # Only demand the tools on a run that will actually use them. A dry run
    # downloads nothing, and aborting it on a missing curl would stop the
    # operator from ever seeing the plan.
    if ! is_dry_run; then
        require_command curl
        require_command gpg gnupg
    fi

    print_info "Adding APT repository '${name}' (${uri} ${suite})"

    run_cmd install -d -m 0755 /etc/apt/keyrings

    if is_dry_run; then
        print_info "[DRY RUN] Would fetch ${key_url} -> ${keyring}"
    else
        local tmpkey
        tmpkey="$(mktemp)"
        register_cleanup "rm -f '${tmpkey}'"
        retry 3 2 curl -fsSL --proto '=https' --tlsv1.2 -o "$tmpkey" "$key_url" \
            || {
                print_error "Failed to download signing key: ${key_url}"
                return 1
            }
        # Accept both armoured and binary keys.
        if gpg --dearmor <"$tmpkey" >"$keyring" 2>/dev/null; then
            :
        else
            cp "$tmpkey" "$keyring"
        fi
        chmod 0644 "$keyring"
    fi

    write_file "$sources" 0644 <<EOF
# Managed by infra-ops-toolkit ${IOT_VERSION}, do not edit by hand
Types: deb
URIs: ${uri}
Suites: ${suite}
Components: ${components}
Architectures: ${architectures}
Signed-By: ${keyring}
EOF

    # A stale one-line list from an older toolkit run would shadow the new file.
    if [[ -f "/etc/apt/sources.list.d/${name}.list" ]]; then
        print_warning "Removing legacy /etc/apt/sources.list.d/${name}.list"
        run_cmd rm -f "/etc/apt/sources.list.d/${name}.list"
    fi

    pkg_refresh
}

# add_yum_repo <name> <description> <baseurl> <gpgkey> [extra-lines]
add_yum_repo() {
    local name="$1" description="$2" baseurl="$3" gpgkey="$4" extra="${5:-}"
    local repofile="/etc/yum.repos.d/${name}.repo"

    print_info "Adding RPM repository '${name}' (${baseurl})"

    write_file "$repofile" 0644 <<EOF
# Managed by infra-ops-toolkit ${IOT_VERSION}, do not edit by hand
[${name}]
name=${description}
baseurl=${baseurl}
enabled=1
gpgcheck=1
gpgkey=${gpgkey}
${extra}
EOF
}

# ---------------------------------------------------------------------------
# Privilege, capability and environment checks
# ---------------------------------------------------------------------------
# shellcheck disable=SC2120  # arguments are optional; used only in the hint
require_root() {
    if ((EUID != 0)); then
        print_error "This script must be run as root (or with sudo)."
        print_info "Try: sudo $0 ${*:-}"
        exit 1
    fi
}

require_non_root() {
    if ((EUID == 0)); then
        print_error "This script must NOT be run as root."
        exit 1
    fi
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

# require_command <command> [package]
require_command() {
    local cmd="$1" pkg="${2:-$1}"
    command_exists "$cmd" && return 0
    print_error "Required command '${cmd}' not found"
    print_info "Install it with: sudo $(get_package_manager) install ${pkg}"
    exit 1
}

# Is this process running inside a container (docker/podman/lxc/systemd-nspawn)?
is_container() {
    if command_exists systemd-detect-virt; then
        local v
        v="$(systemd-detect-virt --container 2>/dev/null || true)"
        [[ -n "$v" && "$v" != "none" ]] && return 0
    fi
    [[ -f /.dockerenv || -f /run/.containerenv ]] && return 0
    grep -qaE '(docker|podman|containerd|lxc)' /proc/1/cgroup 2>/dev/null && return 0
    return 1
}

# Is PID 1 systemd and is the manager reachable?
has_systemd() {
    command_exists systemctl || return 1
    [[ -d /run/systemd/system ]]
}

# Fail fast on platforms this toolkit has not been validated against.
# Set IOT_ALLOW_UNSUPPORTED=true to downgrade the failure to a warning.
assert_supported_os() {
    local family id major
    family="$(detect_os)"
    id="$(detect_os_id)"
    major="$(detect_os_major)"

    local supported=false
    case "$family" in
        rhel)
            case "$id" in
                fedora) ((major >= 41)) && supported=true ;;
                *) ((major >= 9)) && supported=true ;;
            esac
            ;;
        debian)
            case "$id" in
                ubuntu) ((major >= 22)) && supported=true ;;
                debian) ((major >= 12)) && supported=true ;;
                *) supported=true ;; # derivatives: best effort
            esac
            ;;
        suse | arch | alpine) supported=true ;;
    esac

    if [[ "$supported" == true ]]; then
        print_debug "Platform check passed: $(detect_os_pretty) (family=${family})"
        return 0
    fi

    local msg
    msg="Unsupported or end-of-life platform: $(detect_os_pretty)"
    if [[ "${IOT_ALLOW_UNSUPPORTED:-false}" == "true" ]]; then
        print_warning "${msg} (continuing because IOT_ALLOW_UNSUPPORTED=true)"
        return 0
    fi
    print_error "$msg"
    print_info "Supported: RHEL-family 9/10, Fedora 41+, Ubuntu 22.04+, Debian 12+."
    print_info "Override with IOT_ALLOW_UNSUPPORTED=true if you know what you are doing."
    exit 1
}

# ---------------------------------------------------------------------------
# Input validation
# ---------------------------------------------------------------------------
validate_domain() {
    local domain="$1"
    local re='^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$'
    if [[ ${#domain} -le 253 && "$domain" =~ $re ]]; then
        return 0
    fi
    print_error "Invalid domain name: ${domain}"
    return 1
}

validate_ip() {
    local ip="$1" octet
    local -a octets=()
    if [[ ! "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        print_error "Invalid IPv4 address format: ${ip}"
        return 1
    fi
    local IFS='.'
    read -r -a octets <<<"$ip"
    for octet in "${octets[@]}"; do
        # Reject leading zeros (ambiguous octal) and out-of-range values.
        if [[ "$octet" =~ ^0[0-9]+$ ]] || ((10#$octet > 255)); then
            print_error "Invalid IPv4 address: ${ip}"
            return 1
        fi
    done
    return 0
}

validate_ipv6() {
    local ip="$1"
    if command_exists python3; then
        python3 -c 'import ipaddress,sys; ipaddress.IPv6Address(sys.argv[1])' "$ip" 2>/dev/null && return 0
        print_error "Invalid IPv6 address: ${ip}"
        return 1
    fi
    [[ "$ip" =~ ^[0-9a-fA-F:]+$ && "$ip" == *:* ]] && return 0
    print_error "Invalid IPv6 address: ${ip}"
    return 1
}

# Accepts IPv4 or IPv6 CIDR notation, e.g. 10.0.0.0/8 or 2001:db8::/32
validate_cidr() {
    local cidr="$1" addr="${1%/*}" prefix="${1##*/}"
    if [[ "$cidr" != */* || ! "$prefix" =~ ^[0-9]+$ ]]; then
        print_error "Invalid CIDR notation: ${cidr}"
        return 1
    fi
    if [[ "$addr" == *:* ]]; then
        ((prefix <= 128)) && validate_ipv6 "$addr" && return 0
    else
        ((prefix <= 32)) && validate_ip "$addr" && return 0
    fi
    print_error "Invalid CIDR notation: ${cidr}"
    return 1
}

validate_port() {
    local port="$1"
    if [[ "$port" =~ ^[0-9]+$ ]] && ((port >= 1 && port <= 65535)); then
        return 0
    fi
    print_error "Invalid port number: ${port} (must be 1-65535)"
    return 1
}

validate_hostname() {
    local hostname="$1"
    local re='^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$'
    if [[ "$hostname" =~ $re && ${#hostname} -le 63 ]]; then
        return 0
    fi
    print_error "Invalid hostname: ${hostname}"
    print_info "RFC 1123: 1-63 chars, alphanumerics and hyphens, no leading/trailing hyphen."
    return 1
}

validate_email() {
    local email="$1"
    [[ "$email" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] && return 0
    print_error "Invalid email address: ${email}"
    return 1
}

validate_url() {
    local url="$1"
    [[ "$url" =~ ^https?://[A-Za-z0-9._~:/?#@!$\&\'\(\)*+,\;=%-]+$ ]] && return 0
    print_error "Invalid URL: ${url}"
    return 1
}

# Reject values that would let an attacker break out of a quoted shell word.
validate_safe_string() {
    local value="$1" label="${2:-value}"
    if [[ "$value" =~ [\`\$\;\|\&\<\>\(\)\{\}\\$'\n'] ]]; then
        print_error "Unsafe characters in ${label}"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Execution helpers: dry-run, retry, timeout
# ---------------------------------------------------------------------------
is_dry_run() { [[ "${DRY_RUN,,}" == "true" || "${DRY_RUN}" == "1" ]]; }

# Run a command, honouring DRY_RUN. Prefer this over calling binaries directly
# so every script gets `DRY_RUN=true` support for free.
run_cmd() {
    if is_dry_run; then
        print_info "[DRY RUN] ${*}"
        return 0
    fi
    print_debug "exec: ${*}"
    "$@"
}

# Backwards-compatible alias used by earlier toolkit versions.
dry_run_execute() { run_cmd "$@"; }

# retry <attempts> <base-delay-seconds> <command...>
# Exponential backoff: base, base*2, base*4 ... Useful for flaky mirrors.
retry() {
    local attempts="$1" delay="$2"
    shift 2
    local n=1
    until "$@"; do
        if ((n >= attempts)); then
            print_error "Command failed after ${attempts} attempt(s): $*"
            return 1
        fi
        print_warning "Attempt ${n}/${attempts} failed; retrying in ${delay}s..."
        sleep "$delay"
        delay=$((delay * 2))
        n=$((n + 1))
    done
    return 0
}

# Write a file atomically from stdin with an explicit mode.
# write_file <path> [mode] <<EOF ... EOF
write_file() {
    local path="$1" mode="${2:-0644}"
    local content
    content="$(cat)"

    if is_dry_run; then
        print_info "[DRY RUN] Would write ${path} (mode ${mode}, ${#content} bytes)"
        return 0
    fi

    local dir
    dir="$(dirname "$path")"
    [[ -d "$dir" ]] || mkdir -p "$dir"

    local tmp
    tmp="$(mktemp "${dir}/.$(basename "$path").XXXXXX")"
    printf '%s\n' "$content" >"$tmp"
    chmod "$mode" "$tmp"
    mv -f "$tmp" "$path"
    print_debug "Wrote ${path} (mode ${mode})"
}

# ---------------------------------------------------------------------------
# Cleanup registry and error trapping
# ---------------------------------------------------------------------------
declare -a IOT_CLEANUP_TASKS=()

# register_cleanup <shell-snippet>, run in LIFO order on exit.
register_cleanup() { IOT_CLEANUP_TASKS+=("$1"); }

# Per-process scratch root. Callers almost always invoke make_temp_dir inside
# a command substitution, and a subshell cannot append to the parent's cleanup
# array: so temporary paths are instead nested under one deterministic root
# that the exit trap removes wholesale. `$$` is the original shell's PID even
# when evaluated inside a subshell, which is what makes the path agree on both
# sides of the substitution.
iot_tmp_root() {
    local root="${TMPDIR:-/tmp}/iot-$$"
    if [[ ! -d "$root" ]]; then
        mkdir -p "$root"
        chmod 0700 "$root"
    fi
    printf '%s' "$root"
}

# Create a temp dir that is removed automatically on exit.
make_temp_dir() {
    mktemp -d "$(iot_tmp_root)/dir-XXXXXXXX"
}

# Create a temp file that is removed automatically on exit.
make_temp_file() {
    mktemp "$(iot_tmp_root)/file-XXXXXXXX"
}

__iot_run_cleanup_tasks() {
    local i
    for ((i = ${#IOT_CLEANUP_TASKS[@]} - 1; i >= 0; i--)); do
        eval "${IOT_CLEANUP_TASKS[i]}" 2>/dev/null || true
    done
    IOT_CLEANUP_TASKS=()

    local root="${TMPDIR:-/tmp}/iot-$$"
    [[ -d "$root" ]] && rm -rf -- "$root"
    return 0
}

cleanup_on_exit() {
    local exit_code=$?
    __iot_run_cleanup_tasks
    if ((exit_code == 0)); then
        print_debug "Script completed successfully"
    else
        log_error "Script failed with exit code ${exit_code}"
    fi
    return $exit_code
}

# Rich ERR trap: reports the failing command, line number and call stack.
# Enable with: enable_error_trace
__iot_on_error() {
    local exit_code=$1 line=$2 command=$3
    print_error "Command failed (exit ${exit_code}) at ${BASH_SOURCE[1]:-?}:${line}"
    print_error "  -> ${command}"
    local i
    for ((i = 1; i < ${#FUNCNAME[@]} - 1; i++)); do
        print_error "  at ${FUNCNAME[i]}() ${BASH_SOURCE[i + 1]:-?}:${BASH_LINENO[i]}"
    done
}

enable_error_trace() {
    set -o errtrace
    trap '__iot_on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR
}

# Standard preamble every executable script in this repo calls first.
# init_script [--root] [--check-os]
init_script() {
    local want_root=false check_os=false
    while (($#)); do
        case "$1" in
            --root) want_root=true ;;
            --check-os) check_os=true ;;
        esac
        shift
    done
    trap cleanup_on_exit EXIT
    trap 'print_warning "Interrupted"; exit 130' INT
    trap 'print_warning "Terminated"; exit 143' TERM
    enable_error_trace
    # shellcheck disable=SC2119  # the hint text does not need the caller's args
    [[ "$want_root" == true ]] && require_root
    [[ "$check_os" == true ]] && assert_supported_os
    print_debug "infra-ops-toolkit ${IOT_VERSION} on $(detect_os_pretty) [$(detect_arch)]"
    return 0
}

error_exit() {
    local msg="$1" code="${2:-1}"
    log_error "$msg"
    exit "$code"
}

# ---------------------------------------------------------------------------
# Backups
# ---------------------------------------------------------------------------
backup_file() {
    local file="$1" backup_dir="${2:-}"
    local timestamp
    timestamp="$(date +%Y%m%d-%H%M%S)"

    if [[ ! -f "$file" ]]; then
        print_error "File not found: ${file}"
        return 1
    fi
    [[ -z "$backup_dir" ]] && backup_dir="$(dirname "$file")"
    [[ -d "$backup_dir" ]] || mkdir -p "$backup_dir"

    local backup_path
    backup_path="${backup_dir}/$(basename "$file").backup-${timestamp}"
    run_cmd cp -p -- "$file" "$backup_path"
    print_success "Backed up: ${file} -> ${backup_path}" >&2
    printf '%s\n' "$backup_path"
}

backup_dir() {
    local dir="$1" backup_dir="${2:-.}"
    local timestamp
    timestamp="$(date +%Y%m%d-%H%M%S)"

    if [[ ! -d "$dir" ]]; then
        print_error "Directory not found: ${dir}"
        return 1
    fi
    local backup_path
    backup_path="${backup_dir}/$(basename "$dir").backup-${timestamp}"
    run_cmd cp -a -- "$dir" "$backup_path"
    print_success "Backed up: ${dir} -> ${backup_path}" >&2
    printf '%s\n' "$backup_path"
}

# ---------------------------------------------------------------------------
# Service management
# ---------------------------------------------------------------------------
start_and_enable() {
    local service="$1"
    if is_dry_run; then
        print_info "[DRY RUN] systemctl enable --now ${service}"
        return 0
    fi
    if ! has_systemd; then
        # Containers and chroots have no service manager; report it and let the
        # caller decide, rather than aborting a whole provisioning run.
        print_warning "systemd is not the init system; cannot manage ${service}"
        return 0
    fi
    print_info "Enabling and starting ${service}"
    run_cmd systemctl daemon-reload
    if run_cmd systemctl enable --now "$service"; then
        print_success "${service} is enabled and running"
        return 0
    fi
    print_error "Failed to enable/start ${service}"
    run_cmd systemctl status "$service" --no-pager --lines=20 || true
    return 1
}

restart_service() {
    local service="$1"
    if is_dry_run; then
        print_info "[DRY RUN] systemctl restart ${service}"
        return 0
    fi
    has_systemd || {
        print_warning "No systemd; skipping restart of ${service}"
        return 0
    }
    print_info "Restarting ${service}"
    if run_cmd systemctl restart "$service"; then
        print_success "Restarted ${service}"
        return 0
    fi
    print_error "Failed to restart ${service}"
    run_cmd journalctl -u "$service" --no-pager --lines=30 || true
    return 1
}

service_is_active() {
    has_systemd || return 1
    systemctl is-active --quiet "$1"
}

# Wait until a service reports active, or until timeout. wait_for_service <name> [seconds]
wait_for_service() {
    local service="$1" timeout="${2:-60}" waited=0
    is_dry_run && {
        print_info "[DRY RUN] Would wait for ${service}"
        return 0
    }
    has_systemd || return 0
    print_info "Waiting up to ${timeout}s for ${service} to become active..."
    while ((waited < timeout)); do
        service_is_active "$service" && {
            print_success "${service} is active"
            return 0
        }
        sleep 2
        waited=$((waited + 2))
    done
    print_warning "${service} did not become active within ${timeout}s"
    return 1
}

# Wait until a TCP port accepts connections. wait_for_port <host> <port> [seconds]
wait_for_port() {
    local host="$1" port="$2" timeout="${3:-60}" waited=0
    is_dry_run && {
        print_info "[DRY RUN] Would wait for ${host}:${port}"
        return 0
    }
    print_info "Waiting up to ${timeout}s for ${host}:${port}..."
    while ((waited < timeout)); do
        if (exec 3<>"/dev/tcp/${host}/${port}") 2>/dev/null; then
            print_success "${host}:${port} is accepting connections"
            return 0
        fi
        sleep 2
        waited=$((waited + 2))
    done
    print_warning "${host}:${port} not reachable within ${timeout}s"
    return 1
}

# ---------------------------------------------------------------------------
# Firewall abstraction: firewalld, ufw, or raw nftables
# ---------------------------------------------------------------------------
detect_firewall() {
    if command_exists firewall-cmd && service_is_active firewalld; then
        echo "firewalld"
    elif command_exists ufw && ufw status 2>/dev/null | grep -qi '^Status: active'; then
        echo "ufw"
    elif command_exists nft; then
        echo "nftables"
    elif command_exists firewall-cmd; then
        echo "firewalld-inactive"
    elif command_exists ufw; then
        echo "ufw-inactive"
    else
        echo "none"
    fi
}

# open_firewall_port <port> [protocol] [zone]
open_firewall_port() {
    local port="$1" protocol="${2:-tcp}" zone="${3:-public}"
    validate_port "$port" || return 1

    case "$(detect_firewall)" in
        firewalld | firewalld-inactive)
            print_info "Opening ${port}/${protocol} in firewalld (zone ${zone})"
            run_cmd firewall-cmd --zone="$zone" --add-port="${port}/${protocol}" --permanent
            run_cmd firewall-cmd --reload
            ;;
        ufw | ufw-inactive)
            print_info "Opening ${port}/${protocol} in ufw"
            run_cmd ufw allow "${port}/${protocol}"
            ;;
        nftables)
            print_info "Opening ${port}/${protocol} in nftables (table inet filter, chain input)"
            run_cmd nft add table inet filter 2>/dev/null || true
            run_cmd nft 'add chain inet filter input { type filter hook input priority 0 ; }' 2>/dev/null || true
            run_cmd nft add rule inet filter input "${protocol}" dport "${port}" accept
            print_warning "nftables rules are not persisted automatically; run 'nft list ruleset > /etc/nftables.conf'"
            ;;
        *)
            print_warning "No supported firewall detected; open ${port}/${protocol} manually"
            return 1
            ;;
    esac
    print_success "Port ${port}/${protocol} opened"
}

# open_firewall_service <service-name>  (firewalld service names, e.g. http)
open_firewall_service() {
    local service="$1"
    case "$(detect_firewall)" in
        firewalld | firewalld-inactive)
            run_cmd firewall-cmd --permanent --add-service="$service"
            run_cmd firewall-cmd --reload
            print_success "firewalld service '${service}' allowed"
            ;;
        ufw | ufw-inactive)
            run_cmd ufw allow "$service"
            print_success "ufw application '${service}' allowed"
            ;;
        *)
            print_warning "Cannot map service '${service}'; open the relevant ports manually"
            return 1
            ;;
    esac
}

# ---------------------------------------------------------------------------
# SELinux / AppArmor
# ---------------------------------------------------------------------------
selinux_status() {
    command_exists getenforce || {
        echo "not-installed"
        return 0
    }
    getenforce 2>/dev/null || echo "unknown"
}

apparmor_status() {
    command_exists aa-status || {
        echo "not-installed"
        return 0
    }
    if aa-status --enabled 2>/dev/null; then echo "enabled"; else echo "disabled"; fi
}

# set_selinux_boolean <boolean> <on|off>, persistent, no-op when SELinux is off.
set_selinux_boolean() {
    local name="$1" value="$2"
    [[ "$(selinux_status)" == "Enforcing" || "$(selinux_status)" == "Permissive" ]] || return 0
    require_command setsebool policycoreutils
    run_cmd setsebool -P "$name" "$value"
    print_success "SELinux boolean ${name} set to ${value}"
}

# ---------------------------------------------------------------------------
# Python / PEP 668 helpers
# ---------------------------------------------------------------------------

# Debian 12+, Ubuntu 23.04+, Fedora 38+ and RHEL 10 mark the system Python as
# "externally managed" (PEP 668). `pip install` into it fails by design.
python_is_externally_managed() {
    local py="${1:-python3}"
    command_exists "$py" || return 1
    local stdlib
    stdlib="$("$py" -c 'import sysconfig;print(sysconfig.get_path("stdlib"))' 2>/dev/null)" || return 1
    [[ -f "${stdlib}/EXTERNALLY-MANAGED" ]]
}

# Create (or reuse) a virtualenv and install packages into it, the correct way
# to install Python tooling on a PEP 668 distribution.
python_venv_install() {
    local venv_path="$1"
    shift
    (($# > 0)) || {
        print_error "python_venv_install: no packages given"
        return 1
    }

    require_command python3

    if [[ ! -x "${venv_path}/bin/python" ]]; then
        print_info "Creating virtualenv at ${venv_path}"
        if ! run_cmd python3 -m venv "$venv_path"; then
            print_warning "python3 -m venv failed; installing the venv module"
            case "$(detect_os)" in
                debian) pkg_install python3-venv ;;
                rhel) pkg_install python3-libs ;;
            esac
            run_cmd python3 -m venv "$venv_path"
        fi
    fi

    run_cmd "${venv_path}/bin/python" -m pip install --upgrade pip setuptools wheel
    run_cmd "${venv_path}/bin/python" -m pip install "$@"
    print_success "Installed into ${venv_path}: $*"
}

# ---------------------------------------------------------------------------
# Version comparison
# ---------------------------------------------------------------------------
# version_gt <a> <b> -> true when a > b
version_gt() { [[ "$1" != "$2" ]] && [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]; }
# version_ge <a> <b> -> true when a >= b
version_ge() { [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]; }
# version_lt <a> <b> -> true when a < b
version_lt() { ! version_ge "$1" "$2"; }

# ---------------------------------------------------------------------------
# Network utilities
# ---------------------------------------------------------------------------
get_public_ip() {
    local ip="" endpoint
    for endpoint in https://ifconfig.me https://icanhazip.com https://api.ipify.org; do
        ip="$(curl -fsS --max-time 3 --proto '=https' "$endpoint" 2>/dev/null | tr -d '[:space:]')" || ip=""
        [[ -n "$ip" ]] && break
    done
    if [[ -z "$ip" ]] && command_exists dig; then
        ip="$(dig +short +time=2 myip.opendns.com @resolver1.opendns.com 2>/dev/null | tr -d '[:space:]')"
    fi
    if [[ -n "$ip" ]]; then
        printf '%s\n' "$ip"
        return 0
    fi
    print_error "Failed to detect public IP address"
    return 1
}

get_private_ip() {
    local ip=""
    if command_exists ip; then
        ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
    fi
    if [[ -z "$ip" ]] && command_exists hostname; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    fi
    if [[ -n "$ip" ]]; then
        printf '%s\n' "$ip"
        return 0
    fi
    print_error "Failed to detect private IP address"
    return 1
}

# Fully-qualified hostname, with fallbacks for images that ship no `hostname`
# binary. Bash always sets $HOSTNAME, so this never fails.
get_fqdn() {
    local name=""
    command_exists hostname && name="$(hostname -f 2>/dev/null || hostname 2>/dev/null)"
    [[ -z "$name" && -r /etc/hostname ]] && name="$(cat /etc/hostname)"
    [[ -z "$name" ]] && name="${HOSTNAME:-$(uname -n)}"
    printf '%s' "$name"
}

# Short hostname (first label of the FQDN).
get_hostname_short() {
    local name
    name="$(get_fqdn)"
    printf '%s' "${name%%.*}"
}

get_primary_interface() {
    command_exists ip || return 1
    ip -4 route show default 2>/dev/null | awk '{print $5; exit}'
}

check_internet() {
    print_debug "Checking internet connectivity..."
    # Prefer an HTTPS probe: ICMP is frequently blocked in cloud/CI networks.
    if curl -fsS --max-time 5 -o /dev/null https://cloudflare.com 2>/dev/null; then
        return 0
    fi
    if ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1; then
        return 0
    fi
    print_error "No internet connectivity detected"
    return 1
}

# ---------------------------------------------------------------------------
# File integrity and downloads
# ---------------------------------------------------------------------------
verify_checksum() {
    local file="$1" expected="$2"
    [[ -f "$file" ]] || {
        print_error "File not found: ${file}"
        return 1
    }

    local actual
    actual="$(sha256sum "$file" | awk '{print $1}')"
    if [[ "$actual" == "$expected" ]]; then
        print_success "Checksum verified: $(basename "$file")"
        return 0
    fi
    print_error "Checksum mismatch for $(basename "$file")"
    print_error "  expected: ${expected}"
    print_error "  actual:   ${actual}"
    return 1
}

# download_with_verify <url> <sha256|""> [output]
download_with_verify() {
    local url="$1" checksum="${2:-}"
    local output="${3:-}"
    [[ -z "$output" ]] && output="$(basename "$url")"

    validate_url "$url" || return 1
    print_info "Downloading ${url}"

    if is_dry_run; then
        print_info "[DRY RUN] Would download ${url} -> ${output}"
        return 0
    fi

    if command_exists curl; then
        retry 3 2 curl -fsSL --proto '=https' --tlsv1.2 -o "$output" "$url" || return 1
    elif command_exists wget; then
        retry 3 2 wget -q --https-only -O "$output" "$url" || return 1
    else
        print_error "Neither curl nor wget is available"
        return 1
    fi

    print_success "Downloaded ${output}"
    [[ -n "$checksum" ]] && { verify_checksum "$output" "$checksum" || return 1; }
    return 0
}

# ---------------------------------------------------------------------------
# User interaction
# ---------------------------------------------------------------------------
# confirm <question> [default yes|no], auto-answers when ASSUME_YES=true or
# when stdin is not a TTY, so scripts stay usable from Ansible/CI.
confirm() {
    local prompt="$1" default="${2:-no}" answer suffix

    if [[ "${ASSUME_YES,,}" == "true" ]]; then
        print_debug "ASSUME_YES: auto-answering 'yes' to: ${prompt}"
        return 0
    fi
    if [[ ! -t 0 ]]; then
        print_debug "Non-interactive stdin: using default '${default}' for: ${prompt}"
        [[ "${default,,}" == "yes" ]]
        return $?
    fi

    [[ "${default,,}" == "yes" ]] && suffix="[Y/n]" || suffix="[y/N]"

    while true; do
        read -r -p "${prompt} ${suffix}: " answer
        answer="${answer:-$default}"
        case "${answer,,}" in
            y | yes) return 0 ;;
            n | no) return 1 ;;
            *) print_warning "Please answer yes or no." ;;
        esac
    done
}

# read_password <prompt> <variable-name> [--confirm]
# Uses a nameref instead of eval so the value can never be re-interpreted.
read_password() {
    local prompt="$1" var_name="$2" do_confirm="${3:-}"
    local -n __target="$var_name"
    local password password2

    read -r -s -p "${prompt}: " password
    echo
    if [[ -z "$password" ]]; then
        print_error "Password cannot be empty"
        return 1
    fi
    if [[ "$do_confirm" == "--confirm" ]]; then
        read -r -s -p "Confirm ${prompt}: " password2
        echo
        if [[ "$password" != "$password2" ]]; then
            print_error "Passwords do not match"
            return 1
        fi
    fi
    __target="$password"
    return 0
}

# ---------------------------------------------------------------------------
# Prometheus metric helpers (see server_management/system_stats.sh)
# ---------------------------------------------------------------------------
# metric <name> <value> [help] [type] [label=value ...]
metric() {
    local name="$1" value="$2" help="${3:-}" type="${4:-gauge}"
    if (($# >= 4)); then shift 4; else shift $#; fi
    local labels="" pair
    for pair in "$@"; do
        local key="${pair%%=*}" val="${pair#*=}"
        labels+="${labels:+,}${key}=\"$(json_escape "$val")\""
    done
    [[ -n "$help" ]] && printf '# HELP %s %s\n' "$name" "$help"
    printf '# TYPE %s %s\n' "$name" "$type"
    if [[ -n "$labels" ]]; then
        printf '%s{%s} %s\n' "$name" "$labels" "$value"
    else
        printf '%s %s\n' "$name" "$value"
    fi
}

# Strip everything that is not a number so awk/grep output is metric-safe.
to_number() {
    local v="${1:-}"
    v="$(printf '%s' "$v" | grep -oE '[0-9]+([.][0-9]+)?' | head -n1)"
    printf '%s' "${v:-0}"
}

print_debug "lib/common.sh v${IOT_VERSION} loaded"
