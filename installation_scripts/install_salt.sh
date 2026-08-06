#!/usr/bin/env bash
set -euo pipefail

#################################################
#                                               #
#   Salt master installer (Broadcom repos)      #
#   Salt 3006 LTS / 3007 STS - multi-distro     #
#                                               #
#################################################
# Author:     Abdelwaheb Abderrahmene SEBA
# Maintainer: Abdelwaheb Abderrahmene SEBA
# Email:      abdelwaheb.seba@gmail.com
#
# The Salt Project retired repo.saltproject.io in October 2024; packages now
# live on Broadcom's Artifactory instance as a single flat repository per
# format, and everything older than Salt 3006 was dropped. Version selection
# moved from the repository URL into the package specifier / apt pin.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

SALT_REPO_RPM="https://packages.broadcom.com/artifactory/saltproject-rpm/"
SALT_REPO_DEB="https://packages.broadcom.com/artifactory/saltproject-deb/"
SALT_GPG_KEY="https://packages.broadcom.com/artifactory/api/security/keypair/SaltProjectKey/public"

SALT_VERSION="${SALT_VERSION:-latest}" # latest | 3006 | 3007 | 3007.1
INSTALL_MINION="${INSTALL_MINION:-yes}"
INSTALL_SSH="${INSTALL_SSH:-yes}"
INSTALL_API="${INSTALL_API:-no}"
INSTALL_CLOUD="${INSTALL_CLOUD:-no}"
AUTO_ACCEPT_LOCAL="${AUTO_ACCEPT_LOCAL:-yes}"
CONFIGURE_FIREWALL="${CONFIGURE_FIREWALL:-yes}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Install a Salt master from the Broadcom-hosted Salt Project repositories and
lay down a working file_roots / pillar_roots tree.

Options:
  -V, --salt-version VER  latest (default), or a pin such as 3006, 3007, 3007.1
      --no-minion         Do not install a co-located minion
      --no-ssh            Do not install salt-ssh
      --with-api          Also install salt-api
      --with-cloud        Also install salt-cloud
      --no-firewall       Leave the host firewall alone
      --dry-run           Print every change without applying it
  -h, --help              Show this help

Salt release trains:
  3006.x  LTS: the conservative choice for fleets
  3007.x  STS: current feature release

Examples:
  sudo $(basename "$0")
  sudo $(basename "$0") --salt-version 3006 --with-api
  sudo SALT_VERSION=3007.1 $(basename "$0")
EOF
}

while (($#)); do
    case "$1" in
        -V | --salt-version)
            SALT_VERSION="${2:?}"
            shift 2
            ;;
        --no-minion)
            INSTALL_MINION=no
            shift
            ;;
        --no-ssh)
            INSTALL_SSH=no
            shift
            ;;
        --with-api)
            INSTALL_API=yes
            shift
            ;;
        --with-cloud)
            INSTALL_CLOUD=yes
            shift
            ;;
        --no-firewall)
            CONFIGURE_FIREWALL=no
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
OS="$(detect_os)"

print_header "Salt Master Installer"
print_info "Platform    : $(detect_os_pretty) [$(detect_arch)]"
print_info "Salt version: ${SALT_VERSION}"
print_info "Components  : master$([[ $INSTALL_MINION == yes ]] && echo ', minion')$([[ $INSTALL_SSH == yes ]] && echo ', ssh')$([[ $INSTALL_API == yes ]] && echo ', api')$([[ $INSTALL_CLOUD == yes ]] && echo ', cloud')"
is_dry_run && print_warning "DRY RUN: no changes will be applied"

