#!/usr/bin/env bash
set -euo pipefail

#################################################
#                                               #
#   Flask + Gunicorn + Nginx application stack  #
#   PEP 668 safe: everything lives in a venv    #
#                                               #
#################################################
# Author:     Abdelwaheb Abderrahmene SEBA
# Maintainer: Abdelwaheb Abderrahmene SEBA
# Email:      abdelwaheb.seba@gmail.com

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

DOMAIN="${DOMAIN:-}"
PYTHON_BIN="${PYTHON_BIN:-python3}"
FLASK_APP_REPO="${FLASK_APP_REPO:-}"
GUNICORN_WORKERS="${GUNICORN_WORKERS:-auto}"
ENABLE_SSL="${ENABLE_SSL:-no}"
INSTALL_NGINX="${INSTALL_NGINX:-yes}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS] <domain.tld>

Deploy a Flask application behind Gunicorn and Nginx, with a hardened systemd
unit and a dedicated unprivileged service account.

Options:
  -r, --repo URL          Clone this Git repository instead of scaffolding a demo app
  -w, --workers N         Gunicorn worker count (default: auto = 2 x CPU + 1)
  -P, --python BIN        Python interpreter to build the venv with (default: python3)
      --no-nginx          Do not install or configure Nginx
      --ssl               Request a Let's Encrypt certificate afterwards
      --dry-run           Print every change without applying it
  -h, --help              Show this help

All Python dependencies are installed into a virtualenv under the site
account's home. Nothing is ever installed into the system interpreter, which
every current distribution marks externally managed (PEP 668).

Examples:
  sudo $(basename "$0") app.example.com
  sudo $(basename "$0") --repo https://github.com/me/app.git --workers 8 api.example.com
EOF
}

POSITIONAL=()
while (($#)); do
    case "$1" in
        -r | --repo)
            FLASK_APP_REPO="${2:?}"
            shift 2
            ;;
        -w | --workers)
            GUNICORN_WORKERS="${2:?}"
            shift 2
            ;;
        -P | --python)
            PYTHON_BIN="${2:?}"
            shift 2
            ;;
        --no-nginx)
            INSTALL_NGINX=no
            shift
            ;;
        --ssl)
            ENABLE_SSL=yes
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

# Gunicorn's own sizing guidance is (2 x cores) + 1 for sync workers.
if [[ "$GUNICORN_WORKERS" == "auto" ]]; then
    GUNICORN_WORKERS=$((($(nproc 2>/dev/null || echo 1) * 2) + 1))
fi

print_header "Flask Application Installer"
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
    if ! [[ "$GUNICORN_WORKERS" =~ ^[0-9]+$ ]] || ((GUNICORN_WORKERS < 1)); then
        error_exit "Invalid worker count: ${GUNICORN_WORKERS}" 2
    fi
    [[ -n "$FLASK_APP_REPO" ]] && { validate_url "$FLASK_APP_REPO" || exit 2; }

    USERNAME="${DOMAIN%%.*}"
    USERNAME="${USERNAME//[^a-zA-Z0-9_-]/}"
    [[ -n "$USERNAME" ]] || error_exit "Could not derive a service account name from ${DOMAIN}" 2
    if [[ "$USERNAME" =~ ^(root|bin|daemon|nginx|www-data|nobody)$ ]]; then
        error_exit "Refusing to reuse the system account '${USERNAME}'" 2
    fi

    print_info "Domain    : ${DOMAIN}"
    print_info "Account   : ${USERNAME}"
    print_info "Python    : ${PYTHON_BIN}"
    print_info "Workers   : ${GUNICORN_WORKERS}"
    print_info "Nginx     : ${INSTALL_NGINX}"
    print_info "TLS       : ${ENABLE_SSL}"
    [[ -n "$FLASK_APP_REPO" ]] && print_info "Repository: ${FLASK_APP_REPO}"
    echo
}

