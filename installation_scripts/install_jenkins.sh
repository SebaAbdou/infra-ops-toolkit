#!/usr/bin/env bash
set -euo pipefail

#################################################
#                                               #
#   Jenkins CI/CD controller installer          #
#   Java 21/25 - LTS or weekly - multi-distro   #
#                                               #
#################################################
# Author:     Abdelwaheb Abderrahmene SEBA
# Maintainer: Abdelwaheb Abderrahmene SEBA
# Email:      abdelwaheb.seba@gmail.com
#
# Jenkins LTS 2.555.1 (May 2026) raised the floor to Java 21 and dropped Java
# 17 entirely, so this installer defaults to the Temurin/OpenJDK 21 packages
# shipped by every currently supported distribution.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

JENKINS_CHANNEL="${JENKINS_CHANNEL:-${JENKINS_VERSION:-lts}}" # lts | weekly
JENKINS_PORT="${JENKINS_PORT:-8080}"
JAVA_VERSION="${JAVA_VERSION:-21}"
JENKINS_HOME="${JENKINS_HOME:-/var/lib/jenkins}"
JENKINS_HEAP="${JENKINS_HEAP:-}" # e.g. 2g -> -Xmx2g
CONFIGURE_FIREWALL="${CONFIGURE_FIREWALL:-yes}"
SKIP_SETUP_WIZARD="${SKIP_SETUP_WIZARD:-no}"

# Minimum Java major version accepted by current Jenkins LTS releases.
JENKINS_MIN_JAVA=21

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Install and configure a Jenkins controller from the official Jenkins package
repositories, with a supported JDK, a systemd drop-in for the listen port and
a firewall rule.

Options:
  -c, --channel CHANNEL   lts (default) or weekly
  -p, --port PORT         HTTP listen port (default: 8080)
  -j, --java VERSION      JDK major version to install (default: 21)
      --heap SIZE         Java max heap, e.g. 2g — writes -Xmx into the unit
      --no-firewall       Do not touch the host firewall
      --skip-wizard       Disable the Jenkins setup wizard (for config-as-code)
      --dry-run           Print every change without applying it
  -h, --help              Show this help

Environment overrides: JENKINS_CHANNEL, JENKINS_PORT, JAVA_VERSION,
JENKINS_HOME, JENKINS_HEAP, CONFIGURE_FIREWALL, SKIP_SETUP_WIZARD, DRY_RUN.

Examples:
  sudo $(basename "$0")
  sudo $(basename "$0") --port 9090 --heap 4g
  sudo JENKINS_CHANNEL=weekly $(basename "$0")
  sudo $(basename "$0") --dry-run
EOF
}

while (($#)); do
    case "$1" in
        -c | --channel)
            JENKINS_CHANNEL="${2:?}"
            shift 2
            ;;
        -p | --port)
            JENKINS_PORT="${2:?}"
            shift 2
            ;;
        -j | --java)
            JAVA_VERSION="${2:?}"
            shift 2
            ;;
        --heap)
            JENKINS_HEAP="${2:?}"
            shift 2
            ;;
        --no-firewall)
            CONFIGURE_FIREWALL=no
            shift
            ;;
        --skip-wizard)
            SKIP_SETUP_WIZARD=yes
            shift
            ;;
        --dry-run)
            DRY_RUN=true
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

init_script --root --check-os
validate_port "$JENKINS_PORT" || exit 2

case "$JENKINS_CHANNEL" in
    lts | weekly) ;;
    *) error_exit "Invalid channel '${JENKINS_CHANNEL}' (expected lts or weekly)" 2 ;;
esac

if ((JAVA_VERSION < JENKINS_MIN_JAVA)); then
    error_exit "Jenkins LTS requires Java ${JENKINS_MIN_JAVA} or newer; refusing to install Java ${JAVA_VERSION}" 2
fi

OS="$(detect_os)"
OS_ID="$(detect_os_id)"
OS_MAJOR="$(detect_os_major)"

