#!/usr/bin/env bash
set -euo pipefail

#################################################
#                                               #
#   Python 3 installer                          #
#   distro packages or a source build           #
#                                               #
#################################################
# Author:     Abdelwaheb Abderrahmene SEBA
# Maintainer: Abdelwaheb Abderrahmene SEBA
# Email:      abdelwaheb.seba@gmail.com
#
# Source builds use `make altinstall` and never overwrite /usr/bin/python3.
# Replacing the system interpreter breaks dnf, apt, firewalld, SELinux tooling
# and cloud-init, all of which are written against the vendor's Python.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

# Default tracks the current stable CPython series.
PYTHON_VERSION="${PYTHON_VERSION:-3.13.7}"
INSTALL_METHOD="${INSTALL_METHOD:-auto}" # auto | package | source
INSTALL_PREFIX="${INSTALL_PREFIX:-/usr/local}"
MAKE_DEFAULT="${MAKE_DEFAULT:-no}" # symlink python3 in the prefix
INSTALL_PIPX="${INSTALL_PIPX:-yes}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS] [VERSION]

Install Python 3 from the distribution archive, or build a specific CPython
release from source alongside the system interpreter.

Options:
  -v, --version VERSION   CPython version for a source build (default: ${PYTHON_VERSION})
  -m, --method METHOD     auto (default), package, or source
  -p, --prefix PATH       Source-build install prefix (default: /usr/local)
      --make-default      Symlink \${PREFIX}/bin/python3 to the built interpreter
      --no-pipx           Skip installing pipx
      --dry-run           Print every change without applying it
  -h, --help              Show this help

