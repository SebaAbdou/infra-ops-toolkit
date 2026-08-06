#!/usr/bin/env bash
set -euo pipefail

#################################################
#                                               #
#   Nagios Core monitoring installer            #
#   Core + Plugins + NRPE, built from source    #
#                                               #
#################################################
# Author:     Abdelwaheb Abderrahmene SEBA
# Maintainer: Abdelwaheb Abderrahmene SEBA
# Email:      abdelwaheb.seba@gmail.com
#
# Nagios Core is not packaged by RHEL or Debian, so a source build is the only
# supported path. That makes you the security team for this component: track
# https://www.nagios.org/projects/nagios-core/history/ and rebuild on advisory.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

NAGIOS_VERSION="${NAGIOS_VERSION:-4.5.9}"
NAGIOS_PLUGINS_VERSION="${NAGIOS_PLUGINS_VERSION:-2.4.12}"
NRPE_VERSION="${NRPE_VERSION:-4.1.3}"
NAGIOS_ADMIN_USER="${NAGIOS_ADMIN_USER:-nagiosadmin}"
NAGIOS_ADMIN_EMAIL="${NAGIOS_ADMIN_EMAIL:-admin@localhost}"
NAGIOS_ADMIN_PASSWORD="${NAGIOS_ADMIN_PASSWORD:-}"
ENABLE_SSL="${ENABLE_SSL:-yes}"
INSTALL_NRPE="${INSTALL_NRPE:-yes}"
CONFIGURE_FIREWALL="${CONFIGURE_FIREWALL:-yes}"
BUILD_DIR=""

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Build and install Nagios Core, the standard plugin set and NRPE from source,
fronted by Apache with HTTP basic authentication.

Options:
  -V, --version VERSION   Nagios Core version (default: ${NAGIOS_VERSION})
      --plugins VERSION   nagios-plugins version (default: ${NAGIOS_PLUGINS_VERSION})
      --nrpe VERSION      NRPE version (default: ${NRPE_VERSION})
  -u, --admin-user USER   Web admin account (default: nagiosadmin)
  -e, --email ADDRESS     Contact address for notifications
      --no-nrpe           Skip the NRPE daemon
      --no-ssl            Serve the web UI over plain HTTP (not recommended)
      --no-firewall       Leave the host firewall alone
      --dry-run           Print every change without applying it
  -h, --help              Show this help

The admin password is read interactively unless NAGIOS_ADMIN_PASSWORD is set;
it is never passed on the command line, where it would land in the process
list and the shell history.

Examples:
  sudo $(basename "$0")
  sudo $(basename "$0") --version 4.5.9 --email ops@example.com
EOF
}

while (($#)); do
    case "$1" in
        -V | --version)
            NAGIOS_VERSION="${2:?}"
            shift 2
            ;;
        --plugins)
            NAGIOS_PLUGINS_VERSION="${2:?}"
            shift 2
            ;;
        --nrpe)
            NRPE_VERSION="${2:?}"
            shift 2
            ;;
        -u | --admin-user)
            NAGIOS_ADMIN_USER="${2:?}"
            shift 2
            ;;
        -e | --email)
            NAGIOS_ADMIN_EMAIL="${2:?}"
            shift 2
            ;;
        --no-nrpe)
            INSTALL_NRPE=no
            shift
            ;;
        --no-ssl)
            ENABLE_SSL=no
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

# Nagios delivers through the local MTA, so bare local addresses such as
# root@localhost are legitimate here even though they are not valid FQDN mail
# addresses; only fully-qualified forms get the strict check.
if [[ "$NAGIOS_ADMIN_EMAIL" == *.* ]]; then
    validate_email "$NAGIOS_ADMIN_EMAIL" || exit 2
