#!/usr/bin/env bash
set -euo pipefail

#################################################
#                                               #
#   Squid caching proxy installer               #
#   forward / transparent / reverse modes       #
#                                               #
#################################################
# Author:     Abdelwaheb Abderrahmene SEBA
# Maintainer: Abdelwaheb Abderrahmene SEBA
# Email:      abdelwaheb.seba@gmail.com

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

SQUID_PORT="${SQUID_PORT:-3128}"
SQUID_MODE="${SQUID_MODE:-forward}"    # forward | transparent | reverse
ALLOWED_NETWORK="${ALLOWED_NETWORK:-}" # e.g. 10.0.0.0/8
BACKEND_HOST="${BACKEND_HOST:-127.0.0.1}"
BACKEND_PORT="${BACKEND_PORT:-80}"
ENABLE_CACHE="${ENABLE_CACHE:-yes}"
CACHE_SIZE="${CACHE_SIZE:-1024}" # MB
CONFIGURE_FIREWALL="${CONFIGURE_FIREWALL:-yes}"
SQUID_CONF_DIR="/etc/squid"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Install and configure Squid as a forward, transparent or reverse proxy.

Options:
  -p, --port PORT         Listen port (default: 3128)
  -m, --mode MODE         forward (default), transparent, or reverse
  -n, --network CIDR      Client network allowed to use the proxy, e.g. 10.0.0.0/8
      --backend HOST      Origin host for --mode reverse (default: 127.0.0.1)
      --backend-port PORT Origin port for --mode reverse (default: 80)
      --cache-size MB     On-disk cache size in MB (default: 1024)
      --no-cache          Run as a non-caching proxy
      --no-firewall       Leave the host firewall alone
      --dry-run           Print every change without applying it
  -h, --help              Show this help

Open proxies are abused within hours of being reachable from the internet.
Always pass --network with the smallest CIDR that covers your clients; the
generated ACL denies everything else.

Examples:
  sudo $(basename "$0") --network 10.0.0.0/8
  sudo $(basename "$0") --mode transparent --port 3129 --network 192.168.1.0/24
  sudo $(basename "$0") --mode reverse --backend 10.0.0.20 --backend-port 8080
EOF
}

while (($#)); do
    case "$1" in
        -p | --port)
            SQUID_PORT="${2:?}"
            shift 2
            ;;
        -m | --mode)
            SQUID_MODE="${2:?}"
            shift 2
            ;;
        -n | --network)
            ALLOWED_NETWORK="${2:?}"
            shift 2
            ;;
        --backend)
            BACKEND_HOST="${2:?}"
            shift 2
            ;;
        --backend-port)
            BACKEND_PORT="${2:?}"
            shift 2
            ;;
        --cache-size)
            CACHE_SIZE="${2:?}"
            shift 2
            ;;
        --no-cache)
            ENABLE_CACHE=no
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

validate_port "$SQUID_PORT" || exit 2
case "$SQUID_MODE" in
    forward | transparent | reverse) ;;
    *) error_exit "Invalid --mode '${SQUID_MODE}' (expected forward, transparent or reverse)" 2 ;;
esac
[[ -n "$ALLOWED_NETWORK" ]] && { validate_cidr "$ALLOWED_NETWORK" || exit 2; }
[[ "$SQUID_MODE" == "reverse" ]] && { validate_port "$BACKEND_PORT" || exit 2; }
[[ "$CACHE_SIZE" =~ ^[0-9]+$ ]] || error_exit "Invalid --cache-size: ${CACHE_SIZE}" 2

print_header "Squid Proxy Installer"
print_info "Platform : $(detect_os_pretty) [$(detect_arch)]"
print_info "Mode     : ${SQUID_MODE}"
print_info "Port     : ${SQUID_PORT}"
print_info "Cache    : ${ENABLE_CACHE}$([[ $ENABLE_CACHE == yes ]] && echo " (${CACHE_SIZE} MB)")"
if [[ -n "$ALLOWED_NETWORK" ]]; then
    print_info "Clients  : ${ALLOWED_NETWORK}"
else
    print_warning "No --network given: the ACL will fall back to RFC 1918 ranges only."
fi
if is_dry_run; then
    print_warning "DRY RUN: no changes will be applied"
    # Render the generated squid.conf into a scratch directory so the run can
    # be inspected without writing under /etc.
    SQUID_CONF_DIR="$(make_temp_dir)"
    print_info "Configuration will be rendered to ${SQUID_CONF_DIR} for inspection"