PEP 668:
  Debian 12+, Ubuntu 23.04+, Fedora 38+ and RHEL 10 mark the system Python as
  externally managed, so \`pip install\` into /usr is refused. Use a virtualenv
  (python3 -m venv) or pipx for applications. Do not reach for
  --break-system-packages: it lets pip overwrite files that the package
  manager owns, and the next distro upgrade will fight it.

Examples:
  sudo $(basename "$0")                       # distro package
  sudo $(basename "$0") --method source 3.13.7
  sudo $(basename "$0") --method source --prefix /opt/python 3.14.0
EOF
}

POSITIONAL=()
while (($#)); do
    case "$1" in
        -v | --version)
            PYTHON_VERSION="${2:?}"
            shift 2
            ;;
        -m | --method)
            INSTALL_METHOD="${2:?}"
            shift 2
            ;;
        -p | --prefix)
            INSTALL_PREFIX="${2:?}"
            shift 2
            ;;
        --make-default)
            MAKE_DEFAULT=yes
            shift
            ;;
        --no-pipx)
            INSTALL_PIPX=no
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
((${#POSITIONAL[@]})) && PYTHON_VERSION="${POSITIONAL[0]}"

[[ "$PYTHON_VERSION" =~ ^3\.[0-9]+(\.[0-9]+)?$ ]] \
    || error_exit "Invalid Python version '${PYTHON_VERSION}' (expected e.g. 3.13.7)" 2

PYTHON_SERIES="$(cut -d. -f1,2 <<<"$PYTHON_VERSION")"
BUILD_DIR=""

init_script --root --check-os
OS="$(detect_os)"

print_header "Python 3 Installer"
print_info "Target   : Python ${PYTHON_VERSION} (series ${PYTHON_SERIES})"
print_info "Method   : ${INSTALL_METHOD}"
print_info "Platform : $(detect_os_pretty) [$(detect_arch)]"
is_dry_run && print_warning "DRY RUN — no changes will be applied"

report_existing() {
    command_exists python3 || {
        print_info "No python3 on PATH"
        return 1
    }
    local current
    current="$(python3 --version 2>&1 | awk '{print $2}')"
    print_info "System Python: ${current} at $(command -v python3)"
    if python_is_externally_managed python3; then
        print_info "  marked externally managed (PEP 668) — pip into /usr is refused by design"
    fi
    version_ge "$current" "$PYTHON_VERSION" && return 0 || return 1
}

# ---------------------------------------------------------------------------
# Distribution packages
# ---------------------------------------------------------------------------
install_from_package() {
    print_header "Installing Python from distribution packages"

    case "$OS" in
        rhel)
            # RHEL 9 ships 3.9 as python3 with 3.11/3.12 as parallel modules;
            # RHEL 10 ships 3.12. Try the exact series, then fall back.
            pkg_install "python${PYTHON_SERIES/./}" "python${PYTHON_SERIES/./}-pip" \
                "python${PYTHON_SERIES/./}-devel" 2>/dev/null \
                || pkg_install "python${PYTHON_SERIES}" "python${PYTHON_SERIES}-pip" \
                    "python${PYTHON_SERIES}-devel" 2>/dev/null \
                || pkg_install python3 python3-pip python3-devel \
                || return 1
            ;;
        debian)
            pkg_refresh
            pkg_install "python${PYTHON_SERIES}" "python${PYTHON_SERIES}-venv" \
                "python${PYTHON_SERIES}-dev" python3-pip 2>/dev/null \
                || pkg_install python3 python3-venv python3-dev python3-pip \
                || return 1
            ;;
        suse)
            pkg_install python3 python3-pip python3-devel || return 1
            ;;
        arch)
            pkg_install python python-pip || return 1
            ;;
        alpine)
            pkg_install python3 py3-pip python3-dev || return 1
            ;;
        *)
            print_warning "No package path for $(detect_os_id)"
            return 1
            ;;
    esac
    print_success "Python installed from distribution packages"
}

# ---------------------------------------------------------------------------
# Source build
# ---------------------------------------------------------------------------
install_build_deps() {
    print_info "Installing build dependencies"
    case "$OS" in
        rhel)
            # `dnf groupinstall` was replaced by `dnf group install`; dnf5 only
            # accepts the two-word form.
            run_cmd "$(get_package_manager)" -y group install "Development Tools" 2>/dev/null \
                || run_cmd "$(get_package_manager)" -y groupinstall "Development Tools" 2>/dev/null \
                || print_warning "Could not install the Development Tools group"
            pkg_install gcc gcc-c++ make pkgconf-pkg-config \
                zlib-devel bzip2-devel xz-devel openssl-devel libffi-devel \
                sqlite-devel readline-devel ncurses-devel gdbm-devel \
                libuuid-devel tk-devel wget curl
            ;;
        debian)
            pkg_refresh
            pkg_install build-essential pkg-config wget curl ca-certificates \
                libssl-dev zlib1g-dev libbz2-dev liblzma-dev libffi-dev \
                libsqlite3-dev libreadline-dev libncursesw5-dev libgdbm-dev \
                uuid-dev tk-dev
            ;;
        suse)
            pkg_install -t pattern devel_basis 2>/dev/null || true
            pkg_install gcc make libopenssl-devel zlib-devel libbz2-devel \
                xz-devel libffi-devel sqlite3-devel readline-devel
            ;;
        *)
            error_exit "Source builds are not supported on $(detect_os_id)"
            ;;
    esac
    print_success "Build dependencies installed"
}

install_from_source() {
    print_header "Building CPython ${PYTHON_VERSION} from source"
    install_build_deps

    BUILD_DIR="$(make_temp_dir)"
    local tarball="Python-${PYTHON_VERSION}.tar.xz"
    local url="https://www.python.org/ftp/python/${PYTHON_VERSION}/${tarball}"
    local sig_url="${url}.asc"

    print_info "Downloading ${url}"
    (cd "$BUILD_DIR" && download_with_verify "$url" "" "$tarball") \
        || error_exit "Failed to download CPython ${PYTHON_VERSION}"

    # python.org publishes a detached OpenPGP signature per release. Verifying
    # it is what makes a source build trustworthy; a bare hash from the same
    # server the tarball came from proves nothing about the tarball's origin.
    if command_exists gpg && ! is_dry_run; then
        if curl -fsSL --max-time 20 -o "${BUILD_DIR}/${tarball}.asc" "$sig_url" 2>/dev/null; then
            if gpg --verify "${BUILD_DIR}/${tarball}.asc" "${BUILD_DIR}/${tarball}" 2>/dev/null; then
                print_success "OpenPGP signature verified"
            else
                print_warning "Signature not verified — import the release manager key first:"
                print_warning "  gpg --recv-keys 7169605F62C751356D054A26A821E680E5FA6305"
                confirm "Continue with an unverified tarball?" "no" \
                    || error_exit "Aborted: unverified source tarball"
            fi
        fi
    fi

    print_info "Extracting"
    run_cmd tar -xf "${BUILD_DIR}/${tarball}" -C "$BUILD_DIR"

    local src="${BUILD_DIR}/Python-${PYTHON_VERSION}"
    print_info "Configuring (prefix ${INSTALL_PREFIX})"
    (cd "$src" && run_cmd ./configure \
        --prefix="$INSTALL_PREFIX" \
        --enable-optimizations \
        --with-lto \
        --enable-shared \
        --with-computed-gotos \
        --with-system-expat \
        --enable-loadable-sqlite-extensions \
        --without-static-libpython \
        LDFLAGS="-Wl,-rpath,${INSTALL_PREFIX}/lib") \
        || error_exit "configure failed"

    print_info "Compiling with $(nproc) job(s) — expect 10-25 minutes with PGO enabled"
    (cd "$src" && run_cmd make "-j$(nproc)") || error_exit "make failed"

    # altinstall installs python3.13 but never python3, leaving the system
    # interpreter — and everything that depends on it — untouched.
    print_info "Installing (make altinstall)"
    (cd "$src" && run_cmd make altinstall) || error_exit "make altinstall failed"

    if ! is_dry_run; then
        write_file "/etc/ld.so.conf.d/python-${PYTHON_SERIES}.conf" 0644 <<<"${INSTALL_PREFIX}/lib"
        run_cmd ldconfig
    fi

    if [[ "$MAKE_DEFAULT" == "yes" ]]; then
        print_warning "Linking ${INSTALL_PREFIX}/bin/python3 -> python${PYTHON_SERIES}"
        print_warning "This shadows the system python3 for anything using ${INSTALL_PREFIX}/bin first."
        run_cmd ln -sf "${INSTALL_PREFIX}/bin/python${PYTHON_SERIES}" "${INSTALL_PREFIX}/bin/python3"
        run_cmd ln -sf "${INSTALL_PREFIX}/bin/pip${PYTHON_SERIES}" "${INSTALL_PREFIX}/bin/pip3"
    fi

    print_success "CPython ${PYTHON_VERSION} installed as ${INSTALL_PREFIX}/bin/python${PYTHON_SERIES}"
}

install_pipx() {
    [[ "$INSTALL_PIPX" == "yes" ]] || return 0
    command_exists pipx && {
        print_info "pipx already installed"
        return 0
    }

    print_info "Installing pipx (the supported way to install Python applications system-wide)"
    case "$OS" in
        rhel) pkg_install pipx || { enable_epel && pkg_install pipx; } || print_warning "pipx unavailable" ;;
        debian) pkg_install pipx || print_warning "pipx unavailable" ;;
        suse) pkg_install python3-pipx || print_warning "pipx unavailable" ;;
        arch) pkg_install python-pipx || print_warning "pipx unavailable" ;;
        *) print_warning "No pipx package for $(detect_os_id)" ;;
    esac
}

summary() {
    is_dry_run && return 0
    print_header "Installation Complete"

    if command_exists python3; then
        print_success "System Python : $(python3 --version 2>&1) at $(command -v python3)"
    fi
    if [[ -x "${INSTALL_PREFIX}/bin/python${PYTHON_SERIES}" ]]; then
        print_success "Built Python  : $("${INSTALL_PREFIX}/bin/python${PYTHON_SERIES}" --version 2>&1)"
        print_info "                ${INSTALL_PREFIX}/bin/python${PYTHON_SERIES}"
    fi
    command_exists pipx && print_info "pipx          : $(pipx --version 2>/dev/null)"

    echo
    print_info "Install application dependencies the supported way:"
    print_info "  python3 -m venv .venv && . .venv/bin/activate && pip install -r requirements.txt"
    print_info "  pipx install <application>       # CLI tools, isolated, on PATH"
    echo
    # iot-security-ok: this is the warning telling operators not to do it.
    print_warning "Avoid 'pip install --break-system-packages' outside throwaway containers."

    log_success "Python installation completed (${INSTALL_METHOD})"
}

main() {
    if report_existing && [[ "$INSTALL_METHOD" != "source" ]]; then
        print_success "The installed interpreter already satisfies ${PYTHON_VERSION}"
        confirm "Install anyway?" "no" || {
            install_pipx
            summary
            exit 0
        }
    fi

    case "$INSTALL_METHOD" in
        auto)
            install_from_package || {
                print_info "Package installation unavailable; falling back to a source build"
                install_from_source
            }
            ;;
        package) install_from_package || error_exit "Package installation failed" ;;
        source) install_from_source ;;
        *) error_exit "Invalid method: ${INSTALL_METHOD}" 2 ;;
    esac

    install_pipx
    summary
}

main