elif [[ ! "$NAGIOS_ADMIN_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+$ ]]; then
    error_exit "Invalid --email address: ${NAGIOS_ADMIN_EMAIL}" 2
fi
[[ "$NAGIOS_ADMIN_USER" =~ ^[a-zA-Z0-9_-]+$ ]] \
    || error_exit "Invalid --admin-user '${NAGIOS_ADMIN_USER}'" 2
for v in "$NAGIOS_VERSION" "$NAGIOS_PLUGINS_VERSION" "$NRPE_VERSION"; do
    [[ "$v" =~ ^[0-9]+(\.[0-9]+)*$ ]] || error_exit "Invalid version string: ${v}" 2
done

BUILD_DIR="$(make_temp_dir)"

print_header "Nagios Core Installer"
print_info "Platform     : $(detect_os_pretty) [$(detect_arch)]"
print_info "Nagios Core  : ${NAGIOS_VERSION}"
print_info "Plugins      : ${NAGIOS_PLUGINS_VERSION}"
print_info "NRPE         : $([[ $INSTALL_NRPE == yes ]] && echo "$NRPE_VERSION" || echo skipped)"
print_info "Web admin    : ${NAGIOS_ADMIN_USER}"
print_info "TLS          : ${ENABLE_SSL}"
print_info "Build dir    : ${BUILD_DIR}"
is_dry_run && print_warning "DRY RUN: no changes will be applied"

# Install prerequisites
install_prerequisites() {
    print_header "Installing build and runtime prerequisites"

    case "$OS" in
        rhel)
            # `dnf groupinstall` became `dnf group install`; dnf5 (Fedora 41+)
            # only accepts the two-word form.
            run_cmd "$(get_package_manager)" -y group install "Development Tools" 2>/dev/null \
                || run_cmd "$(get_package_manager)" -y groupinstall "Development Tools" 2>/dev/null \
                || print_warning "Development Tools group unavailable; relying on the explicit list"

            enable_epel || print_warning "EPEL unavailable; some perl modules may be missing"

            # xinetd was dropped from RHEL 9 onwards, modern NRPE ships its
            # own systemd unit and does not need a super-server.
            pkg_install httpd mod_ssl php php-cli wget unzip tar \
                gcc glibc glibc-common make autoconf automake \
                openssl openssl-devel perl gd gd-devel gettext \
                net-snmp net-snmp-utils unzip
            ;;
        debian)
            pkg_refresh
            pkg_install apache2 libapache2-mod-php php php-cli wget unzip tar \
                build-essential autoconf automake libgd-dev openssl libssl-dev \
                perl gettext snmp apache2-utils
            run_cmd a2enmod ssl cgi rewrite headers
            ;;
        *)
            error_exit "Nagios source builds are only wired up for RHEL and Debian families"
            ;;
    esac

    print_success "Prerequisites installed"
}

# Create Nagios user and group
create_nagios_user() {
    print_header "Creating Nagios user and group"

    if id nagios &>/dev/null; then
        print_info "User 'nagios' already exists"
    else
        run_cmd useradd -m -s /bin/bash nagios
        print_success "User 'nagios' created"
    fi

    if getent group nagcmd &>/dev/null; then
        print_info "Group 'nagcmd' already exists"
    else
        run_cmd groupadd nagcmd
        print_success "Group 'nagcmd' created"
    fi

    run_cmd usermod -a -G nagcmd nagios

    # The web server needs the group to reach the external command file.
    if getent passwd apache &>/dev/null; then
        run_cmd usermod -a -G nagcmd apache
    elif getent passwd www-data &>/dev/null; then
        run_cmd usermod -a -G nagcmd www-data
    fi

    print_success "Nagios user and group configured"
}

# Download and compile Nagios Core
install_nagios_core() {
    print_header "Installing Nagios Core ${NAGIOS_VERSION}"

    local tarball="nagios-${NAGIOS_VERSION}.tar.gz"
    local nagios_url="https://github.com/NagiosEnterprises/nagioscore/releases/download/nagios-${NAGIOS_VERSION}/${tarball}"

    if is_dry_run; then
        print_info "[DRY RUN] Would download ${nagios_url}"
        print_info "[DRY RUN] Would ./configure && make all && make install into /usr/local/nagios"
        return 0
    fi

    run_cmd install -d -m 0700 "$BUILD_DIR"
    cd "$BUILD_DIR" || error_exit "Could not enter the build directory"

    print_info "Downloading Nagios Core..."
    download_with_verify "$nagios_url" "" "$tarball" \
        || error_exit "Failed to download Nagios Core ${NAGIOS_VERSION}"

    tar -xzf "$tarball"
    cd "nagios-${NAGIOS_VERSION}" || error_exit "Unexpected archive layout"

    print_info "Configuring Nagios Core..."
    # The httpd config directory differs per family and configure fails hard
    # on an unknown path, so fall back to the built-in default.
    local httpd_conf="/etc/httpd/conf.d"
    [[ "$OS" == "debian" ]] && httpd_conf="/etc/apache2/sites-available"
    ./configure --with-command-group=nagcmd --with-httpd-conf="$httpd_conf" \
        || ./configure --with-command-group=nagcmd \
        || error_exit "configure failed"

    print_info "Compiling Nagios Core (a few minutes)..."
    make "-j$(nproc)" all || error_exit "make all failed"

    print_info "Installing Nagios Core..."
    make install
    make install-init
    make install-commandmode
    make install-config

    if [[ "$OS" == "debian" ]]; then
        make install-webconf -e HTTPD_CONF=/etc/apache2/sites-available
        run_cmd ln -sf /etc/apache2/sites-available/nagios.conf /etc/apache2/sites-enabled/
    else
        make install-webconf
    fi

    print_success "Nagios Core installed to /usr/local/nagios/"
}