fi

# Install Squid
install_squid() {
    print_header "Installing Squid"

    case "$OS" in
        rhel)
            # squid is in AppStream on RHEL 9/10; EPEL is only a fallback for
            # rebuilds that ship a trimmed AppStream.
            pkg_install squid || { enable_epel && pkg_install squid; } \
                || error_exit "Squid is not available in the configured repositories"
            ;;
        debian)
            pkg_refresh
            pkg_install squid
            ;;
        suse) pkg_install squid ;;
        arch) pkg_install squid ;;
        *) error_exit "No Squid package path for $(detect_os_id)" ;;
    esac

    is_dry_run || print_info "Installed: $(squid -v 2>/dev/null | head -1)"
    print_success "Squid installed"
}

# Backup original configuration
backup_configuration() {
    print_header "Backing up Squid configuration"

    local config_file="${SQUID_CONF_DIR}/squid.conf"

    if [ -f "$config_file" ]; then
        cp "$config_file" "${config_file}.bak-$(date +%Y%m%d-%H%M%S)"
        print_success "Configuration backed up"
    fi
}

# Configure Squid
configure_squid() {
    print_header "Configuring Squid"

    local config_file="${SQUID_CONF_DIR}/squid.conf"

    # Create configuration based on mode
    case "$SQUID_MODE" in
        forward)
            configure_forward_proxy
            ;;
        transparent)
            configure_transparent_proxy
            ;;
        reverse)
            configure_reverse_proxy
            ;;
        *)
            error_exit "Invalid proxy mode: $SQUID_MODE (must be: forward, transparent, or reverse)"
            ;;
    esac

    # Create blocked sites file
    run_cmd install -d -m 0755 "${SQUID_CONF_DIR}"
    run_cmd touch "${SQUID_CONF_DIR}/blocked_sites"
    print_info "Created ${SQUID_CONF_DIR}/blocked_sites for site blocking"

    print_success "Squid configured"
}

# Configure forward proxy
configure_forward_proxy() {
    print_info "Configuring forward proxy..."

    local config_file="${SQUID_CONF_DIR}/squid.conf"

    cat >"$config_file" <<EOF
# Squid Forward Proxy Configuration
# Generated by install_squid.sh

# Network options
http_port $SQUID_PORT

# Access control
acl SSL_ports port 443
acl Safe_ports port 80          # http
acl Safe_ports port 21          # ftp
acl Safe_ports port 443         # https
acl Safe_ports port 70          # gopher
acl Safe_ports port 210         # wais
acl Safe_ports port 1025-65535  # unregistered ports
acl Safe_ports port 280         # http-mgmt
acl Safe_ports port 488         # gss-http
acl Safe_ports port 591         # filemaker
acl Safe_ports port 777         # multiling http

acl CONNECT method CONNECT

# Blocked sites
acl blocked_sites dstdomain "${SQUID_CONF_DIR}/blocked_sites"
http_access deny blocked_sites

# Deny requests to certain unsafe ports
http_access deny !Safe_ports

# Deny CONNECT to other than secure SSL ports
http_access deny CONNECT !SSL_ports

# Only allow cachemgr access from localhost
http_access allow localhost manager
http_access deny manager

EOF

    # Add network ACL if specified
    if [ -n "$ALLOWED_NETWORK" ]; then
        cat >>"$config_file" <<EOF
# Allow access from specific network
acl localnet src $ALLOWED_NETWORK
http_access allow localnet

EOF
        print_info "Allowed network: $ALLOWED_NETWORK"
    else
        cat >>"$config_file" <<EOF
# Allow access from local network (adjust as needed)
acl localnet src 10.0.0.0/8     # RFC1918 possible internal network
acl localnet src 172.16.0.0/12  # RFC1918 possible internal network
acl localnet src 192.168.0.0/16 # RFC1918 possible internal network
http_access allow localnet

EOF
        print_warning "No specific network configured. Allowing RFC1918 private networks."
        print_warning "Edit ${SQUID_CONF_DIR}/squid.conf to restrict access to your network."
    fi

    cat >>"$config_file" <<EOF
# Allow localhost
http_access allow localhost

# Deny all other access
http_access deny all

EOF

    # Add caching configuration
    if [ "$ENABLE_CACHE" = "yes" ]; then
        cat >>"$config_file" <<EOF
# Caching configuration
cache_dir ufs /var/spool/squid $CACHE_SIZE 16 256
cache_mem 256 MB
maximum_object_size 4096 KB
minimum_object_size 0 KB

EOF
    else
        cat >>"$config_file" <<EOF
# Caching disabled
cache deny all

EOF
    fi

    cat >>"$config_file" <<EOF
# Leave coredumps in the first cache dir
coredump_dir /var/spool/squid

# Add any of your own refresh_pattern entries above these.
refresh_pattern ^ftp:           1440    20%     10080
refresh_pattern ^gopher:        1440    0%      1440
refresh_pattern -i (/cgi-bin/|\?) 0     0%      0
refresh_pattern .               0       20%     4320

# Logging
access_log daemon:/var/log/squid/access.log squid
cache_log /var/log/squid/cache.log

# Hostname
visible_hostname $(get_fqdn)
EOF
}