# Install system dependencies
install_dependencies() {
    print_header "Installing system dependencies"

    case "$OS" in
        rhel)
            pkg_install python3 python3-pip python3-devel git gcc make redhat-rpm-config
            ;;
        debian)
            pkg_refresh
            # python3-venv is a separate package on Debian/Ubuntu and is what
            # makes `python3 -m venv` work at all.
            pkg_install python3 python3-pip python3-venv python3-dev git build-essential
            ;;
        suse)
            pkg_install python3 python3-pip python3-devel git gcc make
            ;;
        *)
            error_exit "No dependency path for ${OS_ID}"
            ;;
    esac

    command_exists "$PYTHON_BIN" || is_dry_run \
        || error_exit "${PYTHON_BIN} is not available after installing dependencies"

    is_dry_run || print_info "Interpreter: $("$PYTHON_BIN" --version 2>&1)"
    print_success "System dependencies installed"
}

# Install Nginx if requested
install_nginx() {
    [[ "$INSTALL_NGINX" == "yes" ]] || {
        print_info "Skipping Nginx installation"
        return 0
    }

    if command_exists nginx; then
        print_info "Nginx is already installed: $(nginx -v 2>&1 | awk -F/ '{print $2}')"
    else
        print_header "Installing Nginx"
        case "$OS" in
            rhel) pkg_install nginx ;;
            debian)
                pkg_refresh
                pkg_install nginx
                ;;
            suse) pkg_install nginx ;;
            *) error_exit "No Nginx package path for ${OS_ID}" ;;
        esac
    fi

    start_and_enable nginx
    open_firewall_service http || open_firewall_port 80 tcp || true
    open_firewall_service https || open_firewall_port 443 tcp || true
    print_success "Nginx ready"
}

# Create the unprivileged account the application runs as
create_app_user() {
    print_header "Provisioning the service account: ${USERNAME}"

    local user_home="/home/${USERNAME}"

    if id "$USERNAME" >/dev/null 2>&1; then
        print_info "Account ${USERNAME} already exists; reusing it"
    else
        # A login shell is intentional here: operators deploy code as this user.
        run_cmd useradd --create-home --shell /bin/bash --comment "flask app: ${DOMAIN}" "$USERNAME" \
            || error_exit "Could not create the ${USERNAME} account"
        run_cmd passwd --lock "$USERNAME" >/dev/null 2>&1 || true
        print_success "Account ${USERNAME} created (password login disabled)"
    fi

    # The web server needs group membership to reach the Gunicorn UNIX socket.
    local web_user=""
    getent group nginx >/dev/null 2>&1 && web_user=nginx
    getent group www-data >/dev/null 2>&1 && web_user=www-data
    if [[ -n "$web_user" ]]; then
        run_cmd usermod -a -G "$USERNAME" "$web_user"
        print_info "Added ${web_user} to the ${USERNAME} group (socket access)"
    fi

    run_cmd install -d -m 0750 -o "$USERNAME" -g "$USERNAME" \
        "${user_home}/public_html" "${user_home}/logs" "${user_home}/backup"
    # 0710: the web server's group can traverse, nothing else can list.
    run_cmd chmod 0710 "$user_home"
    run_cmd chgrp "${web_user:-$USERNAME}" "$user_home" 2>/dev/null || true

    print_success "Directory layout ready under ${user_home}"
}