print_header "Jenkins Installer"
print_info "Platform        : $(detect_os_pretty) [$(detect_arch)]"
print_info "Channel         : ${JENKINS_CHANNEL}"
print_info "Java            : ${JAVA_VERSION}"
print_info "Listen port     : ${JENKINS_PORT}"
is_dry_run && print_warning "DRY RUN — no changes will be applied"

# ---------------------------------------------------------------------------
# Java
# ---------------------------------------------------------------------------
installed_java_major() {
    command_exists java || return 1
    # `java -version` prints "21.0.7" (modern) or "1.8.0_402" (legacy 8).
    local raw major
    raw="$(java -version 2>&1 | awk -F'"' '/version/{print $2; exit}')"
    major="${raw%%.*}"
    [[ "$major" == "1" ]] && major="${raw#1.}" && major="${major%%.*}"
    [[ "$major" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$major"
}

install_java() {
    local current
    if current="$(installed_java_major)"; then
        if ((current >= JENKINS_MIN_JAVA)); then
            print_success "Java ${current} already installed and supported by Jenkins"
            return 0
        fi
        print_warning "Java ${current} is below the Jenkins minimum (${JENKINS_MIN_JAVA}); installing Java ${JAVA_VERSION}"
    fi

    print_header "Installing OpenJDK ${JAVA_VERSION}"
    case "$OS" in
        rhel)
            pkg_install "java-${JAVA_VERSION}-openjdk-headless" "java-${JAVA_VERSION}-openjdk-devel"
            ;;
        debian)
            pkg_refresh
            pkg_install "openjdk-${JAVA_VERSION}-jre-headless" "openjdk-${JAVA_VERSION}-jdk-headless" \
                || pkg_install "openjdk-${JAVA_VERSION}-jdk"
            ;;
        suse)
            pkg_install "java-${JAVA_VERSION}-openjdk-headless" "java-${JAVA_VERSION}-openjdk-devel"
            ;;
        *)
            error_exit "Automated JDK installation is not supported on ${OS_ID}"
            ;;
    esac

    is_dry_run && return 0
    current="$(installed_java_major)" || error_exit "Java installation failed"
    print_success "Java ${current} installed"
}

# ---------------------------------------------------------------------------
# Jenkins package repository
# ---------------------------------------------------------------------------
# The Jenkins project rotated its package signing key; the 2023 key is the one
# currently signing both the LTS and weekly repositories.
add_jenkins_repo() {
    print_header "Configuring the Jenkins package repository"

    local rpm_path deb_path
    if [[ "$JENKINS_CHANNEL" == "lts" ]]; then
        rpm_path="redhat-stable"
        deb_path="debian-stable"
    else
        rpm_path="redhat"
        deb_path="debian"
    fi

    case "$OS" in
        rhel)
            add_yum_repo "jenkins" \
                "Jenkins (${JENKINS_CHANNEL})" \
                "https://pkg.jenkins.io/${rpm_path}" \
                "https://pkg.jenkins.io/${rpm_path}/jenkins.io-2023.key"
            # Importing up front turns a mid-transaction GPG prompt into a
            # clean failure here if the key ever rotates again.
            run_cmd rpm --import "https://pkg.jenkins.io/${rpm_path}/jenkins.io-2023.key" \
                || print_warning "Could not pre-import the Jenkins signing key"
            ;;
        debian)
            pkg_refresh
            pkg_install curl gnupg ca-certificates
            add_apt_repo "jenkins" \
                "https://pkg.jenkins.io/${deb_path}/jenkins.io-2023.key" \
                "https://pkg.jenkins.io/${deb_path}" \
                "binary/" \
                "" \
                "$(detect_arch)"
            ;;
        *)
            error_exit "Jenkins packages are not published for ${OS_ID}"
            ;;
    esac
    print_success "Jenkins repository configured"
}