# Configure transparent proxy
configure_transparent_proxy() {
    print_info "Configuring transparent proxy..."

    local config_file="${SQUID_CONF_DIR}/squid.conf"

    cat >"$config_file" <<EOF
# Squid Transparent Proxy Configuration
# Generated by install_squid.sh

# Network options (transparent mode)
http_port $SQUID_PORT transparent

# Access control
acl SSL_ports port 443
acl Safe_ports port 80
acl Safe_ports port 443
acl Safe_ports port 1025-65535

acl CONNECT method CONNECT

# Blocked sites
acl blocked_sites dstdomain "${SQUID_CONF_DIR}/blocked_sites"
http_access deny blocked_sites

http_access deny !Safe_ports
http_access deny CONNECT !SSL_ports

http_access allow localhost manager
http_access deny manager

# Allow all (transparent mode)
http_access allow all

EOF

    # Add caching configuration
    if [ "$ENABLE_CACHE" = "yes" ]; then
        cat >>"$config_file" <<EOF
# Caching configuration
cache_dir ufs /var/spool/squid $CACHE_SIZE 16 256
cache_mem 256 MB

EOF
    else
        cat >>"$config_file" <<EOF
# Caching disabled
cache deny all

EOF
    fi

    cat >>"$config_file" <<EOF
coredump_dir /var/spool/squid

refresh_pattern ^ftp:           1440    20%     10080
refresh_pattern ^gopher:        1440    0%      1440
refresh_pattern -i (/cgi-bin/|\?) 0     0%      0
refresh_pattern .               0       20%     4320

access_log daemon:/var/log/squid/access.log squid
cache_log /var/log/squid/cache.log

visible_hostname $(get_fqdn)
EOF

    print_warning "Transparent mode needs a NAT redirect. Every current distribution"
    print_warning "uses nftables as the packet-filter backend; the iptables binaries are"
    print_warning "thin nft-compatibility shims where they exist at all. Use:"
    print_warning "  nft add table ip nat"
    print_warning "  nft 'add chain ip nat prerouting { type nat hook prerouting priority -100 ; }'"
    print_warning "  nft add rule ip nat prerouting iifname \"\$IFACE\" tcp dport 80 redirect to :${SQUID_PORT}"
}

# Configure reverse proxy
configure_reverse_proxy() {
    print_info "Configuring reverse proxy (basic)..."

    local config_file="${SQUID_CONF_DIR}/squid.conf"
    local backend_host="${BACKEND_HOST:-127.0.0.1}"
    local backend_port="${BACKEND_PORT:-80}"

    cat >"$config_file" <<EOF
# Squid Reverse Proxy Configuration
# Generated by install_squid.sh

# Network options (reverse proxy mode)
http_port $SQUID_PORT accel defaultsite=${backend_host}

# Access control
acl SSL_ports port 443
acl CONNECT method CONNECT

http_access allow all

# Backend configuration
cache_peer $backend_host parent $backend_port 0 no-query originserver

# Don't cache
cache deny all

# Logging
access_log daemon:/var/log/squid/access.log squid
cache_log /var/log/squid/cache.log

visible_hostname $(get_fqdn)
EOF

    print_info "Backend: ${backend_host}:${backend_port}"
    print_warning "Reverse proxy configuration is basic. Customize for your environment."
}

# Initialize cache directories
initialize_cache() {
    if [ "$ENABLE_CACHE" != "yes" ]; then
        return 0
    fi

    print_header "Initializing cache directories"

    # Create cache directories
    is_dry_run || run_cmd squid -z

    print_success "Cache directories initialized"
}