# Build the application virtualenv
#
# Every dependency lands here rather than in /usr: Debian 12+, Ubuntu 23.04+,
# Fedora 38+ and RHEL 10 all ship an externally-managed system interpreter and
# refuse `pip install` into it (PEP 668). A venv is not a workaround for that
# rule: it is the mechanism the rule exists to push you towards.
setup_virtualenv() {
    print_header "Building the application virtualenv"

    local user_home="/home/${USERNAME}"
    local venv_path="${user_home}/public_html/venv"

    if is_dry_run; then
        print_info "[DRY RUN] Would create ${venv_path} and install flask, gunicorn"
        return 0
    fi

    # Built as the service account so nothing in the tree ends up root-owned.
    sudo -u "$USERNAME" "$PYTHON_BIN" -m venv "$venv_path" \
        || error_exit "Failed to create the virtualenv at ${venv_path}"

    sudo -u "$USERNAME" "${venv_path}/bin/python" -m pip install --upgrade --quiet \
        pip setuptools wheel \
        || error_exit "Failed to bootstrap pip inside the virtualenv"

    sudo -u "$USERNAME" "${venv_path}/bin/python" -m pip install --quiet \
        "flask>=3.0" "gunicorn>=23.0" \
        || error_exit "Failed to install Flask and Gunicorn"

    print_success "Virtualenv ready: $("${venv_path}/bin/python" --version 2>&1) at ${venv_path}"
}

# Deploy the application: clone a repository, or scaffold a working demo
deploy_flask_app() {
    print_header "Deploying the application"

    local app_dir="/home/${USERNAME}/public_html/app"
    local venv="/home/${USERNAME}/public_html/venv"

    if is_dry_run; then
        print_info "[DRY RUN] Would populate ${app_dir}$([[ -n "$FLASK_APP_REPO" ]] && echo " from ${FLASK_APP_REPO}")"
        return 0
    fi

    if [[ -n "$FLASK_APP_REPO" ]]; then
        print_info "Cloning ${FLASK_APP_REPO}"
        if [[ -d "${app_dir}/.git" ]]; then
            sudo -u "$USERNAME" git -C "$app_dir" pull --ff-only \
                || print_warning "git pull failed; leaving the existing checkout in place"
        else
            run_cmd rm -rf "$app_dir"
            sudo -u "$USERNAME" git clone --depth 1 "$FLASK_APP_REPO" "$app_dir" \
                || error_exit "Failed to clone ${FLASK_APP_REPO}"
        fi

        if [[ -f "${app_dir}/requirements.txt" ]]; then
            print_info "Installing requirements.txt into the virtualenv"
            sudo -u "$USERNAME" "${venv}/bin/python" -m pip install --quiet \
                -r "${app_dir}/requirements.txt" \
                || error_exit "Dependency installation failed"
        else
            print_warning "No requirements.txt found in the repository"
        fi
        print_success "Application deployed from ${FLASK_APP_REPO}"
        return 0
    fi

    print_info "Scaffolding a demo application"
    run_cmd install -d -m 0750 -o "$USERNAME" -g "$USERNAME" \
        "$app_dir" "${app_dir}/static" "${app_dir}/templates"

    write_file "${app_dir}/run.py" 0640 <<'PYTHON'
"""Minimal Flask application served by Gunicorn behind Nginx."""

import os
import platform

from flask import Flask, jsonify, render_template

app = Flask(__name__)


@app.route("/")
def index():
    return render_template(
        "index.html",
        hostname=platform.node(),
        python=platform.python_version(),
        pid=os.getpid(),
    )


@app.route("/health")
def health():
    """Liveness probe. Keep it cheap: no database, no outbound calls."""
    return jsonify(status="healthy"), 200


@app.route("/ready")
def ready():
    """Readiness probe. Extend this with real dependency checks."""
    return jsonify(status="ready"), 200


if __name__ == "__main__":
    # Development only. In production Gunicorn imports `app` from this module.
    app.run(host="127.0.0.1", port=5000, debug=False)
PYTHON

    write_file "${app_dir}/templates/index.html" 0640 <<'HTML'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Flask on Gunicorn</title>
  <style>
    :root { color-scheme: light dark; }
    body { font-family: system-ui, -apple-system, "Segoe UI", sans-serif;
           margin: 0; display: grid; place-items: center; min-height: 100vh;
           background: Canvas; color: CanvasText; }
    main { max-width: 42rem; padding: 2.5rem; border-radius: 12px;
           border: 1px solid color-mix(in srgb, CanvasText 15%, transparent); }
    h1 { margin-top: 0; }
    dl { display: grid; grid-template-columns: max-content 1fr; gap: .4rem 1rem; }
    dt { font-weight: 600; opacity: .7; }
    code { font-family: ui-monospace, SFMono-Regular, monospace; }
  </style>
</head>
<body>
  <main>
    <h1>Flask is running</h1>
    <p>Served by Gunicorn over a UNIX socket, reverse-proxied by Nginx.</p>
    <dl>
      <dt>Host</dt><dd><code>{{ hostname }}</code></dd>
      <dt>Python</dt><dd><code>{{ python }}</code></dd>
      <dt>Worker PID</dt><dd><code>{{ pid }}</code></dd>
      <dt>Probes</dt><dd><code>/health</code>, <code>/ready</code></dd>
    </dl>
  </main>
</body>
</html>
HTML

    write_file "${app_dir}/requirements.txt" 0640 <<'REQUIREMENTS'
Flask>=3.0.0
gunicorn>=23.0.0
REQUIREMENTS

    run_cmd chown -R "${USERNAME}:${USERNAME}" "$app_dir"
    sudo -u "$USERNAME" "${venv}/bin/python" -m pip install --quiet \
        -r "${app_dir}/requirements.txt" \
        || error_exit "Dependency installation failed"

    print_success "Demo application scaffolded in ${app_dir}"
}

