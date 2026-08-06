# Security

This toolkit runs as root and changes system state. Read this before pointing
it at anything you care about.

## Reporting a vulnerability

Email **abdelwaheb.seba@gmail.com** with `[SECURITY]` in the subject. Please do
not open a public issue for an unpatched vulnerability.

Include the affected script or module, the distribution and version, a
reproduction, and the impact as you see it. Expect an acknowledgement within
72 hours.

## Threat model

**In scope.** Anything the toolkit itself gets wrong:

- Command injection through a value the toolkit interpolates (hostnames,
  domains, paths, installer arguments).
- Privilege escalation from an unprivileged user to root via a toolkit script.
- Credentials leaking into process listings, logs, or shell history.
- A repository or download that is fetched without verifying its signature.
- Terraform or Ansible defaults that leave a host more exposed than the
  operator asked for.

**Out of scope.** Inherent properties of the task:

- The scripts require root. That is the point; running them means trusting
  them, and you should read one before you run it.
- Third-party software the installers fetch (Jenkins, Salt, Nginx, Nagios)
  carries its own advisories. Track them upstream.
- `install_nagios.sh` builds from source. Nagios Core is not packaged by RHEL
  or Debian, so you own the CVE tracking for that component.

## What each script touches

| Script | Runs as | Writes to | Network |
|---|---|---|---|
| `install_*.sh` | root | `/etc`, `/opt`, `/usr/local`, systemd units | Package repos, upstream tarballs |
| `system_stats.sh` | root | `/var/lib/node_exporter/textfile_collector` | None by default (`--no-public-ip` is implied for metrics) |
| `change_hostname.sh` | root | `/etc/hostname`, `/etc/hosts`, `/etc/cloud/cloud.cfg` | Cloud metadata service only |
| `selinux_troubleshoot.sh` | root | `/etc/selinux/config` (backed up first) | None |
| `dirbackup.sh` / `etcbackup.sh` | root | Backup destination only | None |
| `passgen.sh` | any user | Nothing | None |
| `portcheck.py` | any user | `--output` if given | **Outbound only, to what you ask it to scan** |
| `checkcpu.py` | any user | Nothing | None |

## Controls in the code

**Input validation before anything runs.** Domains, hostnames, IPs, CIDRs,
ports, emails and URLs are validated at parse time. `validate_safe_string`
rejects backticks, `$`, `;`, `|`, `&`, redirects and newlines in any value that
reaches a command line.

`validate_ip` rejects leading zeros: `010.0.0.1` is octal to some resolvers and
decimal to others, and that ambiguity is a documented SSRF filter bypass.

**No `eval` on untrusted input.** `read_password` uses a bash nameref rather
than `eval`, so a password containing a quote cannot be re-parsed as shell
code. `dirbackup.sh` builds `--exclude` flags as an array; the previous
string-plus-`eval` approach executed any exclude pattern containing `$(...)`.

**Credentials never reach a command line.** Passwords are read with `read -s`
or from the environment and piped to `gpg --passphrase-fd 0` /
`htpasswd -i -B`. Nothing sensitive lands in `ps`, `/proc/*/cmdline`, or shell
history. The Ansible role that carries a password sets `no_log: true`.

**Repositories are added the modern way.** `apt-key` was removed from Debian
12+ and Ubuntu 24.04+; keys go to `/etc/apt/keyrings` and repositories are
declared as deb822 `.sources` files with an explicit `Signed-By`. RPM repos are
written with `gpgcheck=1` and a `gpgkey` URL. Downloads use
`curl --proto '=https' --tlsv1.2`.

**PEP 668 is respected.** Debian 12+, Ubuntu 23.04+, Fedora 38+ and RHEL 10
mark the system Python as externally managed. The toolkit installs Python
applications into a venv or via pipx, and **never** passes
`--break-system-packages`: CI rejects that string.

**Source builds use `make altinstall`.** `install_python3.sh` will not shadow
`/usr/bin/python3` without an explicit `--make-default`, because dnf,
firewalld, SELinux tooling and cloud-init are all written against the vendor's
interpreter. It also verifies the release tarball's OpenPGP signature.

**Generated systemd units are sandboxed.** The Gunicorn unit from
`install_flask.sh` ships `NoNewPrivileges`, `ProtectSystem=strict`, an explicit
`ReadWritePaths`, `SystemCallFilter=@system-service`,
`RestrictAddressFamilies`, and an empty `CapabilityBoundingSet`.