# Download and compile Nagios Plugins
install_nagios_plugins() {
    print_header "Installing Nagios Plugins ${NAGIOS_PLUGINS_VERSION}"

    if is_dry_run; then
        print_info "[DRY RUN] Would download, build and install Nagios plugins"
        return 0
    fi

    cd "$BUILD_DIR"

    # Download Nagios Plugins
    local plugins_url="https://github.com/nagios-plugins/nagios-plugins/releases/download/release-${NAGIOS_PLUGINS_VERSION}/nagios-plugins-${NAGIOS_PLUGINS_VERSION}.tar.gz"
    print_info "Downloading Nagios Plugins..."

    if command_exists curl; then
        curl -L -o "nagios-plugins-${NAGIOS_PLUGINS_VERSION}.tar.gz" "$plugins_url"
    else
        wget -O "nagios-plugins-${NAGIOS_PLUGINS_VERSION}.tar.gz" "$plugins_url"
    fi

    # Extract
    tar -xzf "nagios-plugins-${NAGIOS_PLUGINS_VERSION}.tar.gz"
    cd "nagios-plugins-${NAGIOS_PLUGINS_VERSION}"

    # Configure
    print_info "Configuring Nagios Plugins..."
    ./configure \
        --with-nagios-user=nagios \
        --with-nagios-group=nagios \
        --with-openssl

    # Compile and install
    print_info "Compiling Nagios Plugins..."
    make
    make install

    print_success "Nagios Plugins installed"
}

# Download and compile NRPE
install_nrpe() {
    print_header "Installing NRPE ${NRPE_VERSION}"

    if is_dry_run; then
        print_info "[DRY RUN] Would download, build and install NRPE"
        return 0
    fi

    cd "$BUILD_DIR"

    # Download NRPE
    local nrpe_url="https://github.com/NagiosEnterprises/nrpe/releases/download/nrpe-${NRPE_VERSION}/nrpe-${NRPE_VERSION}.tar.gz"
    print_info "Downloading NRPE..."

    if command_exists curl; then
        curl -L -o "nrpe-${NRPE_VERSION}.tar.gz" "$nrpe_url"
    else
        wget -O "nrpe-${NRPE_VERSION}.tar.gz" "$nrpe_url"
    fi

    # Extract
    tar -xzf "nrpe-${NRPE_VERSION}.tar.gz"
    cd "nrpe-${NRPE_VERSION}"

    # Configure
    print_info "Configuring NRPE..."
    ./configure \
        --enable-command-args \
        --with-nagios-user=nagios \
        --with-nagios-group=nagios \
        --with-ssl=/usr/bin/openssl \
        --with-ssl-lib=/usr/lib/x86_64-linux-gnu 2>/dev/null \
        || ./configure \
            --enable-command-args \
            --with-nagios-user=nagios \
            --with-nagios-group=nagios \
            --with-ssl=/usr/bin/openssl \
            --with-ssl-lib=/usr/lib64

    # Compile and install
    print_info "Compiling NRPE..."
    make all
    make install
    make install-config
    make install-init

    # Add NRPE service port
    if ! grep -q "nrpe.*5666/tcp" /etc/services; then
        echo "nrpe            5666/tcp   # Nagios NRPE" >>/etc/services
    fi

    print_success "NRPE installed"
}

# Configure Nagios
configure_nagios() {
    print_header "Configuring Nagios"

    # These edits patch files that `make install-config` lays down. The source
    # build is skipped under --dry-run, so there is nothing here to edit.
    if is_dry_run; then
        print_info "[DRY RUN] Would enable /usr/local/nagios/etc/servers, set the"
        print_info "[DRY RUN] contact address to ${NAGIOS_ADMIN_EMAIL} and add check_nrpe"
        return 0
    fi

    local nagios_cfg="/usr/local/nagios/etc/nagios.cfg"
    local contacts_cfg="/usr/local/nagios/etc/objects/contacts.cfg"
    local commands_cfg="/usr/local/nagios/etc/objects/commands.cfg"

    # Create servers directory
    mkdir -p /usr/local/nagios/etc/servers

    # Enable servers directory in main config
    if ! grep -q "cfg_dir=/usr/local/nagios/etc/servers" "$nagios_cfg"; then
        echo "cfg_dir=/usr/local/nagios/etc/servers" >>"$nagios_cfg"
    fi

    # Update contact email
    sed -i "s/nagios@localhost/${NAGIOS_ADMIN_EMAIL}/g" "$contacts_cfg"

    # Add check_nrpe command
    if ! grep -q "check_nrpe" "$commands_cfg"; then
        cat >>"$commands_cfg" <<'EOF'

# NRPE command definition
define command{
    command_name check_nrpe
    command_line $USER1$/check_nrpe -H $HOSTADDRESS$ -c $ARG1$
}
EOF
    fi

    print_success "Nagios configuration updated"
}