# Create the Gunicorn systemd unit
#
# The sandboxing directives below are the difference between "a Python process
# running as a low-privileged user" and "a Python process that cannot see the
# rest of the filesystem, cannot gain privileges, and cannot write anywhere it
# was not explicitly given". If the app is ever compromised, these are what
# bound the blast radius.
create_gunicorn_service() {
    print_header "Creating the Gunicorn systemd unit"

    local user_home="/home/${USERNAME}"
    local venv="${user_home}/public_html/venv"
    local socket="/run/${USERNAME}/${USERNAME}.sock"

    write_file "/etc/systemd/system/${USERNAME}.service" 0644 <<EOF
# Managed by infra-ops-toolkit ${IOT_VERSION}
[Unit]
Description=Gunicorn WSGI server for ${DOMAIN}
Documentation=https://docs.gunicorn.org/
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
User=${USERNAME}
Group=${USERNAME}
RuntimeDirectory=${USERNAME}
RuntimeDirectoryMode=0750
WorkingDirectory=${user_home}/public_html/app
Environment="PATH=${venv}/bin"
Environment="PYTHONUNBUFFERED=1"
Environment="PYTHONDONTWRITEBYTECODE=1"

ExecStart=${venv}/bin/gunicorn \\
    --workers ${GUNICORN_WORKERS} \\
    --worker-class sync \\
    --bind unix:${socket} \\
    --umask 007 \\
    --timeout 60 \\
    --graceful-timeout 30 \\
    --max-requests 1000 \\
    --max-requests-jitter 100 \\
    --access-logfile ${user_home}/logs/gunicorn-access.log \\
    --error-logfile ${user_home}/logs/gunicorn-error.log \\
    --log-level info \\
    run:app

ExecReload=/bin/kill -s HUP \$MAINPID
KillMode=mixed
Restart=on-failure
RestartSec=5s
TimeoutStopSec=30

# --- sandboxing -----------------------------------------------------------
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=read-only
ReadWritePaths=${user_home}/logs ${user_home}/public_html
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectKernelLogs=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
ProtectProc=invisible
RestrictNamespaces=true
RestrictRealtime=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
LockPersonality=true
MemoryDenyWriteExecute=false
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallErrorNumber=EPERM
CapabilityBoundingSet=
AmbientCapabilities=
UMask=0007

[Install]
WantedBy=multi-user.target
EOF

    run_cmd systemctl daemon-reload
    start_and_enable "${USERNAME}.service"

    if ! is_dry_run && ! service_is_active "${USERNAME}.service"; then
        print_warning "The unit did not start; inspect it with:"
        print_warning "  journalctl -u ${USERNAME}.service -n 50 --no-pager"
        print_warning "A SystemCallFilter denial shows up as SIGSYS in the journal."
    fi
}

