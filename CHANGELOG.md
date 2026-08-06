# Changelog

All notable changes to this project.

Format based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

## [2.0.0] - 2026-08-06

The toolkit becomes a full provisioning stack, and every platform assumption is
re-validated against the distributions that are actually supported in 2026.

### Added

**Terraform (`terraform/`)** — completes the "Terraform modules for base VM
provisioning" roadmap item.

- `modules/network` — VPC with public/private subnets across N AZs, per-AZ or
  shared NAT, flow logs with a confused-deputy-guarded IAM role, and the
  default security group stripped of every rule.
- `modules/compute` — EC2 instances with IMDSv2 required, a hop limit of 1,
  encrypted root volumes, an SSM-scoped instance profile, and an
  `ansible_inventory` output that feeds the Ansible layer directly.
  `ssh_allowed_cidrs` rejects `0.0.0.0/0` at plan time.
- `modules/bootstrap` — renders the cloud-init payload that clones the toolkit
  and runs the requested installers. Creates no cloud resources, so it also
  drives libvirt, Proxmox, or anything else that speaks cloud-config. Installer
  arguments containing shell metacharacters are rejected by a variable
  validation block.
- `examples/single-vm` and `examples/ha-cluster` (web tier behind an ALB,
  Jenkins controller, Salt master; nothing public but the load balancer).
- Four native `terraform test` unit tests covering template rendering per OS
  family, the 16 KiB user-data limit, and flag propagation. Plan-only: no
  credentials, no cost.

**Ansible (`ansible/`)** — completes the "Ansible role wrappers" roadmap item.

- Eleven roles: `toolkit` (base), `metrics`, and one per installer.
  `ansible-lint` passes at the **production** profile.
- `playbooks/site.yml` (full-fleet convergence, tag- and limit-driven) and
  `playbooks/audit.yml` (read-only security and capacity audit producing a
  consolidated JSON report).
- Roles are thin wrappers with `creates:` guards, so a converged host is a
  no-op and a non-zero return always means a genuine failure. `--check` is
  supported and prints the exact command line that would have run.
- CI converges the base role against localhost twice and fails the build if the
  second run reports any change.

**Observability (`observability/`)** — completes the "Prometheus/Grafana export"
roadmap item.

- `system_stats.sh --format prometheus`, `--textfile` (atomic write into the
  node_exporter textfile collector) and `--push` (Pushgateway).
- ~30 metric families including a security-posture set:
  `iot_selinux_enforcing`, `iot_firewall_active`, `iot_pending_updates`,
  `iot_reboot_required`.
- Alerting rules in four groups (recording, availability, capacity, security).
- A 22-panel Grafana dashboard with a colour-coded per-host posture table.
- systemd service and timer, jittered so a fleet does not collect in lockstep.
- `docker compose` stack: Prometheus, node_exporter, Pushgateway, Grafana.

**CI/CD (`.github/workflows/`)** — completes the "GitHub Actions for ShellCheck"
roadmap item, considerably expanded.

- `ci.yml`: ShellCheck, shfmt, bats, ruff/mypy/pytest on Python 3.9/3.11/3.13,
  Terraform fmt/validate/test/tflint, ansible-lint plus a live idempotency
  assertion, yamllint, and a **nine-distribution container matrix** (Rocky 9/10,
  AlmaLinux 10, Fedora 43, Ubuntu 22.04/24.04/26.04, Debian 12/13) that
  verifies OS detection, dry-runs every installer, and renders every output
  format.
- `security.yml`: gitleaks over full history, Trivy config and filesystem
  scans, Checkov, security-relevant ShellCheck classes promoted to errors, and
  a pattern gate rejecting curl-pipe-to-shell, disabled TLS verification,
  `setenforce 0`, `chmod 777`, `--break-system-packages`, and SSH open to
  `0.0.0.0/0`. Waivers are in-code and reviewable.
- `release.yml`: asserts the tag matches `IOT_VERSION` and that CHANGELOG.md has
  an entry, then publishes a tarball with checksums.
- `dependabot.yml` for actions, Terraform providers and pip.

**Tests**

- `tests/bats/` — 64 shell unit tests covering the library and the collector's
  output contracts.
- `tests/python/` — 73 pytest tests using real sockets rather than mocks.