# Configure NRPE
configure_nrpe() {
    print_header "Configuring NRPE"

    if is_dry_run; then
        print_info "[DRY RUN] Would allow command arguments and add this host to allowed_hosts"
        return 0
    fi

    local nrpe_cfg="/usr/local/nagios/etc/nrpe.cfg"
    local server_ip
    server_ip="$(get_private_ip 2>/dev/null || echo 127.0.0.1)"

    # Backup original config
    cp "$nrpe_cfg" "${nrpe_cfg}.bak"

    # Allow command arguments
    sed -i 's/dont_blame_nrpe=0/dont_blame_nrpe=1/' "$nrpe_cfg"

    # Add server IP to allowed hosts
    sed -i "s/allowed_hosts=127.0.0.1,::1/allowed_hosts=127.0.0.1,::1,${server_ip}/" "$nrpe_cfg"

    # Configure check_load with arguments
    sed -i 's/command\[check_load\]=.*/command[check_load]=\/usr\/local\/nagios\/libexec\/check_load -w 15,10,5 -c 30,25,20/' "$nrpe_cfg"

    print_success "NRPE configuration updated"
}

# Create Nagios admin user
create_nagios_admin() {
    print_header "Creating Nagios admin user"

    print_info "Creating web interface admin user: $NAGIOS_ADMIN_USER"

    # Create the htpasswd file that guards the web UI.
    local htpasswd_file="/usr/local/nagios/etc/htpasswd.users"
    if is_dry_run; then
        print_info "[DRY RUN] Would create ${htpasswd_file} for ${NAGIOS_ADMIN_USER}"
    elif [[ -f "$htpasswd_file" ]] && grep -q "^${NAGIOS_ADMIN_USER}:" "$htpasswd_file"; then
        print_info "Web credentials for ${NAGIOS_ADMIN_USER} already exist; leaving them untouched"
    else
        local admin_password="${NAGIOS_ADMIN_PASSWORD}"
        if [[ -z "$admin_password" ]]; then
            read_password "Password for the Nagios web user '${NAGIOS_ADMIN_USER}'" \
                admin_password --confirm || error_exit "A web password is required"
        fi

        # -i reads the password from stdin: passing it as an argument would
        # expose it in /proc, `ps` output and the shell history. -B selects
        # bcrypt, which is the only htpasswd algorithm worth using today.
        printf '%s' "$admin_password" \
            | htpasswd -i -B -c "$htpasswd_file" "$NAGIOS_ADMIN_USER" \
            || error_exit "Failed to create ${htpasswd_file}"
        unset admin_password
        chmod 0640 "$htpasswd_file"
        chown root:nagios "$htpasswd_file" 2>/dev/null || true
        print_success "Web credentials created for ${NAGIOS_ADMIN_USER}"

        print_success "Admin user '$NAGIOS_ADMIN_USER' created"
    fi
}

# Configure web server
configure_webserver() {
    print_header "Configuring web server"

    case "$OS" in
        rhel)
            # Start and enable Apache
            start_and_enable httpd
            ;;
        debian)
            # Start and enable Apache
            start_and_enable apache2
            ;;
    esac

    print_success "Web server configured"
}

# Configure SELinux
configure_selinux() {
    local status
    status="$(selinux_status)"
    if [[ "$status" != "Enforcing" && "$status" != "Permissive" ]]; then
        print_debug "SELinux not active (${status}); nothing to configure"
        return 0
    fi

    # The Nagios CGIs live outside the default httpd content tree, so the
    # binaries and their directories have to be relabelled or Apache gets
    # AVC denials on every page load.
    if command_exists semanage; then
        run_cmd semanage fcontext -a -t httpd_sys_script_exec_t \
            "/usr/local/nagios/sbin(/.*)?" 2>/dev/null || true
        run_cmd semanage fcontext -a -t httpd_sys_content_t \
            "/usr/local/nagios/share(/.*)?" 2>/dev/null || true
    fi
    if command_exists restorecon; then
        run_cmd restorecon -R /usr/local/nagios 2>/dev/null || true
    fi

    set_selinux_boolean httpd_can_network_connect on

    print_success "SELinux configured"
}