# Configure Nginx as the reverse proxy in front of Gunicorn
configure_nginx() {
    [[ "$INSTALL_NGINX" == "yes" ]] || return 0
    print_header "Configuring the Nginx reverse proxy"

    local user_home="/home/${USERNAME}"
    run_cmd install -d -m 0755 /etc/nginx/sites-available /etc/nginx/sites-enabled

    if [[ ! -f /etc/nginx/nginx.conf ]]; then
        is_dry_run || error_exit "/etc/nginx/nginx.conf is missing; the package install did not complete"
        print_info "[DRY RUN] Would add the sites-enabled include to nginx.conf"
    elif ! grep -qE '^[[:space:]]*include[[:space:]]+/etc/nginx/sites-enabled/' /etc/nginx/nginx.conf; then
        backup_file /etc/nginx/nginx.conf >/dev/null
        run_cmd sed -i '0,/^\s*http\s*{/s//&\n    include \/etc\/nginx\/sites-enabled\/*.conf;/' \
            /etc/nginx/nginx.conf
    fi

    write_file "/etc/nginx/sites-available/${DOMAIN}.conf" 0644 <<EOF
# Managed by infra-ops-toolkit ${IOT_VERSION}
upstream ${USERNAME}_app {
    server unix:/run/${USERNAME}/${USERNAME}.sock;
    keepalive 16;
}

server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN} www.${DOMAIN};

    access_log ${user_home}/logs/nginx-access.log;
    error_log  ${user_home}/logs/nginx-error.log;

    # Gunicorn streams responses; buffering the whole body defeats that and
    # inflates memory on large downloads.
    proxy_buffering off;
    client_max_body_size 16m;

    location / {
        proxy_pass http://${USERNAME}_app;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host              \$http_host;
        proxy_set_header X-Real-IP         \$remote_addr;
        proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Host  \$host;

        proxy_connect_timeout 10s;
        proxy_send_timeout    60s;
        proxy_read_timeout    60s;
    }

    location /static/ {
        alias ${user_home}/public_html/app/static/;
        expires 30d;
        access_log off;
        add_header Cache-Control "public, immutable";
    }

    # Health endpoints are for probes, not for the public internet.
    location = /health {
        proxy_pass http://${USERNAME}_app;
        access_log off;
        allow 127.0.0.1;
        allow ::1;
        deny all;
    }

    location ~ /\. {
        deny all;
    }

    # X-XSS-Protection is deliberately omitted: the browser auditor it enabled
    # has been removed everywhere and its filtering mode was itself exploitable.
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Permissions-Policy "geolocation=(), microphone=(), camera=()" always;
}
EOF

    run_cmd ln -sf "/etc/nginx/sites-available/${DOMAIN}.conf" \
        "/etc/nginx/sites-enabled/${DOMAIN}.conf"
    [[ -L /etc/nginx/sites-enabled/default ]] && run_cmd rm -f /etc/nginx/sites-enabled/default

    if is_dry_run; then
        print_info "[DRY RUN] Would run: nginx -t && systemctl reload nginx"
        return 0
    fi

    if nginx -t; then
        run_cmd systemctl reload nginx
        print_success "Reverse proxy active for ${DOMAIN}"
    else
        error_exit "nginx -t failed; the reverse proxy was not activated"
    fi
}

