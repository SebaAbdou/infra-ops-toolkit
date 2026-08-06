#!/usr/bin/env bash
set -euo pipefail

#################################################
#                                               #
#   Nginx web server installer                  #
#   static / reverse proxy / Flask vhosts       #
#                                               #
#################################################
# Author:     Abdelwaheb Abderrahmene SEBA
# Maintainer: Abdelwaheb Abderrahmene SEBA
# Email:      abdelwaheb.seba@gmail.com

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

DOMAIN="${DOMAIN:-}"
NGINX_SOURCE="${NGINX_SOURCE:-distro}" # distro | upstream (nginx.org)
ENABLE_SSL="${ENABLE_SSL:-no}"
SSL_EMAIL="${SSL_EMAIL:-}"
APP_TYPE="${APP_TYPE:-static}" # static | proxy | flask
BACKEND_PORT="${BACKEND_PORT:-8080}"
ENABLE_HTTP3="${ENABLE_HTTP3:-no}"
CONFIGURE_FIREWALL="${CONFIGURE_FIREWALL:-yes}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS] <domain.tld>

Install Nginx and provision a hardened virtual host for a static site, a
reverse proxy, or a Flask/Gunicorn application.

Options:
  -t, --type TYPE       static (default), proxy, or flask
  -b, --backend PORT    Backend port for --type proxy (default: 8080)
  -s, --source SOURCE   distro (default) or upstream (nginx.org packages)
      --ssl             Obtain a Let's Encrypt certificate with certbot
      --email ADDRESS   Registration address for Let's Encrypt
      --http3           Enable HTTP/3 (QUIC): needs Nginx 1.25+ with the module
      --no-firewall     Leave the host firewall alone
      --dry-run         Print every change without applying it
  -h, --help            Show this help

Sources:
  distro    The vendor's package: patched by the distribution's security team
            and tied to its support lifecycle. The right default.
  upstream  nginx.org stable packages: newer, but you own the CVE tracking.

Examples:
  sudo $(basename "$0") example.com
  sudo $(basename "$0") --type proxy --backend 3000 api.example.com
  sudo $(basename "$0") --type flask --ssl --email ops@example.com app.example.com
EOF
}

POSITIONAL=()
while (($#)); do
    case "$1" in
        -t | --type)
            APP_TYPE="${2:?}"
            shift 2
            ;;
        -b | --backend)
            BACKEND_PORT="${2:?}"
            shift 2
            ;;
        -s | --source)
            NGINX_SOURCE="${2:?}"
            shift 2
            ;;
        --ssl)
            ENABLE_SSL=yes
            shift
            ;;
        --email)
            SSL_EMAIL="${2:?}"
            shift 2
            ;;
        --http3)
            ENABLE_HTTP3=yes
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
((${#POSITIONAL[@]})) && DOMAIN="${POSITIONAL[0]}"

init_script --root --check-os

OS="$(detect_os)"
OS_ID="$(detect_os_id)"
OS_MAJOR="$(detect_os_major)"

print_header "Nginx Web Server Installer"
print_info "Platform : $(detect_os_pretty) [$(detect_arch)]"
is_dry_run && print_warning "DRY RUN: no changes will be applied"

# Validate inputs before anything touches the system
validate_inputs() {
    [[ -n "$DOMAIN" ]] || {
        print_error "A domain name is required"
        usage >&2
        exit 2
    }
    validate_domain "$DOMAIN" || exit 2

    case "$APP_TYPE" in
        static | proxy | flask) ;;
        *) error_exit "Invalid --type '${APP_TYPE}' (expected static, proxy or flask)" 2 ;;
    esac
    case "$NGINX_SOURCE" in
        distro | upstream) ;;
        *) error_exit "Invalid --source '${NGINX_SOURCE}' (expected distro or upstream)" 2 ;;
    esac
    [[ "$APP_TYPE" == "proxy" ]] && { validate_port "$BACKEND_PORT" || exit 2; }
    [[ -n "$SSL_EMAIL" ]] && { validate_email "$SSL_EMAIL" || exit 2; }

    # The site account name is derived from the domain, so it must be a valid
    # POSIX user name: reject anything that could collide with a system user.
    USERNAME="${DOMAIN%%.*}"
    USERNAME="${USERNAME//[^a-zA-Z0-9_-]/}"
    [[ -n "$USERNAME" ]] || error_exit "Could not derive a site user name from ${DOMAIN}" 2
    if [[ "$USERNAME" =~ ^(root|bin|daemon|nginx|www-data|nobody)$ ]]; then
        error_exit "Refusing to reuse the system account '${USERNAME}'" 2
    fi

    print_info "Domain     : ${DOMAIN}"
    print_info "Site user  : ${USERNAME}"
    print_info "Type       : ${APP_TYPE}$([[ $APP_TYPE == proxy ]] && echo " -> 127.0.0.1:${BACKEND_PORT}")"
    print_info "Package src: ${NGINX_SOURCE}"
    print_info "TLS        : ${ENABLE_SSL}"
    echo
}