**Tooling**

- `Makefile` with a self-documenting `help` target; `make check` runs what CI
  runs.
- `pyproject.toml` (ruff with 12 rule families including bandit checks, mypy,
  pytest), `.shellcheckrc`, `.yamllint.yml`, `.editorconfig`, `.tflint.hcl`,
  `.gitleaks.toml`, `.pre-commit-config.yaml`.
- `docs/ARCHITECTURE.md` and `SECURITY.md`.

### Changed

**Platform support.** Now validated on RHEL-family 9/10, Fedora 41+, Ubuntu
22.04/24.04/26.04 LTS and Debian 12/13. RHEL 7/8, Ubuntu 20.04 and Debian 11
paths were removed rather than left to rot.

**`lib/common.sh` rewritten** (548 → ~1,200 lines):

- `detect_os` falls back to `ID_LIKE`, so unknown downstream rebuilds resolve
  to the right family.
- `os_release_field` sources in a subshell — the previous
  `source /etc/os-release` silently overwrote the caller's `$ID` and `$NAME`.
- Package manager abstraction extended to `dnf5`, `zypper`, `pacman` and `apk`,
  with `pkg_install` / `pkg_refresh` / `pkg_is_installed` wrappers.
- `add_apt_repo` writes deb822 `.sources` with keys in `/etc/apt/keyrings`;
  `apt-key` was removed from Debian 12+ and Ubuntu 24.04+.
- Firewall abstraction now covers **nftables** alongside firewalld and ufw.
- Structured JSON logging (`LOG_FORMAT=json`), `LOG_LEVEL` filtering,
  `retry` with exponential backoff, atomic `write_file`, a cleanup registry,
  `init_script` as a single preamble, and a rich ERR backtrace.
- PEP 668 helpers: `python_is_externally_managed`, `python_venv_install`.
- `metric()` for Prometheus exposition output.

**Installer updates for 2026:**

- Jenkins: **Java 21+** (LTS 2.555.1 dropped Java 17 in May 2026). Port and heap
  move to a systemd drop-in; modern packages ignore `/etc/default/jenkins`.
- Salt: repositories moved to **Broadcom Artifactory**; `repo.saltproject.io`
  was retired in October 2024 and everything before 3006 was dropped. Version
  pinning moved from the URL to the package specifier.
- Ansible: pipx and venv install paths for PEP 668 distributions;
  `stdout_callback` updated because `community.general.yaml` was removed in
  community.general 12.0.0.
- Python: default 3.13.7, OpenPGP signature verification, refuses to shadow the
  system interpreter without `--make-default`.
- Nagios: 4.5.9 / plugins 2.4.12 / NRPE 4.1.3; `dnf group install`; xinetd
  dropped; bcrypt htpasswd from stdin.
- Squid: nftables guidance replacing dead `iptables` advice.
- Nginx/Flask: deb822 repositories, modern security headers, hardened Gunicorn
  unit, Gunicorn socket moved to `/run`.
- Every installer gained flag parsing, `--help`, and full `--dry-run` coverage.

**`system_stats.sh` rewritten.** Reads `/proc` and `/sys` directly rather than
parsing `free`/`lscpu` output whose field names changed in util-linux 2.38.
All strings are JSON-escaped. Adds boot time, swap, inode usage, Secure Boot,
FIPS mode, pending updates, reboot-required and failed-unit counts.

**`portcheck.py` rewritten on asyncio** — completes the "async port scanning"
roadmap item. Bounded-concurrency worker pool, protocol-aware UDP probes,
IPv6 and CIDR targets, TLS-aware banner grabbing, four output formats.
Timeouts now report `filtered` rather than `closed`, so a firewall drop is
never mistaken for a closed port.

**`checkcpu.py` rewritten.** Reports cgroup v2 CPU quota beside the visible
core count, per-core scaling frequencies, NUMA topology, and the kernel's
speculative-execution mitigation status. Exits non-zero when a class is
unmitigated. Utilisation is now sampled over an interval instead of reported
as an average since boot.

**`change_hostname.sh`** uses AWS IMDSv2 (token-first) — IMDSv1 is disabled by
default on new accounts.

### Fixed