# Configure firewall
configure_firewall() {
    [[ "$CONFIGURE_FIREWALL" == "yes" ]] || {
        print_info "Skipping firewall configuration"
        return 0
    }
    print_header "Configuring the firewall"
    open_firewall_port "$SQUID_PORT" tcp || print_warning "Could not open ${SQUID_PORT}/tcp"
}

# Start Squid service
start_squid() {
    print_header "Starting Squid service"

    # Parse the config before restarting: a syntax error here is far cheaper
    # to see now than as a failed unit after the proxy has already stopped.
    if is_dry_run; then
        print_info "[DRY RUN] Would run: squid -k parse"
    elif squid -k parse; then
        print_success "Configuration test passed"
    else
        error_exit "squid -k parse failed; the service was not started"
    fi

    # Enable and start service
    start_and_enable squid

    # Verify service is running
    sleep 2
    if is_dry_run || service_is_active squid; then
        print_success "Squid service started successfully"
    else
        error_exit "Squid service failed to start"
    fi
}

# Display summary
display_summary() {
    print_header "Installation Complete"

    local ip_addr
    ip_addr="$(get_private_ip 2>/dev/null || echo "<this-host>")"

    print_success "Squid proxy server installed successfully!"
    echo

    print_info "Configuration:"
    print_info "  Proxy mode: $SQUID_MODE"
    print_info "  Proxy port: $SQUID_PORT"
    print_info "  Proxy address: ${ip_addr}:${SQUID_PORT}"
    [ -n "$ALLOWED_NETWORK" ] && print_info "  Allowed network: $ALLOWED_NETWORK"
    [ "$ENABLE_CACHE" = "yes" ] && print_info "  Cache size: ${CACHE_SIZE}MB"
    echo

    print_info "Configuration Files:"
    print_info "  Main config: ${SQUID_CONF_DIR}/squid.conf"
    print_info "  Blocked sites: ${SQUID_CONF_DIR}/blocked_sites"
    print_info "  Access log: /var/log/squid/access.log"
    print_info "  Cache log: /var/log/squid/cache.log"
    echo

    print_info "Service Management:"
    print_info "  systemctl status squid    # Check service status"
    print_info "  systemctl restart squid   # Restart service"
    print_info "  systemctl stop squid      # Stop service"
    echo

    print_info "Configuration Test:"
    print_info "  squid -k parse            # Test configuration"
    print_info "  squid -k reconfigure      # Reload configuration"
    echo

    print_info "View Logs:"
    print_info "  tail -f /var/log/squid/access.log"
    print_info "  tail -f /var/log/squid/cache.log"
    echo

    print_info "Block Websites:"
    print_info "  echo '.example.com' >> ${SQUID_CONF_DIR}/blocked_sites"
    print_info "  systemctl reload squid"
    echo

    case "$SQUID_MODE" in
        forward)
            print_info "Client Configuration (Forward Proxy):"
            print_info "  HTTP Proxy: ${ip_addr}:${SQUID_PORT}"
            print_info "  Set this in browser or system proxy settings"
            ;;
        transparent)
            print_info "Transparent proxy: add the NAT redirect with nftables:"
            print_info "  nft add table ip nat"
            print_info "  nft 'add chain ip nat prerouting { type nat hook prerouting priority -100 ; }'"
            print_info "  nft add rule ip nat prerouting iifname \"$(get_primary_interface 2>/dev/null || echo eth0)\" \\"
            print_info "      tcp dport 80 redirect to :${SQUID_PORT}"
            print_info "  nft list ruleset > /etc/nftables.conf   # persist"
            print_info ""
            print_info "Transparent interception cannot see inside TLS, so port 443 traffic"
            print_info "passes through unfiltered unless you deploy a CA and enable ssl-bump,"
            print_info "which every client must then be configured to trust."
            ;;
        reverse)
            print_info "Reverse Proxy:"
            print_info "  Squid forwards requests to backend server"
            print_info "  Clients connect to: ${ip_addr}:${SQUID_PORT}"
            ;;
    esac

    log_success "Squid installation completed"
}

# Main installation flow
main() {
    install_squid
    backup_configuration
    configure_squid
    initialize_cache
    configure_firewall
    start_squid
    display_summary
}

# Run main
main