# Install Nginx
install_nginx() {
    print_header "Installing Nginx"

    if command_exists nginx; then
        print_info "Nginx is already installed: $(nginx -v 2>&1 | awk -F/ '{print $2}')"
        confirm "Continue and (re)configure the virtual host?" "yes" || exit 0
    fi

    if [[ "$NGINX_SOURCE" == "upstream" ]]; then
        install_nginx_upstream
    else
        install_nginx_distro
    fi

    start_and_enable nginx
    print_success "Nginx installed"
}

install_nginx_distro() {
    case "$OS" in
        rhel)
            # nginx lives in AppStream on RHEL 9/10 and in the main repo on
            # Fedora: no third-party repository is needed for either.
            pkg_install nginx
            ;;
        debian)
            pkg_refresh
            pkg_install nginx
            ;;
        suse) pkg_install nginx ;;
        arch) pkg_install nginx ;;
        *) error_exit "No Nginx package path for ${OS_ID}" ;;
    esac
}

# nginx.org publishes per-distribution repositories keyed by the *major*
# release and the codename; both moved with RHEL 10 / Debian 13 / Ubuntu 26.04.
install_nginx_upstream() {
    case "$OS" in
        rhel)
            local distro_path="rhel"
            [[ "$OS_ID" == "fedora" ]] && error_exit "nginx.org does not publish Fedora packages; use --source distro"
            add_yum_repo "nginx-stable" \
                "nginx stable repo" \
                "https://nginx.org/packages/${distro_path}/${OS_MAJOR}/\$basearch/" \
                "https://nginx.org/keys/nginx_signing.key" \
                "module_hotfixes=true"
            pkg_install nginx
            ;;
        debian)
            local codename
            codename="$(detect_os_codename)"
            [[ "$codename" == "unknown" ]] && error_exit "Could not determine the release codename"
            pkg_refresh
            pkg_install curl gnupg ca-certificates
            add_apt_repo "nginx" \
                "https://nginx.org/keys/nginx_signing.key" \
                "https://nginx.org/packages/${OS_ID}" \
                "$codename" \
                "nginx" \
                "$(detect_arch)"
            # Upstream packages must outrank the distribution's own nginx.
            write_file /etc/apt/preferences.d/99nginx 0644 <<'EOF'
Package: *
Pin: origin nginx.org
Pin-Priority: 900
EOF
            pkg_refresh
            pkg_install nginx
            ;;
        *)
            error_exit "nginx.org packages are not available for ${OS_ID}; use --source distro"
            ;;
    esac
}

# Configure firewall
configure_firewall() {
    [[ "$CONFIGURE_FIREWALL" == "yes" ]] || {
        print_info "Skipping firewall configuration"
        return 0
    }
    print_header "Configuring the firewall"
    open_firewall_service http || open_firewall_port 80 tcp || print_warning "Could not open port 80"
    open_firewall_service https || open_firewall_port 443 tcp || print_warning "Could not open port 443"
}