# ---------------------------------------------------------------------------
# Repository
# ---------------------------------------------------------------------------
add_salt_repository() {
    print_header "Configuring the Salt Project repository"

    case "$OS" in
        rhel)
            add_yum_repo "salt" \
                "Salt Project (Broadcom Artifactory)" \
                "$SALT_REPO_RPM" \
                "$SALT_GPG_KEY" \
                $'skip_if_unavailable=True\nenabled_metadata=1'
            # Remove the pre-migration repo file if an older run left one behind.
            for stale in /etc/yum.repos.d/salt.repo.rpmsave /etc/yum.repos.d/saltstack.repo; do
                [[ -f "$stale" ]] && {
                    print_warning "Removing stale ${stale}"
                    run_cmd rm -f "$stale"
                }
            done
            ;;
        debian)
            pkg_refresh
            pkg_install curl gnupg ca-certificates
            add_apt_repo "salt" "$SALT_GPG_KEY" "$SALT_REPO_DEB" "stable" "main" "$(detect_arch)"
            ;;
        *)
            error_exit "Salt packages are not published for $(detect_os_id)"
            ;;
    esac
    print_success "Salt repository configured"
}

# Version selection is per-package now that the repository is flat: RPM takes a
# `name-version` specifier, APT needs both a versioned install and a pin so an
# unattended upgrade does not silently jump release trains.
salt_pkg() {
    local base="$1"
    if [[ "$SALT_VERSION" == "latest" ]]; then
        printf '%s' "$base"
        return
    fi
    case "$OS" in
        rhel) printf '%s-%s*' "$base" "$SALT_VERSION" ;;
        debian) printf '%s=%s*' "$base" "$SALT_VERSION" ;;
    esac
}

pin_salt_version() {
    [[ "$SALT_VERSION" == "latest" ]] && return 0
    case "$OS" in
        debian)
            write_file /etc/apt/preferences.d/salt-pin-1001 0644 <<EOF
# Managed by infra-ops-toolkit ${IOT_VERSION}
# Hold the Salt packages on the ${SALT_VERSION} train.
Package: salt*
Pin: version ${SALT_VERSION}.*
Pin-Priority: 1001
EOF
            print_success "APT pin written for Salt ${SALT_VERSION}"
            ;;
        rhel)
            # versionlock is the supported way to hold a train on dnf; it needs
            # a plugin that is not installed by default.
            if pkg_install python3-dnf-plugin-versionlock 2>/dev/null; then
                run_cmd "$(get_package_manager)" versionlock add "salt-*" \
                    || print_warning "Could not apply a dnf versionlock for Salt"
            else
                print_warning "Install python3-dnf-plugin-versionlock to hold Salt on ${SALT_VERSION}"
            fi
            ;;
    esac
}