- `make_temp_dir` registered cleanup handlers that never ran: callers invoke it
  inside `$(...)`, and a subshell cannot append to the parent's array.
  Temporary paths now nest under a PID-keyed root the exit trap removes. Found
  by the new bats suite.
- `read_password` used `eval`, so a password containing a quote was re-parsed
  as shell code. It now uses a nameref.
- `dirbackup.sh` built `tar`/`rsync` exclude flags as a string and ran them
  through `eval`, executing any pattern containing `$(...)`. Now an array.
- `validate_ip` accepted leading zeros (`010.0.0.1`), a documented SSRF filter
  bypass.
- `lib/common.sh` failed when sourced twice because of `readonly` colour
  variables; there is now an include guard and a regression test.
- 51 `local x=$(cmd)` declarations masked command exit status under `set -e`.
- Generated vhosts no longer emit `X-XSS-Protection`; the browser auditor it
  enabled was removed everywhere and its filtering mode was itself exploitable.

### Removed

- `tests/test_common_demo.sh`, superseded by `tests/bats/`.
- RHEL 7, CentOS 7, Ubuntu 20.04 and Debian 11 code paths.
- The `network` service branch in `change_hostname.sh` (NetworkManager has been
  the only supported stack since RHEL 8).


## [1.0.0] - 2024-01-15

Major modernization with multi-OS support and better security.

### Added

**Infrastructure:**
- Shared library `lib/common.sh` (548 lines) with functions for OS detection, package manager abstraction, input validation, colored output, and syslog logging
- Config directory with templates
- Documentation: README, MIGRATION, EXAMPLES, CONTRIBUTING, CHANGELOG, LICENSE
- `.gitignore` for version control

**Installation Scripts (9 scripts):**

All work on RHEL-family 9/10, Fedora 41+, Ubuntu 22.04/24.04/26.04 LTS, Debian 12/13:

- `install_ansible.sh` - Ansible with package or pip installation
- `install_flask.sh` - Flask + Gunicorn + Nginx, optional SSL
- `install_jenkins.sh` - Jenkins with Java validation
- `install_nagios.sh` - Nagios Core + Plugins + NRPE from source
- `install_nginx.sh` - Three modes (static/proxy/Flask), optional SSL
- `install_python3.sh` - Python 3.12.7, tries packages first then source
- `install_salt.sh` - SaltStack master with example states
- `install_salt_minion.sh` - SaltStack minion (moved from server_management/Debian/)
- `install_squid.sh` - Squid proxy (forward/transparent/reverse modes)

**Server Management Scripts (3 scripts):**

- `system_stats.sh` - System information with text/JSON/CSV output, virtualization detection, container runtime detection
- `change_hostname.sh` - Hostname management with RFC 1123 validation, cloud detection (AWS/Azure/GCP)
- `selinux_troubleshoot.sh` - SELinux troubleshooting (renamed from permissive_selinux.sh) with 5 commands: status, denials, suggest, permissive, enforcing

**Utility Scripts (4 scripts):**

- `dirbackup.sh` - Directory backup with multiple compression formats, GPG encryption, SHA256 verification, retention policy, incremental support
- `etcbackup.sh` - /etc backup wrapper with 90-day retention
- `passgen.sh` - Password generator with 4 types (alphanumeric/special/passphrase/PIN), strength assessment, JSON/CSV output
- `webpagedl.sh` - Web page downloader with wget/curl/aria2, retry logic, mirror mode

**Python Scripts (rewritten for Python 3):**

- `checkcpu.py` - CPU info tool with type hints, cross-platform (Linux/macOS), JSON output, virtualization detection
- `timer.py` - Command benchmarking with statistics (min/max/mean/median/stdev), compare mode, warmup runs
- `portcheck.py` - Port checker (maintained)

**Scripts Moved:**
- `checkssh_conn.sh` - miscellaneous/ → installation_scripts/
- `create_db.sh` - server_management/CentOS/ → installation_scripts/
- `sync_emails.sh` - server_management/CentOS/ → installation_scripts/

### Changed

**Repository Structure:**

Scripts organized by function instead of OS:
- `installation_scripts/` - Software installers (9 scripts)
- `server_management/` - System admin tools (3 scripts)
- `utilities/` - Backup, passwords, etc. (4 scripts)
- `python-scripts/` - Python utilities (3 scripts)
- `lib/` - Shared functions
- `config/` - Config templates