# Create the unprivileged account that owns this site's content
create_site_user() {
    print_header "Provisioning the site account: ${USERNAME}"

    local user_home="/home/${USERNAME}"

    if id "$USERNAME" >/dev/null 2>&1; then
        print_info "Account ${USERNAME} already exists; reusing it"
    else
        # No login shell: this account exists to own files, never to be used
        # for interactive access.
        run_cmd useradd --create-home --shell /usr/sbin/nologin --comment "site: ${DOMAIN}" "$USERNAME" 2>/dev/null \
            || run_cmd useradd --create-home --shell /sbin/nologin --comment "site: ${DOMAIN}" "$USERNAME" \
            || error_exit "Could not create the ${USERNAME} account"
        print_success "Account ${USERNAME} created"
    fi

    run_cmd install -d -m 0755 "$user_home"
    run_cmd install -d -m 0755 -o "$USERNAME" -g "$USERNAME" \
        "${user_home}/public_html" "${user_home}/logs" "${user_home}/backup"

    # Nginx runs as its own user and must be able to traverse into the home
    # directory; 0711 grants traversal without exposing a directory listing.
    run_cmd chmod 0711 "$user_home"

    write_file "${user_home}/public_html/index.html" 0644 <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>${DOMAIN}</title>
  <style>
    :root { color-scheme: light dark; }
    body { font-family: system-ui, -apple-system, "Segoe UI", sans-serif;
           margin: 0; display: grid; place-items: center; min-height: 100vh;
           background: Canvas; color: CanvasText; }
    main { max-width: 42rem; padding: 2.5rem; border-radius: 12px;
           border: 1px solid color-mix(in srgb, CanvasText 15%, transparent); }
    h1 { color: #009639; margin-top: 0; }
    dl { display: grid; grid-template-columns: max-content 1fr; gap: .4rem 1rem; }
    dt { font-weight: 600; opacity: .7; }
    code { font-family: ui-monospace, SFMono-Regular, monospace; }
  </style>
</head>
<body>
  <main>
    <h1>${DOMAIN} is live</h1>
    <p>Nginx is installed and serving this virtual host.</p>
    <dl>
      <dt>Document root</dt><dd><code>${user_home}/public_html</code></dd>
      <dt>Logs</dt><dd><code>${user_home}/logs</code></dd>
      <dt>Vhost</dt><dd><code>/etc/nginx/sites-available/${DOMAIN}.conf</code></dd>
      <dt>Provisioned by</dt><dd>infra-ops-toolkit ${IOT_VERSION}</dd>
    </dl>
  </main>
</body>
</html>
EOF

    run_cmd chown -R "${USERNAME}:${USERNAME}" "${user_home}/public_html" "${user_home}/logs" 2>/dev/null || true
    print_success "Site directories ready under ${user_home}"
}

# Configure Nginx virtual host
configure_vhost() {
    print_header "Configuring the virtual host"

    # Debian lays out sites-available/sites-enabled; RHEL only has conf.d.
    # Create the Debian layout everywhere and make sure nginx.conf includes it,
    # so a vhost written by this script behaves identically on both families.
    run_cmd install -d -m 0755 /etc/nginx/sites-available /etc/nginx/sites-enabled

    if [[ ! -f /etc/nginx/nginx.conf ]]; then
        is_dry_run || error_exit "/etc/nginx/nginx.conf is missing; the package install did not complete"
        print_info "[DRY RUN] Would add the sites-enabled include to nginx.conf"
    elif ! grep -qE '^[[:space:]]*include[[:space:]]+/etc/nginx/sites-enabled/' /etc/nginx/nginx.conf; then
        print_info "Adding the sites-enabled include to nginx.conf"
        backup_file /etc/nginx/nginx.conf >/dev/null
        # Insert inside the http block, immediately after its opening brace.
        run_cmd sed -i '0,/^\s*http\s*{/s//&\n    include \/etc\/nginx\/sites-enabled\/*.conf;/' \
            /etc/nginx/nginx.conf
    fi

    local vhost_file="/etc/nginx/sites-available/${DOMAIN}.conf"
    case "$APP_TYPE" in
        static) create_static_vhost "$vhost_file" ;;
        proxy) create_proxy_vhost "$vhost_file" ;;
        flask) create_flask_vhost "$vhost_file" ;;
    esac

    run_cmd ln -sf "$vhost_file" "/etc/nginx/sites-enabled/${DOMAIN}.conf"

    # Debian's stock default vhost also answers on port 80 and would win the
    # server_name lottery for unmatched requests.
    if [[ -L /etc/nginx/sites-enabled/default ]]; then
        print_info "Disabling the distribution default site"
        run_cmd rm -f /etc/nginx/sites-enabled/default
    fi

    if is_dry_run; then
        print_info "[DRY RUN] Would run: nginx -t && systemctl reload nginx"
        return 0
    fi

    if nginx -t; then
        print_success "Configuration test passed"
        restart_service nginx || run_cmd systemctl reload nginx
    else
        error_exit "nginx -t failed; the virtual host was not activated"
    fi

    print_success "Virtual host active: ${DOMAIN}"
}