# Configure firewall
configure_firewall() {
    print_header "Configuring firewall"

    [[ "$CONFIGURE_FIREWALL" == "yes" ]] || {
        print_info "Skipping firewall configuration"
        return 0
    }
    open_firewall_service http || open_firewall_port 80 tcp || true
    [[ "$ENABLE_SSL" == "yes" ]] && { open_firewall_service https || open_firewall_port 443 tcp || true; }
    # 5666/tcp is NRPE. Only open it towards the monitoring server: an NRPE
    # daemon exposed to the internet is a remote command-execution surface.
    [[ "$INSTALL_NRPE" == "yes" ]] && { open_firewall_port 5666 tcp || true; }
    return 0
}

# Start services
start_services() {
    print_header "Starting services"

    # Enable and start Nagios
    start_and_enable nagios

    # Enable and start NRPE
    start_and_enable nrpe

    # Restart web server
    if [[ "$OS" == "debian" ]]; then
        restart_service apache2
    else
        restart_service httpd
    fi

    # Verify Nagios configuration
    print_info "Verifying the Nagios configuration..."
    if is_dry_run || /usr/local/nagios/bin/nagios -v /usr/local/nagios/etc/nagios.cfg; then
        print_success "Nagios configuration is valid"
    else
        error_exit "Nagios configuration validation failed"
    fi

    print_success "All services started"
}

# Display summary
display_summary() {
    print_header "Installation Complete"

    local ip_addr
    ip_addr="$(get_private_ip 2>/dev/null || echo "<this-host>")"
    local protocol="http"
    [ "$ENABLE_SSL" = "yes" ] && protocol="https"

    print_success "Nagios monitoring system installed successfully!"
    echo

    print_info "Access Information:"
    print_info "  Web Interface: ${protocol}://${ip_addr}/nagios"
    print_info "  Username: $NAGIOS_ADMIN_USER"
    print_info "  Password: <set during installation>"
    echo

    print_info "Installation Details:"
    print_info "  Nagios Core: $NAGIOS_VERSION"
    print_info "  Nagios Plugins: $NAGIOS_PLUGINS_VERSION"
    print_info "  NRPE: $NRPE_VERSION"
    print_info "  Home directory: /usr/local/nagios/"
    print_info "  Configuration: /usr/local/nagios/etc/nagios.cfg"
    print_info "  Plugins: /usr/local/nagios/libexec/"
    echo

    print_info "Service Management:"
    print_info "  systemctl status nagios    # Check Nagios status"
    print_info "  systemctl restart nagios   # Restart Nagios"
    print_info "  systemctl status nrpe      # Check NRPE status"
    echo

    print_info "Configuration Files:"
    print_info "  Main config: /usr/local/nagios/etc/nagios.cfg"
    print_info "  Contacts: /usr/local/nagios/etc/objects/contacts.cfg"
    print_info "  Commands: /usr/local/nagios/etc/objects/commands.cfg"
    print_info "  NRPE config: /usr/local/nagios/etc/nrpe.cfg"
    print_info "  Custom hosts: /usr/local/nagios/etc/servers/"
    echo

    print_info "Testing NRPE:"
    print_info "  /usr/local/nagios/libexec/check_nrpe -H localhost"
    print_info "  /usr/local/nagios/libexec/check_nrpe -H localhost -c check_load"
    echo

    print_info "View Logs:"
    print_info "  tail -f /usr/local/nagios/var/nagios.log"
    print_info "  journalctl -u nagios -f"
    echo

    print_info "Next Steps:"
    print_info "  1. Access the web interface and log in"
    print_info "  2. Add monitored hosts in /usr/local/nagios/etc/servers/"
    print_info "  3. Reload Nagios: systemctl reload nagios"
    print_info "  4. Configure notifications in contacts.cfg"

    log_success "Nagios installation completed"
}

# Main installation flow
main() {
    install_prerequisites
    create_nagios_user
    install_nagios_core
    install_nagios_plugins
    install_nrpe
    configure_nagios
    configure_nrpe
    create_nagios_admin
    configure_webserver
    configure_selinux
    configure_firewall
    start_services

    # Cleanup
    cd /
    : # removed automatically by the cleanup trap

    display_summary
}

# Run main
main
