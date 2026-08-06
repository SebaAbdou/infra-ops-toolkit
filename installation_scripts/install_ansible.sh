#!/usr/bin/env bash
set -euo pipefail

#################################################
#                                               #
#   Ansible control node installer              #
#   distro packages, pipx, or an isolated venv  #
#                                               #
#################################################
# Author:     Abdelwaheb Abderrahmene SEBA
# Maintainer: Abdelwaheb Abderrahmene SEBA
# Email:      abdelwaheb.seba@gmail.com
#
# Every currently supported distribution marks its system Python as
# externally managed (PEP 668), so `pip install ansible` into /usr fails by
# design. The pip path here therefore installs into pipx or a dedicated venv
# and symlinks the entry points onto PATH.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

ANSIBLE_VERSION="${ANSIBLE_VERSION:-latest}"
INSTALL_METHOD="${INSTALL_METHOD:-package}" # package | pipx | venv
INSTALL_TYPE="${INSTALL_TYPE:-full}"        # full (ansible) | core (ansible-core)
VENV_PATH="${VENV_PATH:-/opt/ansible}"
INSTALL_COLLECTIONS="${INSTALL_COLLECTIONS:-yes}"
CONFIGURE_GLOBAL="${CONFIGURE_GLOBAL:-yes}"

# Collections a control node almost always ends up needing.
DEFAULT_COLLECTIONS=(
    ansible.posix
    community.general
    community.crypto
    community.docker
    ansible.utils
)

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Install an Ansible control node and lay down a sane /etc/ansible baseline.

Options:
  -m, --method METHOD     package (default), pipx, or venv
  -t, --type TYPE         full (the ansible batteries-included package) or core
  -V, --version VERSION   Version to install with pipx/venv (default: latest)
      --venv PATH         Virtualenv location for --method venv (default: /opt/ansible)
      --no-collections    Skip installing the default collections
      --no-global-config  Do not write /etc/ansible/ansible.cfg
      --dry-run           Print every change without applying it
  -h, --help              Show this help

Methods:
  package  Distribution packages. Stable and patched by the vendor, but the
           version trails upstream — usually the right default.
  pipx     Upstream release in its own venv with entry points on PATH. The
           correct way to get a current Ansible on a PEP 668 distribution.
  venv     Upstream release in an explicit virtualenv you control. Best when
           the control node also carries pinned collection dependencies.

Examples:
  sudo $(basename "$0")
  sudo $(basename "$0") --method pipx --type core
  sudo $(basename "$0") --method venv --version 11.2.0 --venv /opt/ansible
EOF
}

while (($#)); do
    case "$1" in
        -m | --method)
            INSTALL_METHOD="${2:?}"
            shift 2
            ;;
        -t | --type)
            INSTALL_TYPE="${2:?}"
            shift 2
            ;;
        -V | --version)
            ANSIBLE_VERSION="${2:?}"
            shift 2
            ;;
        --venv)
            VENV_PATH="${2:?}"
            INSTALL_METHOD=venv
            shift 2
            ;;
        --no-collections)
            INSTALL_COLLECTIONS=no
            shift
            ;;
        --no-global-config)
            CONFIGURE_GLOBAL=no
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

case "$INSTALL_METHOD" in package | pipx | venv) ;; *) error_exit "Invalid method: ${INSTALL_METHOD}" 2 ;; esac
case "$INSTALL_TYPE" in full | core) ;; *) error_exit "Invalid type: ${INSTALL_TYPE}" 2 ;; esac

init_script --root --check-os
OS="$(detect_os)"
PACKAGE_NAME="$([[ "$INSTALL_TYPE" == core ]] && echo ansible-core || echo ansible)"

print_header "Ansible Control Node Installer"
print_info "Platform : $(detect_os_pretty) [$(detect_arch)]"
print_info "Method   : ${INSTALL_METHOD}"
print_info "Package  : ${PACKAGE_NAME} (${ANSIBLE_VERSION})"
is_dry_run && print_warning "DRY RUN — no changes will be applied"