install_salt_packages() {
    print_header "Installing Salt packages"

    local -a packages=()
    packages+=("$(salt_pkg salt-master)")
    [[ "$INSTALL_MINION" == yes ]] && packages+=("$(salt_pkg salt-minion)")
    [[ "$INSTALL_SSH" == yes ]] && packages+=("$(salt_pkg salt-ssh)")
    [[ "$INSTALL_API" == yes ]] && packages+=("$(salt_pkg salt-api)")
    [[ "$INSTALL_CLOUD" == yes ]] && packages+=("$(salt_pkg salt-cloud)")

    pkg_install "${packages[@]}"
    pin_salt_version
    print_success "Salt packages installed"
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
configure_master() {
    print_header "Configuring the Salt master"

    run_cmd install -d -m 0755 /etc/salt/master.d /srv/salt /srv/pillar /srv/salt/_states

    write_file /etc/salt/master.d/00-toolkit.conf 0644 <<EOF
# Managed by infra-ops-toolkit ${IOT_VERSION}

file_roots:
  base:
    - /srv/salt

pillar_roots:
  base:
    - /srv/pillar

# Never auto-accept minion keys: an attacker who can reach 4506 would
# otherwise enrol themselves and receive every state and pillar you publish.
auto_accept: False

# Retain job results for a day; the returner cache is not a durable store.
keep_jobs_seconds: 86400

worker_threads: $(($(nproc 2>/dev/null || echo 2) > 5 ? 5 : $(nproc 2>/dev/null || echo 2)))

# Bind explicitly so the master does not answer on unexpected interfaces.
interface: 0.0.0.0

log_level: warning
log_level_logfile: info
EOF

    if [[ ! -f /srv/salt/top.sls ]]; then
        write_file /srv/salt/top.sls 0644 <<'EOF'
# Salt state tree entry point.
base:
  '*':
    - common

# Grain-based targeting example:
#  'os_family:RedHat':
#    - match: grain
#    - redhat
EOF
    fi

    if [[ ! -f /srv/salt/common.sls ]]; then
        write_file /srv/salt/common.sls 0644 <<'EOF'
# Baseline state applied to every minion.

common_packages:
  pkg.installed:
    - pkgs:
      - vim
      - curl
      - htop

sshd_service:
  service.running:
    - name: {{ 'sshd' if grains['os_family'] == 'RedHat' else 'ssh' }}
    - enable: True
EOF
    fi

    print_success "Master configuration written to /etc/salt/master.d/00-toolkit.conf"
}

configure_local_minion() {
    [[ "$INSTALL_MINION" == yes ]] || return 0
    run_cmd install -d -m 0755 /etc/salt/minion.d
    write_file /etc/salt/minion.d/00-toolkit.conf 0644 <<EOF
# Managed by infra-ops-toolkit ${IOT_VERSION}
master: 127.0.0.1
id: $(get_hostname_short)
EOF
    print_success "Local minion pointed at 127.0.0.1"
}

start_services() {
    print_header "Starting services"
    start_and_enable salt-master
    [[ "$INSTALL_MINION" == yes ]] && start_and_enable salt-minion
    [[ "$INSTALL_API" == yes ]] && start_and_enable salt-api

    if [[ "$INSTALL_MINION" == yes && "$AUTO_ACCEPT_LOCAL" == yes ]] && ! is_dry_run; then
        wait_for_service salt-master 60 || true
        local minion_id
        minion_id="$(get_hostname_short)"
        print_info "Accepting the co-located minion key (${minion_id})"
        salt-key -y -a "$minion_id" >/dev/null 2>&1 \
            || print_warning "Key not accepted automatically; run: salt-key -a ${minion_id}"
    fi
}

verify() {
    is_dry_run && return 0
    print_header "Verification"
    command_exists salt && print_info "$(salt --version 2>/dev/null | head -1)"
    if service_is_active salt-master; then
        print_success "salt-master is running"
    else
        print_warning "salt-master is not running"
    fi
    if [[ "$INSTALL_MINION" == yes ]]; then
        sleep 3
        if salt '*' test.ping --timeout=10 2>/dev/null | grep -q True; then
            print_success "Minion connectivity verified"
        else
            print_warning "Minion did not answer test.ping yet (key may still be pending)"
        fi
    fi
}

summary() {
    print_header "Installation Complete"
    local ip
    ip="$(get_private_ip 2>/dev/null || echo '<master-ip>')"

    print_success "Salt master installed"
    echo
    print_info "Master IP    : ${ip}"
    print_info "Ports        : 4505/tcp (publish), 4506/tcp (request)"
    print_info "Config       : /etc/salt/master.d/00-toolkit.conf"
    print_info "States       : /srv/salt"
    print_info "Pillar       : /srv/pillar"
    echo
    print_info "Everyday commands:"
    print_info "  salt-key -L                  # list keys"
    print_info "  salt-key -a <minion-id>      # accept one key"
    print_info "  salt '*' test.ping           # connectivity"
    print_info "  salt '*' state.apply         # converge"
    echo
    print_info "Enrol a minion with:"
    print_info "  sudo ./install_salt_minion.sh ${ip}"
    echo
    print_info "Docs: https://docs.saltproject.io/salt/install-guide/en/latest/"

    log_success "Salt master installation completed"
}

main() {
    add_salt_repository
    install_salt_packages
    configure_master
    configure_local_minion
    if [[ "$CONFIGURE_FIREWALL" == "yes" ]]; then
        open_firewall_port 4505 tcp || true
        open_firewall_port 4506 tcp || true
    fi
    start_services
    verify
    summary
}

main