install_jenkins() {
    print_header "Installing Jenkins"
    # fontconfig and a font package are required for headless chart rendering.
    case "$OS" in
        rhel) pkg_install jenkins fontconfig ;;
        debian) pkg_install jenkins fontconfig ;;
    esac
    print_success "Jenkins package installed"
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
# Modern Jenkins packages ship a plain systemd unit and ignore the historical
# /etc/sysconfig/jenkins and /etc/default/jenkins files, so port, heap and
# wizard settings all belong in a drop-in override.
configure_jenkins() {
    print_header "Configuring the Jenkins service"

    local java_opts="-Djava.awt.headless=true"
    [[ -n "$JENKINS_HEAP" ]] && java_opts+=" -Xmx${JENKINS_HEAP}"
    [[ "$SKIP_SETUP_WIZARD" == "yes" ]] && java_opts+=" -Djenkins.install.runSetupWizard=false"

    write_file /etc/systemd/system/jenkins.service.d/override.conf 0644 <<EOF
# Managed by infra-ops-toolkit ${IOT_VERSION}
[Service]
Environment="JENKINS_PORT=${JENKINS_PORT}"
Environment="JENKINS_HOME=${JENKINS_HOME}"
Environment="JAVA_OPTS=${java_opts}"
EOF

    run_cmd systemctl daemon-reload
    print_success "Service override written (port ${JENKINS_PORT})"

    # SELinux confines the Jenkins unit to the well-known HTTP port set; a
    # custom port has to be labelled or the service fails to bind.
    if [[ "$(selinux_status)" == "Enforcing" && "$JENKINS_PORT" != "8080" ]]; then
        if command_exists semanage; then
            run_cmd semanage port -a -t http_port_t -p tcp "$JENKINS_PORT" 2>/dev/null \
                || run_cmd semanage port -m -t http_port_t -p tcp "$JENKINS_PORT" \
                || print_warning "Could not label port ${JENKINS_PORT} for SELinux"
        else
            print_warning "SELinux is enforcing and semanage is missing; install policycoreutils-python-utils"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Post-install
# ---------------------------------------------------------------------------
summary() {
    print_header "Installation Complete"

    local ip
    ip="$(get_private_ip 2>/dev/null || echo localhost)"
    local url="http://${ip}:${JENKINS_PORT}"

    print_success "Jenkins is installed and running"
    echo
    print_info "URL           : ${url}"
    print_info "JENKINS_HOME  : ${JENKINS_HOME}"
    print_info "Channel       : ${JENKINS_CHANNEL}"
    command_exists java && print_info "Java          : $(java -version 2>&1 | head -1)"
    echo

    local secret="${JENKINS_HOME}/secrets/initialAdminPassword"
    if [[ "$SKIP_SETUP_WIZARD" == "yes" ]]; then
        print_info "Setup wizard is disabled — configure the controller via JCasC."
    elif [[ -r "$secret" ]]; then
        print_info "Initial admin password:"
        printf '  %s\n' "$(cat "$secret")"
    else
        print_warning "Initial password not readable yet; run: sudo cat ${secret}"
    fi

    echo
    print_info "Operate:"
    print_info "  systemctl status jenkins"
    print_info "  journalctl -u jenkins -f"
    print_info "  systemctl edit jenkins      # further overrides"
    echo
    print_info "Next steps:"
    print_info "  1. Open ${url} and unlock with the password above"
    print_info "  2. Install plugins, create the first admin user"
    print_info "  3. Put the controller behind TLS — see installation_scripts/install_nginx.sh"

    log_success "Jenkins installation completed (channel=${JENKINS_CHANNEL}, port=${JENKINS_PORT})"
}

main() {
    install_java
    add_jenkins_repo
    install_jenkins
    configure_jenkins

    if [[ "$CONFIGURE_FIREWALL" == "yes" ]]; then
        open_firewall_port "$JENKINS_PORT" tcp || print_warning "Firewall not configured"
    fi

    start_and_enable jenkins
    is_dry_run || wait_for_service jenkins 120 || true
    is_dry_run || wait_for_port 127.0.0.1 "$JENKINS_PORT" 120 || true
    summary
}

main