# ---------------------------------------------------------------------------
# Install paths
# ---------------------------------------------------------------------------
install_from_package() {
    print_header "Installing ${PACKAGE_NAME} from distribution packages"

    case "$OS" in
        rhel)
            # RHEL 9/10 ship ansible-core in AppStream; the full `ansible`
            # package with all collections comes from EPEL.
            if [[ "$INSTALL_TYPE" == "full" ]]; then
                enable_epel || print_warning "EPEL unavailable; falling back to ansible-core"
            fi
            pkg_install "$PACKAGE_NAME" || {
                print_warning "${PACKAGE_NAME} not available; installing ansible-core"
                pkg_install ansible-core
            }
            ;;
        debian)
            pkg_refresh
            # The Ansible PPA only publishes for Ubuntu, and lags new releases;
            # Debian 12/13 and Ubuntu 24.04+ carry a recent enough ansible-core
            # in the distribution archive, so the archive is preferred.
            pkg_install "$PACKAGE_NAME" || {
                print_warning "${PACKAGE_NAME} not in the archive; installing ansible-core"
                pkg_install ansible-core
            }
            ;;
        suse)
            pkg_install ansible
            ;;
        arch)
            pkg_install ansible
            ;;
        *)
            error_exit "No distribution package path for $(detect_os_id); try --method pipx"
            ;;
    esac
    print_success "Ansible installed from distribution packages"
}

install_with_pipx() {
    print_header "Installing ${PACKAGE_NAME} with pipx"

    if ! command_exists pipx; then
        print_info "Installing pipx"
        case "$OS" in
            rhel) pkg_install pipx || { enable_epel && pkg_install pipx; } ;;
            debian)
                pkg_refresh
                pkg_install pipx
                ;;
            suse) pkg_install python3-pipx ;;
            arch) pkg_install python-pipx ;;
        esac
    fi
    command_exists pipx || is_dry_run || error_exit "pipx could not be installed"

    local spec="$PACKAGE_NAME"
    [[ "$ANSIBLE_VERSION" != "latest" ]] && spec="${PACKAGE_NAME}==${ANSIBLE_VERSION}"

    # --global puts the entry points in /usr/local/bin so every user, and
    # cron/systemd, resolves them without a PATH tweak.
    run_cmd pipx install --global "$spec" \
        || run_cmd env PIPX_HOME=/opt/pipx PIPX_BIN_DIR=/usr/local/bin pipx install "$spec" \
        || error_exit "pipx installation of ${spec} failed"

    # ansible-core alone cannot manage much; inject the community modules the
    # distro package would otherwise have brought in.
    run_cmd pipx inject --global "$PACKAGE_NAME" jmespath netaddr passlib 2>/dev/null || true
    print_success "Ansible installed with pipx"
}

install_in_venv() {
    print_header "Installing ${PACKAGE_NAME} into ${VENV_PATH}"

    case "$OS" in
        rhel) pkg_install python3 python3-pip ;;
        debian)
            pkg_refresh
            pkg_install python3 python3-pip python3-venv
            ;;
        *) pkg_install python3 python3-pip ;;
    esac

    local spec="$PACKAGE_NAME"
    [[ "$ANSIBLE_VERSION" != "latest" ]] && spec="${PACKAGE_NAME}==${ANSIBLE_VERSION}"

    python_venv_install "$VENV_PATH" "$spec" jmespath netaddr passlib

    print_info "Linking entry points into /usr/local/bin"
    local binary
    for binary in ansible ansible-playbook ansible-galaxy ansible-vault \
        ansible-doc ansible-config ansible-inventory ansible-lint; do
        [[ -x "${VENV_PATH}/bin/${binary}" ]] \
            && run_cmd ln -sf "${VENV_PATH}/bin/${binary}" "/usr/local/bin/${binary}"
    done
    print_success "Ansible installed in ${VENV_PATH}"
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
configure_ansible() {
    [[ "$CONFIGURE_GLOBAL" == "yes" ]] || {
        print_info "Skipping global configuration"
        return 0
    }
    print_header "Writing the global Ansible configuration"

    run_cmd install -d -m 0755 /etc/ansible/inventory /etc/ansible/group_vars /etc/ansible/host_vars
    run_cmd install -d -m 0750 /var/log/ansible

    if [[ -f /etc/ansible/ansible.cfg ]]; then
        backup_file /etc/ansible/ansible.cfg >/dev/null
    fi

    write_file /etc/ansible/ansible.cfg 0644 <<'EOF'
# Managed by infra-ops-toolkit — control node defaults.
[defaults]
inventory              = /etc/ansible/inventory
roles_path             = /etc/ansible/roles:/usr/share/ansible/roles
collections_path       = /usr/share/ansible/collections:~/.ansible/collections
interpreter_python     = auto_silent
gathering              = smart
fact_caching           = jsonfile
fact_caching_connection = /var/tmp/ansible_facts
fact_caching_timeout   = 7200
# community.general.yaml was removed in community.general 12.0.0; the built-in
# default callback renders YAML natively via result_format.
stdout_callback        = ansible.builtin.default
result_format          = yaml
callbacks_enabled      = ansible.posix.profile_tasks, ansible.posix.timer
forks                  = 20
retry_files_enabled    = False
deprecation_warnings   = True
log_path               = /var/log/ansible/ansible.log

# host_key_checking stays ON. Disabling it is the single most common way an
# Ansible control node ends up trusting a spoofed target; use a managed
# known_hosts file or ssh-keyscan during provisioning instead.
host_key_checking      = True

[privilege_escalation]
become        = True
become_method = sudo
become_user   = root
become_ask_pass = False

[ssh_connection]
pipelining   = True
ssh_args     = -o ControlMaster=auto -o ControlPersist=300s -o PreferredAuthentications=publickey
control_path = /tmp/ansible-ssh-%%h-%%p-%%r

[persistent_connection]
connect_timeout = 30
command_timeout = 60
EOF
    print_success "Wrote /etc/ansible/ansible.cfg"

    if [[ ! -f /etc/ansible/inventory/hosts.yml ]]; then
        write_file /etc/ansible/inventory/hosts.yml 0644 <<'EOF'
# Ansible inventory (YAML form).
all:
  children:
    local:
      hosts:
        localhost:
          ansible_connection: local
    # webservers:
    #   hosts:
    #     web01.example.com:
    #     web02.example.com:
EOF
        print_success "Wrote /etc/ansible/inventory/hosts.yml"
    fi
}