# Create static site vhost
create_static_vhost() {
    local vhost_file="$1"
    local user_home="/home/$USERNAME"

    write_file "$vhost_file" 0644 <<EOF
server {
    listen 80;
    listen [::]:80;

    server_name $DOMAIN www.$DOMAIN;
    root $user_home/public_html;
    index index.html index.htm;

    access_log $user_home/logs/access.log;
    error_log $user_home/logs/error.log;

    location / {
        try_files \$uri \$uri/ =404;
    }

    # Security headers. X-XSS-Protection is deliberately absent: the legacy
    # auditor it enabled was removed from every current browser and its
    # filtering mode introduced XSS vulnerabilities of its own.
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Permissions-Policy "geolocation=(), microphone=(), camera=()" always;
    add_header Cross-Origin-Opener-Policy "same-origin" always;

    # Deny access to hidden files
    location ~ /\. {
        deny all;
    }
}
EOF

    print_info "Created static site configuration"
}

# Create reverse proxy vhost
create_proxy_vhost() {
    local vhost_file="$1"
    local user_home="/home/$USERNAME"
    local backend_port="${BACKEND_PORT:-8080}"

    write_file "$vhost_file" 0644 <<EOF
server {
    listen 80;
    listen [::]:80;

    server_name $DOMAIN www.$DOMAIN;

    access_log $user_home/logs/access.log;
    error_log $user_home/logs/error.log;

    location / {
        proxy_pass http://127.0.0.1:$backend_port;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        # Timeouts
        proxy_connect_timeout 60s;
        proxy_send_timeout 60s;
        proxy_read_timeout 60s;
    }

    # Security headers. X-XSS-Protection is deliberately absent: the legacy
    # auditor it enabled was removed from every current browser and its
    # filtering mode introduced XSS vulnerabilities of its own.
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Permissions-Policy "geolocation=(), microphone=(), camera=()" always;
    add_header Cross-Origin-Opener-Policy "same-origin" always;
}
EOF

    print_info "Created reverse proxy configuration (backend: 127.0.0.1:$backend_port)"
}

# Create Flask/Gunicorn vhost
create_flask_vhost() {
    local vhost_file="$1"
    local user_home="/home/$USERNAME"

    write_file "$vhost_file" 0644 <<EOF
server {
    listen 80;
    listen [::]:80;

    server_name $DOMAIN www.$DOMAIN;

    access_log $user_home/logs/access.log;
    error_log $user_home/logs/error.log;

    location / {
        proxy_pass http://unix:$user_home/public_html/${USERNAME}.sock;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        # Timeouts for Flask apps
        proxy_connect_timeout 60s;
        proxy_send_timeout 60s;
        proxy_read_timeout 60s;
    }

    # Static files (if any)
    location /static {
        alias $user_home/public_html/static;
        expires 30d;
        add_header Cache-Control "public, immutable";
    }

    # Security headers. X-XSS-Protection is deliberately absent: the legacy
    # auditor it enabled was removed from every current browser and its
    # filtering mode introduced XSS vulnerabilities of its own.
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Permissions-Policy "geolocation=(), microphone=(), camera=()" always;
    add_header Cross-Origin-Opener-Policy "same-origin" always;
}
EOF

    print_info "Created Flask/Gunicorn configuration"
}

# Obtain and install a Let's Encrypt certificate
setup_ssl() {
    [[ "$ENABLE_SSL" == "yes" ]] || return 0

    print_header "Requesting a Let's Encrypt certificate"

    if ! command_exists certbot; then
        print_info "Installing certbot"
        case "$OS" in
            rhel)
                enable_epel || true
                pkg_install certbot python3-certbot-nginx \
                    || error_exit "certbot is unavailable; enable EPEL or install it manually"
                ;;
            debian)
                pkg_install certbot python3-certbot-nginx \
                    || error_exit "certbot is unavailable in the archive"
                ;;
            *) error_exit "No certbot package path for ${OS_ID}" ;;
        esac
    fi

    print_warning "The A/AAAA records for ${DOMAIN} must already resolve to this host,"
    print_warning "and ports 80/443 must be reachable from the internet, or the"
    print_warning "HTTP-01 challenge will fail."

    local -a certbot_args=(--nginx -d "$DOMAIN" -d "www.${DOMAIN}" --non-interactive --agree-tos --redirect)
    if [[ -n "$SSL_EMAIL" ]]; then
        certbot_args+=(--email "$SSL_EMAIL")
    else
        # Without an address Let's Encrypt cannot warn you about an expiring
        # certificate, so this is opt-in rather than the default.
        print_warning "No --email given: registering without expiry notifications"
        certbot_args+=(--register-unsafely-without-email)
    fi

    confirm "Request a certificate for ${DOMAIN} now?" "yes" || {
        print_info "Skipping certificate issuance; run 'certbot --nginx -d ${DOMAIN}' later"
        return 0
    }

    if run_cmd certbot "${certbot_args[@]}"; then
        print_success "Certificate issued and Nginx reconfigured for TLS"
        # Modern certbot packages ship a systemd timer; only fall back to cron
        # when the timer is genuinely absent.
        if has_systemd && systemctl list-unit-files 2>/dev/null | grep -q '^certbot.*\.timer'; then
            run_cmd systemctl enable --now certbot-renew.timer 2>/dev/null \
                || run_cmd systemctl enable --now certbot.timer 2>/dev/null || true
            print_success "Automatic renewal enabled via systemd timer"
        else
            print_warning "No certbot timer found; add a cron entry: 0 0,12 * * * certbot renew --quiet"
        fi
        if run_cmd certbot renew --dry-run 2>/dev/null; then
            print_success "Renewal dry-run passed"
        else
            print_warning "Renewal dry-run failed; check 'certbot renew --dry-run' manually"
        fi
    else
        print_warning "Certificate issuance failed; the site remains on plain HTTP"
    fi
}