**All Scripts:**
- Multi-OS support (RHEL/Rocky/AlmaLinux/Ubuntu/Debian)
- Modern bash: `set -euo pipefail`, trap cleanup, error handling
- Environment variable configuration
- Syslog logging with colored terminal output
- Input validation
- Auto backups before changes

**Security:**
- No hardcoded credentials
- Secure password input (`read -sp`)
- Input validation
- Root checks only where needed
- SELinux stays enforcing
- Firewall config in all installers
- No password leakage in logs

**Script Improvements:**

*system_stats.sh*: Works on RHEL/Ubuntu/Debian, JSON/CSV output, detects virtualization/containers, shows security status

*change_hostname.sh*: RFC 1123 validation, cloud provider detection, updates /etc/hosts

*dirbackup.sh*: Multiple compression formats, GPG encryption, SHA256 verification, retention policy, incremental backups

*passgen.sh*: 4 password types, strength assessment, multiple output formats

*webpagedl.sh*: Three download methods, retry logic, mirror mode, authentication

### Deprecated

**Old Script Locations:**

*From server_management/CentOS/:*
- `system_stats.sh` → `server_management/system_stats.sh`
- `change_hostname.sh` → `server_management/change_hostname.sh`
- `permissive_selinux.sh` → `server_management/selinux_troubleshoot.sh` (renamed)
- `create_db.sh` → `installation_scripts/create_db.sh`
- `sync_emails.sh` → `installation_scripts/sync_emails.sh`
- `nginx/newuser.sh` → `installation_scripts/install_flask.sh` (replaced)

*From server_management/Debian/:*
- `install_salt_minion.sh` → `installation_scripts/install_salt_minion.sh`

*From miscellaneous/:*
- `dirbackup.sh` → `utilities/dirbackup.sh`
- `etcbackup.sh` → `utilities/etcbackup.sh`
- `passgen.sh` → `utilities/passgen.sh`
- `webpagedl.sh` → `utilities/webpagedl.sh`
- `checkssh_conn.sh` → `installation_scripts/checkssh_conn.sh`

### Removed

- OS-specific script versions (now multi-OS)
- Hardcoded config values (now environment variables)
- Old `nginx/newuser.sh` (replaced by `install_flask.sh`)
- Old Python 2 versions of checkcpu.py and timer.py

**Deprecated directories:**
- `server_management/CentOS/` - scripts moved
- `server_management/Debian/` - scripts moved
- `miscellaneous/` - scripts moved

### Fixed

**Security:**
- No hardcoded passwords
- Input validation in all scripts
- SELinux doesn't get disabled automatically
- Proper file permissions
- No command injection vulnerabilities

**Reliability:**
- All scripts use `set -euo pipefail`
- Trap handlers for cleanup
- Better error messages and exit codes
- Prerequisite validation

**Compatibility:**
- All install scripts work on RHEL and Debian families
- Package manager abstraction (dnf/yum/apt)
- Firewall abstraction (firewalld/ufw)
- Python 3 for all Python scripts
- macOS support in checkcpu.py

### Security

**Hardening:**
- Passwords via `read -sp` or environment variables
- Input validation prevents command injection
- Root privileges only where needed
- All operations logged to syslog
- Auto backups before config changes
- SELinux enforcing mode maintained
- Firewall enabled by default

**Encryption:**
- GPG encryption for backups (AES256)
- SHA256 checksums
- Let's Encrypt SSL integration

---

## [0.x] - Legacy (pre-library)

Original collection of scripts with limited OS support:

- Installation scripts for Ansible, Flask, Jenkins, Nagios, Nginx, Python3, Salt, Squid
- Utilities: SSH checker, backups, password gen, webpage downloader
- Python 2 scripts: checkcpu (10 lines), timer (17 lines), portcheck
- Server management: hostname, database, SELinux, email sync, system stats

**Limitations:**
- OS-specific (separate CentOS and Debian versions)
- Limited error handling
- No shared library
- Hardcoded values
- Basic features
- Python 2

[2.0.0]: https://github.com/SebaAbdou/infra-ops-toolkit/compare/v1.0.0...v2.0.0
[1.0.0]: https://github.com/SebaAbdou/infra-ops-toolkit/releases/tag/v1.0.0