# Configure SELinux booleans for a reverse-proxied WSGI app
configure_selinux() {
    local status
    status="$(selinux_status)"
    [[ "$status" == "Enforcing" || "$status" == "Permissive" ]] || {
        print_debug "SELinux not active (${status}); nothing to configure"
        return 0
    }

    print_header "Configuring SELinux"

    # Proxying to the Gunicorn socket counts as a network operation under the
    # targeted policy, and the socket itself lives outside the httpd content
    # tree: both booleans are required or every request returns 502.
    set_selinux_boolean httpd_can_network_connect on
    set_selinux_boolean httpd_can_network_relay on
    set_selinux_boolean httpd_read_user_content on
    set_selinux_boolean httpd_enable_homedirs on

    if command_exists restorecon; then
        run_cmd restorecon -R "/home/${USERNAME}" 2>/dev/null || true
    fi
    print_success "SELinux booleans applied"
}

# Obtain a Let's Encrypt certificate
setup_ssl() {
    [[ "$ENABLE_SSL" == "yes" && "$INSTALL_NGINX" == "yes" ]] || return 0

    print_header "Requesting a Let's Encrypt certificate"

    if ! command_exists certbot; then
        case "$OS" in
            rhel)
                enable_epel || true
                pkg_install certbot python3-certbot-nginx
                ;;
            debian) pkg_install certbot python3-certbot-nginx ;;
            *)
                print_warning "No certbot package for ${OS_ID}; skipping TLS"
                return 0
                ;;
        esac
    fi

    print_warning "${DOMAIN} must already resolve to this host and ports 80/443"
    print_warning "must be reachable, or the HTTP-01 challenge will fail."
    confirm "Request a certificate for ${DOMAIN} now?" "yes" || {
        print_info "Skipping; run 'certbot --nginx -d ${DOMAIN}' when DNS is ready"
        return 0
    }

    if run_cmd certbot --nginx -d "$DOMAIN" -d "www.${DOMAIN}" \
        --non-interactive --agree-tos --redirect --register-unsafely-without-email; then
        print_success "Certificate issued; Nginx now terminates TLS"
        has_systemd && { run_cmd systemctl enable --now certbot-renew.timer 2>/dev/null \
            || run_cmd systemctl enable --now certbot.timer 2>/dev/null || true; }
    else
        print_warning "Certificate issuance failed; the site remains on plain HTTP"
    fi
}

# Display summary
display_summary() {
    print_header "Installation Complete"

    local ip_addr
    ip_addr="$(get_private_ip 2>/dev/null || echo "<this-host>")"
    local user_home="/home/$USERNAME"

    print_success "Flask application installed successfully!"
    echo
    print_info "Application Information:"
    print_info "  Domain: $DOMAIN"
    print_info "  Username: $USERNAME"
    print_info "  Application Directory: $user_home/public_html/app/"
    print_info "  Virtual Environment: $user_home/public_html/venv/"
    print_info "  Logs: $user_home/logs/"
    echo

    if [[ "$ENABLE_SSL" == "yes" ]]; then
        print_info "URL: https://$DOMAIN"
    else
        print_info "URL: http://$DOMAIN"
    fi

    echo
    print_info "Add to your local hosts file for testing:"
    print_info "  $ip_addr  $DOMAIN www.$DOMAIN"
    echo

    print_info "Service Management:"
    print_info "  systemctl status ${USERNAME}    # Check service status"
    print_info "  systemctl restart ${USERNAME}   # Restart application"
    print_info "  systemctl stop ${USERNAME}      # Stop application"
    echo

    print_info "View Logs:"
    print_info "  tail -f $user_home/logs/gunicorn-error.log"
    print_info "  journalctl -u ${USERNAME} -f"
    echo

    print_info "Deploy Updates:"
    print_info "  1. Update code in $user_home/public_html/app/"
    print_info "  2. Install any new dependencies: source venv/bin/activate && pip install -r requirements.txt"
    print_info "  3. Restart service: systemctl restart ${USERNAME}"

    log_success "Flask application installed for $DOMAIN"
}

# Main installation flow
main() {
    validate_inputs
    install_dependencies
    install_nginx
    create_app_user
    setup_virtualenv
    deploy_flask_app
    create_gunicorn_service
    configure_nginx
    configure_selinux
    setup_ssl
    display_summary
}

# Run main
main