**SELinux is configured, never disabled.** The scripts set the booleans and
file contexts a service actually needs. Nothing in this repository calls
`setenforce 0` or writes `SELINUX=disabled`: CI fails the build if it appears.

**Temporary files are unpredictable and cleaned up.** `mktemp` under a
PID-keyed root that the exit trap removes; no fixed `/tmp` paths that a
symlink could hijack while running as root.

## Controls in the infrastructure code

| Control | Where |
|---|---|
| IMDSv2 required (`http_tokens = "required"`) | `terraform/modules/compute` |
| IMDS hop limit 1: containers cannot reach instance credentials | `terraform/modules/compute` |
| Encrypted root volumes, optional CMK | `terraform/modules/compute` |
| `ssh_allowed_cidrs` **rejects `0.0.0.0/0`** at plan time | `terraform/modules/compute` |
| SSM Session Manager instead of a bastion, no inbound port | `terraform/modules/compute` |
| VPC default security group stripped of all rules | `terraform/modules/network` |
| VPC flow logs with a confused-deputy-guarded IAM role | `terraform/modules/network` |
| Password authentication and root login disabled | `terraform/modules/bootstrap` |
| Modern KEX/cipher/MAC allow-lists only | `terraform/modules/bootstrap` |
| Installer arguments rejected if they contain shell metacharacters | `terraform/modules/bootstrap` |
| Kernel hardening sysctls at first boot | `terraform/modules/bootstrap` |
| Unattended security updates | `terraform/modules/bootstrap` |
| `host_key_checking = True` | `ansible/ansible.cfg` |

## What CI enforces

`.github/workflows/security.yml` runs on every push, every pull request, and
weekly, so a CVE published after a merge is still found:

- **gitleaks** over the full history.
- **Trivy** config and filesystem scans, results in the GitHub Security tab.
- **Checkov** Terraform policy checks.
- **ShellCheck** with the security-relevant classes promoted to errors:
  SC2086 (unquoted expansion), SC2046 (unquoted command substitution), SC2115
  (`${VAR}/` in an `rm` path), SC2164 (`cd` without `|| exit`), SC2181.
- A **pattern gate** that fails the build on: curl piped to a shell, `curl -k`
  or `wget --no-check-certificate`, `setenforce 0` or `SELINUX=disabled`,
  stopping firewalld/ufw, `PermitRootLogin yes`, `PasswordAuthentication yes`,
  `chmod 777`, `--break-system-packages`, and SSH/RDP open to `0.0.0.0/0`.

## Supply chain

Every third-party GitHub Action is pinned to a version tag rather than a
moving branch. An action referenced as `@master` executes whatever its
maintainer pushed most recently, with write access to the workflow's token and
no review step between their commit and your CI run.

`.github/dependabot.yml` keeps those pins from rotting. It watches the actions
in `.github/workflows/`, the Python tooling in `pyproject.toml`, and the
provider constraints in the Terraform modules, and opens a pull request when
one falls behind. Full CI, including the nine-distribution matrix, runs against
every one of those pull requests, so a bump that breaks something is a red
check rather than a bad merge.

The tradeoff is deliberate: pinning stops an upstream compromise from reaching
this repository silently, and Dependabot stops the pin from becoming an
unpatched CVE nobody noticed. Neither is sufficient alone.

## Operating advice

1. **Dry-run first.** `DRY_RUN=true` prints every change without applying one.
2. **Pin `toolkit_ref` to a tag** in Terraform and Ansible. Tracking `main`
   means a VM built today and one built next month are different machines.
3. **Restrict Squid.** Pass `--network` with the smallest CIDR covering your
   clients. Open proxies are found and abused within hours.
4. **Pin the Salt master fingerprint.** Without `master_finger`, a minion
   trusts whatever answers on port 4506 the first time it connects.
5. **Keep NRPE off the internet.** Port 5666 is a remote command-execution
   surface; allow it only from your monitoring server.
6. **Put Jenkins behind TLS.** The installer opens plain HTTP; terminate TLS
   with `install_nginx.sh` before exposing it.
7. **Read `journalctl -u <service>` after a sandboxed unit fails.** A
   `SystemCallFilter` denial surfaces as SIGSYS, not as a helpful error.

## Supported versions

Security fixes land on the latest minor release. Older tags are not backported.

| Version | Supported |
|---|---|
| 2.x | Yes |
| 1.x | No: upgrade, see [MIGRATION.md](MIGRATION.md) |