# Configure SELinux booleans required by this vhost type
configure_selinux() {
    local status
    status="$(selinux_status)"
    [[ "$status" == "Enforcing" || "$status" == "Permissive" ]] || {
        print_debug "SELinux not active (${status}); nothing to configure"
        return 0
    }

    print_header "Configuring SELinux for Nginx"

    # Serving content out of /home requires this boolean; without it nginx
    # gets EACCES on every request and the error is easy to misread as a
    # filesystem permission problem.
    set_selinux_boolean httpd_read_user_content on
    set_selinux_boolean httpd_enable_homedirs on

    if [[ "$APP_TYPE" == "flask" || "$APP_TYPE" == "proxy" ]]; then
        # Proxying to a backend socket or port is a network operation as far
        # as the policy is concerned.
        set_selinux_boolean httpd_can_network_connect on
        set_selinux_boolean httpd_can_network_relay on
    fi

    if command_exists restorecon; then
        run_cmd restorecon -R "/home/${USERNAME}" 2>/dev/null || true
    fi

    print_success "SELinux booleans applied"
}

# Display post-installation information
display_summary() {
    print_header "Installation Complete"

    local ip_addr
    ip_addr="$(get_private_ip 2>/dev/null || echo "<this-host>")"

    print_success "Nginx installed and configured successfully!"
    echo
    print_info "Site Information:"
    print_info "  Domain: $DOMAIN"
    print_info "  Username: $USERNAME"
    print_info "  Document Root: /home/$USERNAME/public_html/"
    print_info "  Logs: /home/$USERNAME/logs/"
    print_info "  Configuration: /etc/nginx/sites-available/${DOMAIN}.conf"
    echo

    if [[ "$ENABLE_SSL" == "yes" ]]; then
        print_info "SSL: Enabled (Let's Encrypt)"
        print_info "Test URL: https://$DOMAIN"
    else
        print_info "SSL: Not enabled"
        print_info "Test URL: http://$DOMAIN"
    fi

    echo
    print_info "Add to your local hosts file for testing:"
    print_info "  $ip_addr  $DOMAIN www.$DOMAIN"
    echo

    case "$APP_TYPE" in
        flask)
            print_info "Flask Application Setup:"
            print_info "  1. Deploy your Flask app to /home/$USERNAME/public_html/"
            print_info "  2. Create a systemd service for Gunicorn"
            print_info "  3. Start your application service"
            ;;
        proxy)
            print_info "Reverse Proxy Setup:"
            print_info "  Backend: 127.0.0.1:${BACKEND_PORT:-8080}"
            print_info "  Ensure your backend application is running"
            ;;
        static)
            print_info "Static Site:"
            print_info "  Upload your files to /home/$USERNAME/public_html/"
            ;;
    esac

    echo
    print_info "Useful commands:"
    print_info "  nginx -t              # Test configuration"
    print_info "  systemctl reload nginx # Reload configuration"
    print_info "  systemctl status nginx # Check service status"

    log_success "Nginx installation completed for $DOMAIN"
}

# Main installation flow
main() {
    validate_inputs
    install_nginx
    configure_firewall
    create_site_user
    configure_vhost
    configure_selinux
    setup_ssl
    display_summary
}

# Run main
main