install_collections() {
    [[ "$INSTALL_COLLECTIONS" == "yes" ]] || return 0
    command_exists ansible-galaxy || {
        print_warning "ansible-galaxy not on PATH; skipping collections"
        return 0
    }

    print_header "Installing default collections"
    run_cmd install -d -m 0755 /usr/share/ansible/collections

    local collection
    for collection in "${DEFAULT_COLLECTIONS[@]}"; do
        print_info "Installing ${collection}"
        run_cmd ansible-galaxy collection install --upgrade \
            -p /usr/share/ansible/collections "$collection" \
            || print_warning "Failed to install ${collection}"
    done
    print_success "Collections installed under /usr/share/ansible/collections"
}

verify() {
    is_dry_run && return 0
    print_header "Verification"
    command_exists ansible || error_exit "ansible is not on PATH after installation"

    print_success "$(ansible --version | head -1)"
    print_info "Binary      : $(command -v ansible)"
    print_info "Python      : $(ansible --version | awk -F'= ' '/python version/{print $2; exit}')"
    print_info "Config file : $(ansible --version | awk -F'= ' '/config file/{print $2; exit}')"

    if ansible localhost -m ping -o >/dev/null 2>&1; then
        print_success "ansible localhost -m ping succeeded"
    else
        print_warning "Local ping module failed — check /etc/ansible/ansible.cfg"
    fi
}

summary() {
    print_header "Installation Complete"
    print_success "Ansible control node ready"
    echo
    print_info "Config     : /etc/ansible/ansible.cfg"
    print_info "Inventory  : /etc/ansible/inventory/hosts.yml"
    print_info "Collections: /usr/share/ansible/collections"
    [[ "$INSTALL_METHOD" == "venv" ]] && print_info "Virtualenv : ${VENV_PATH}"
    echo
    print_info "This repository ships ready-made roles that wrap every installer:"
    print_info "  ansible-playbook -i ansible/inventory/hosts.yml ansible/playbooks/site.yml"
    echo
    print_info "Try:"
    print_info "  ansible localhost -m ping"
    print_info "  ansible-inventory --list"
    print_info "  ansible-galaxy collection list"

    log_success "Ansible installation completed (method=${INSTALL_METHOD})"
}

main() {
    if command_exists ansible && ! is_dry_run; then
        print_info "Ansible is already installed: $(ansible --version | head -1)"
        confirm "Reinstall / upgrade anyway?" "no" || {
            print_info "Nothing to do."
            exit 0
        }
    fi

    case "$INSTALL_METHOD" in
        package) install_from_package ;;
        pipx) install_with_pipx ;;
        venv) install_in_venv ;;
    esac

    configure_ansible
    install_collections
    verify
    summary
}

main
