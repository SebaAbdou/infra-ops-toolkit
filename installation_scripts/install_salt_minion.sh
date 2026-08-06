#!/usr/bin/env bash
set -euo pipefail

#################################################
#                                               #
#   Salt minion installer (Broadcom repos)      #
#   Salt 3006 LTS / 3007 STS - multi-distro     #
#                                               #
#################################################
# Author:     Abdelwaheb Abderrahmene SEBA
# Maintainer: Abdelwaheb Abderrahmene SEBA
# Email:      abdelwaheb.seba@gmail.com

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

SALT_REPO_RPM="https://packages.broadcom.com/artifactory/saltproject-rpm/"
SALT_REPO_DEB="https://packages.broadcom.com/artifactory/saltproject-deb/"
SALT_GPG_KEY="https://packages.broadcom.com/artifactory/api/security/keypair/SaltProjectKey/public"

SALT_MASTER="${SALT_MASTER:-}"
MINION_ID="${MINION_ID:-}"
SALT_VERSION="${SALT_VERSION:-latest}"
MASTER_FINGERPRINT="${MASTER_FINGERPRINT:-}"
START_MINION="${START_MINION:-yes}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS] <master-host-or-ip>

Install a Salt minion and point it at a master. The minion key must still be
accepted on the master (\`salt-key -a ${MINION_ID}\`) before it can be targeted.

Options:
  -i, --id ID             Minion id (default: this host's FQDN)
  -V, --salt-version VER  latest (default), or a pin such as 3006, 3007.1
  -F, --fingerprint FP    Pin the master's public key fingerprint (recommended)
      --no-start          Install and configure but do not start the service
      --dry-run           Print every change without applying it
  -h, --help              Show this help

Why pin the fingerprint:
  Without master_finger, a minion accepts whatever master answers on 4506 the
  first time it connects. On an untrusted network that is a straightforward
  man-in-the-middle. Read the value on the master with:
      salt-key -F master   # look at "master.pub"

Examples:
  sudo $(basename "$0") 10.0.0.10
  sudo $(basename "$0") --id web01 --fingerprint ab:cd:... salt.internal
  sudo SALT_VERSION=3006 $(basename "$0") 10.0.0.10
EOF
}

POSITIONAL=()
while (($#)); do
    case "$1" in
        -i | --id)
            MINION_ID="${2:?}"
            shift 2
            ;;
        -V | --salt-version)
            SALT_VERSION="${2:?}"
            shift 2
            ;;
        -F | --fingerprint)
            MASTER_FINGERPRINT="${2:?}"
            shift 2
            ;;
        --no-start)
            START_MINION=no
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
        -*)
            print_error "Unknown option: $1"
            usage >&2
            exit 2
            ;;
        *)
            POSITIONAL+=("$1")
            shift
            ;;
    esac
done

((${#POSITIONAL[@]})) && SALT_MASTER="${POSITIONAL[0]}"

init_script --root --check-os
OS="$(detect_os)"

# Resolved after the library loads, so get_fqdn is available.
MINION_ID="${MINION_ID:-$(get_fqdn)}"

[[ -n "$SALT_MASTER" ]] || {
    print_error "A master host or IP is required"
    usage >&2
    exit 2
}

# The master address lands verbatim in a config file, reject anything that
# could inject extra YAML keys or shell metacharacters.
validate_safe_string "$SALT_MASTER" "master address" || exit 2
if ! validate_ip "$SALT_MASTER" 2>/dev/null && ! validate_domain "$SALT_MASTER" 2>/dev/null; then
    if [[ ! "$SALT_MASTER" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then
        error_exit "Invalid master address: ${SALT_MASTER}" 2
    fi
fi
validate_safe_string "$MINION_ID" "minion id" || exit 2

print_header "Salt Minion Installer"
print_info "Platform    : $(detect_os_pretty) [$(detect_arch)]"
print_info "Master      : ${SALT_MASTER}"
print_info "Minion id   : ${MINION_ID}"
print_info "Salt version: ${SALT_VERSION}"
if [[ -n "$MASTER_FINGERPRINT" ]]; then
    print_info "Fingerprint : pinned"
else
    print_warning "No master fingerprint pinned, the first connection is trust-on-first-use"
fi
is_dry_run && print_warning "DRY RUN: no changes will be applied"

add_salt_repository() {
    print_header "Configuring the Salt Project repository"
    case "$OS" in
        rhel)
            add_yum_repo "salt" \
                "Salt Project (Broadcom Artifactory)" \
                "$SALT_REPO_RPM" \
                "$SALT_GPG_KEY" \
                $'skip_if_unavailable=True\nenabled_metadata=1'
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
}

install_minion() {
    print_header "Installing salt-minion"
    local pkg="salt-minion"
    if [[ "$SALT_VERSION" != "latest" ]]; then
        case "$OS" in
            rhel) pkg="salt-minion-${SALT_VERSION}*" ;;
            debian) pkg="salt-minion=${SALT_VERSION}*" ;;
        esac
    fi
    pkg_install "$pkg"

    if [[ "$SALT_VERSION" != "latest" && "$OS" == "debian" ]]; then
        write_file /etc/apt/preferences.d/salt-pin-1001 0644 <<EOF
# Managed by infra-ops-toolkit ${IOT_VERSION}
Package: salt*
Pin: version ${SALT_VERSION}.*
Pin-Priority: 1001
EOF
    fi
    print_success "salt-minion installed"
}

configure_minion() {
    print_header "Configuring the minion"
    run_cmd install -d -m 0755 /etc/salt/minion.d

    {
        printf '# Managed by infra-ops-toolkit %s\n' "$IOT_VERSION"
        printf 'master: %s\n' "$SALT_MASTER"
        printf 'id: %s\n' "$MINION_ID"
        [[ -n "$MASTER_FINGERPRINT" ]] && printf 'master_finger: "%s"\n' "$MASTER_FINGERPRINT"
        cat <<'EOF'

# Retry rather than exit when the master is briefly unreachable, so a minion
# survives a master restart or a boot-order race without manual intervention.
master_tries: -1
retry_dns: 30
random_reauth_delay: 60
recon_default: 1000
recon_max: 60000
recon_randomize: True

log_level: warning
log_level_logfile: info
EOF
    } | write_file /etc/salt/minion.d/00-toolkit.conf 0644

    print_success "Minion configuration written to /etc/salt/minion.d/00-toolkit.conf"
}

summary() {
    print_header "Installation Complete"
    print_success "Salt minion configured for master ${SALT_MASTER}"
    echo
    print_info "Minion id : ${MINION_ID}"
    print_info "Config    : /etc/salt/minion.d/00-toolkit.conf"
    print_info "Keys      : /etc/salt/pki/minion/"
    echo
    print_warning "The minion cannot be targeted until its key is accepted."
    print_info "On the master run:"
    print_info "  salt-key -L                     # list pending keys"
    print_info "  salt-key -a '${MINION_ID}'      # accept this minion"
    print_info "  salt '${MINION_ID}' test.ping   # verify"
    echo
    print_info "Local troubleshooting:"
    print_info "  systemctl status salt-minion"
    print_info "  journalctl -u salt-minion -f"
    print_info "  salt-call --local grains.items"

    log_success "Salt minion installation completed (master=${SALT_MASTER}, id=${MINION_ID})"
}

main() {
    add_salt_repository
    install_minion
    configure_minion
    if [[ "$START_MINION" == "yes" ]]; then
        start_and_enable salt-minion
    else
        print_info "Skipping service start (--no-start)"
    fi
    summary
}

main
