<div align="center">
  <h1 align="center">Infrastructure Operations Toolkit</h1>
  <p align="center">
    A professional-grade toolkit for automated system administration, security hardening, and infrastructure provisioning.
    <br />
    <a href="#-getting-started"><strong>Explore the docs »</strong></a>
    <br />
  </p>
</div>

<div align="center">

![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)
![Bash](https://img.shields.io/badge/Scripting-Bash-4EAA25?style=flat-square&logo=gnu-bash&logoColor=white)
![Python](https://img.shields.io/badge/Python-3.9%2B-blue?style=flat-square&logo=python&logoColor=white)
![ShellCheck](https://img.shields.io/badge/ShellCheck-passing-success?style=flat-square)

</div>

---

## 📖 About The Project

This repository serves as a personal, production-grade toolkit for managing robust Linux infrastructures. It centralizes automation scripts for software provisioning, server hardening, system diagnostics, and data protection into a single, coherent framework — showcasing professional-level skills in shell scripting, Python, and Linux systems engineering.

Designed around a shared library architecture (`lib/common.sh`), every script in this toolkit benefits from unified OS detection, input validation, structured logging, and consistent error handling. The toolkit supports RHEL/Rocky/AlmaLinux, Ubuntu, and Debian families out of the box, with environment-variable-driven configuration and no hardcoded credentials.

### 🏗️ Architecture & Core Components

| Module | Path | Description |
|--------|------|-------------|
| **Shared Library** | `lib/common.sh` | Core utilities: OS detection, package manager abstraction, input validation, colored output, syslog logging, and trap-based error handling |
| **Installation Scripts** | `installation_scripts/` | Automated installers for Ansible, Flask+Nginx, Jenkins, Nagios, Python 3, SaltStack, and Squid — all multi-OS |
| **Server Management** | `server_management/` | System stats collection (JSON/CSV/text), hostname management with RFC 1123 validation, SELinux troubleshooting |
| **Utilities** | `utilities/` | Directory backup with GPG encryption, /etc backup wrapper, secure password generator, web page downloader |
| **Python Scripts** | `python-scripts/` | CPU information tool, command benchmarking with statistics, concurrent TCP/UDP port scanner |
| **Configuration** | `config/` | Ready-to-use `.conf.example` templates for all major components with environment variable overrides |

### 🛠️ Built With

- **Bash 4.0+** — Core scripting with strict error handling (`set -euo pipefail`, trap cleanup)
- **Python 3.9+** — Typed utilities with full type annotations and `argparse`
- **Linux** — RHEL 8/9, Rocky Linux, AlmaLinux, Ubuntu 20.04+, Debian 11+
- **GPG** — AES256 symmetric encryption for backup archives
- **systemd** — Service management and unit file generation
- **firewalld / ufw** — Firewall abstraction across distributions
- **SELinux / AppArmor** — Security policy management and audit log parsing

---

## 🚀 Getting Started

### Prerequisites

- Linux system: RHEL/Rocky/AlmaLinux 8+, Ubuntu 20.04+, or Debian 11+
- Root or `sudo` access for system-level operations
- `bash` 4.0+ and `python3` 3.9+
- Optional: `gpg` (encrypted backups), `shellcheck` (linting), `bats` (testing)

### Installation & Usage

```bash
# Clone the repository
git clone https://github.com/SebaAbdou/infra-ops-toolkit.git
cd infra-ops-toolkit

# Install Nginx web server (static, reverse proxy, or Flask mode)
sudo ./installation_scripts/install_nginx.sh

# Collect system stats as JSON
sudo OUTPUT_FORMAT=json ./server_management/system_stats.sh

# Backup /etc with GPG encryption and 90-day retention
sudo ENCRYPT=yes ./utilities/etcbackup.sh

# Generate 10 secure passwords of 32 characters
PASSWORD_TYPE=special ./utilities/passgen.sh 10 32

# Check CPU information
python3 python-scripts/checkcpu.py --json
```

Every script supports `--help` for full usage documentation:

```bash
sudo ./utilities/dirbackup.sh --help
sudo ./installation_scripts/install_jenkins.sh --help
```

**Key environment variables:**

```bash
OUTPUT_FORMAT=json|csv|text   # Output format for reporting scripts
ENCRYPT=yes                   # Enable GPG encryption on backups
RETENTION_DAYS=30             # Backup retention policy
ENABLE_SSL=yes                # Enable Let's Encrypt SSL in installers
DOMAIN_NAME=example.com       # Domain for Nginx/Flask installers
JENKINS_PORT=9090             # Override default service ports
DRY_RUN=true                  # Simulate changes without applying them
```

---

## 🧠 Key Learnings & Technical Challenges

**Cross-distribution package manager abstraction** — A central challenge was building a single installer codebase that works seamlessly across `dnf`, `yum`, and `apt`. The `lib/common.sh` library addresses this with a `get_package_manager()` function that detects the active package manager at runtime and provides a unified invocation interface, eliminating OS-specific duplication across all 9 installer scripts.

**Secure key management for encrypted backups** — `utilities/dirbackup.sh` implements GPG AES256 symmetric encryption combined with SHA256 checksum verification. The design challenge was ensuring passphrases are never exposed in process listings or log files — solved by funneling credentials through `read -sp` prompts and using GPG's `--batch` and `--passphrase-fd` flags to avoid shell history leakage.

**Parsing SELinux audit logs dynamically** — `server_management/selinux_troubleshoot.sh` reads `/var/log/audit/audit.log`, filters denial entries, and pipes them through `audit2why` to generate actionable policy fix suggestions on the fly. This avoids the common but insecure practice of setting SELinux to permissive mode, which masks real security misconfigurations rather than resolving them.

---

## 🔮 Roadmap / Future Improvements

- [ ] Integrate Terraform modules for base VM provisioning
- [ ] Add Prometheus/Grafana export capabilities to the `system_stats` script
- [ ] Implement CI/CD pipelines via GitHub Actions for script linting (ShellCheck)
- [ ] Add Ansible role wrappers around each installation script
- [ ] Extend Python scripts with async port scanning using `asyncio`

---

## 📄 License

Distributed under the MIT License. See `LICENSE` for more information.

---

## 🤝 Contact

Abdelwaheb Abderrahmene SEBA — [Cloud & DevOps Engineering]

Project Link: [https://github.com/SebaAbdou/infra-ops-toolkit](https://github.com/SebaAbdou/infra-ops-toolkit)
