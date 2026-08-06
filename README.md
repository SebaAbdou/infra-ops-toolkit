<div align="center">
  <h1>Infrastructure Operations Toolkit</h1>
  <p>
    <strong>Provision it with Terraform. Converge it with Ansible. Harden it with Bash. Watch it with Prometheus.</strong>
    <br />
    One coherent toolchain for building and running Linux fleets, tested on nine distributions on every commit.
  </p>

  <p>
    <a href="https://github.com/SebaAbdou/infra-ops-toolkit/actions/workflows/ci.yml"><img alt="CI" src="https://github.com/SebaAbdou/infra-ops-toolkit/actions/workflows/ci.yml/badge.svg?branch=main" /></a>
    <a href="https://github.com/SebaAbdou/infra-ops-toolkit/actions/workflows/security.yml"><img alt="Security" src="https://github.com/SebaAbdou/infra-ops-toolkit/actions/workflows/security.yml/badge.svg?branch=main" /></a>
    <img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-yellow.svg" />
  </p>

  <p>
    <img alt="Bash" src="https://img.shields.io/badge/Bash-4.2%2B-4EAA25?style=flat-square&logo=gnubash&logoColor=white" />
    <img alt="Python" src="https://img.shields.io/badge/Python-3.9%20%E2%86%92%203.13-3776AB?style=flat-square&logo=python&logoColor=white" />
    <img alt="Terraform" src="https://img.shields.io/badge/Terraform-1.9%2B-844FBA?style=flat-square&logo=terraform&logoColor=white" />
    <img alt="Ansible" src="https://img.shields.io/badge/Ansible-production%20profile-EE0000?style=flat-square&logo=ansible&logoColor=white" />
    <img alt="Prometheus" src="https://img.shields.io/badge/Prometheus-native%20exporter-E6522C?style=flat-square&logo=prometheus&logoColor=white" />
    <img alt="ShellCheck" src="https://img.shields.io/badge/ShellCheck-clean-success?style=flat-square" />
  </p>
</div>

---

## What this is

A production-shaped toolkit for building Linux infrastructure end to end. Not a
pile of scripts, but a single system where each layer hands off to the next:

```
   Terraform  ──▶  cloud-init  ──▶  Bash installers  ──▶  Prometheus
   (the VM)        (the bootstrap)   (the software)        (the feedback)
        │                                   ▲
        └────────▶  Ansible roles  ─────────┘
                    (the convergence)
```

The **same nine installer scripts** are the single source of truth. Terraform
runs them at first boot through cloud-init; Ansible runs them idempotently over
SSH; an operator runs them by hand. Change an installer once and all three
paths change with it.

### Verified, not asserted

Every claim below is enforced by CI on every push:

| Check | Tool | Scope |
|---|---|---|
| Shell correctness | ShellCheck (`--severity=style`) | 17 scripts, zero findings |
| Shell formatting | shfmt | machine-enforced, not "by convention" |
| Shell unit tests | bats | 64 tests over the shared library and collector |
| Python lint + format | ruff | 12 rule families including `bandit` security checks |
| Python types | mypy | strict on all three CLIs, checked against 3.9 |
| Python tests | pytest | 73 tests, real sockets rather than mocks |
| Terraform | fmt, validate, tflint, `terraform test` | 3 modules, 2 examples, 4 native unit tests |
| Ansible | ansible-lint **production profile** | 11 roles, plus a live idempotency assertion |
| IaC security | Trivy + Checkov → GitHub Security tab | Terraform, Ansible, workflows |
| Secrets | gitleaks | full history, every commit |
| **Real distributions** | container matrix | **9 images**, every installer dry-run on each |

The distro matrix is the part that matters. On Rocky 9/10, AlmaLinux 10,
Fedora 43, Ubuntu 22.04/24.04/26.04 and Debian 12/13, CI asserts that OS
detection resolves correctly, then dry-runs **every installer** and renders
**every output format**. A package-name drift on Debian 13 fails the build.

---

## Quick start

```bash
git clone https://github.com/SebaAbdou/infra-ops-toolkit.git
cd infra-ops-toolkit

# Nothing is applied until you drop --dry-run.
sudo DRY_RUN=true ./installation_scripts/install_nginx.sh --type static example.com

# System inventory as JSON, CSV, human text, or Prometheus metrics
sudo ./server_management/system_stats.sh --format json

# Scan 65,535 ports in seconds (asyncio, bounded concurrency)
python3 python-scripts/portcheck.py 10.0.0.5 1-65535 --workers 2000

# What the machine actually has, versus what the cgroup lets it use
python3 python-scripts/checkcpu.py

# Everything CI runs, locally
make check
```

Every script takes `--help`, honours `DRY_RUN=true`, and returns meaningful
exit codes.

---

## The four layers

### 1. Provision (`terraform/`)

Three composable modules, no third-party module dependencies.

| Module | What it builds |
|---|---|
| `network` | VPC with public/private subnets across N AZs, per-AZ or shared NAT, flow logs, and the default security group stripped of every rule |
| `compute` | EC2 instances with **IMDSv2 required**, encrypted root volumes, an SSM-scoped instance profile, and an `ansible_inventory` output |
| `bootstrap` | Renders the cloud-init payload. Creates no AWS resources, so it also feeds libvirt, Proxmox or anything else that speaks cloud-config |

```hcl
module "bootstrap" {
  source              = "./modules/bootstrap"
  hostname            = "web01"
  ssh_authorized_keys = var.ssh_public_keys
  installers = [
    { script = "install_nginx.sh", args = "--type static example.com" },
  ]
}

module "web" {
  source     = "./modules/compute"
  name       = "web"
  vpc_id     = module.network.vpc_id
  subnet_ids = module.network.private_subnet_ids
  user_data  = module.bootstrap.user_data   # ← the toolkit, at first boot
}
```

The modules refuse a few things on purpose: `ssh_allowed_cidrs` rejects
`0.0.0.0/0` outright, `ssh_authorized_keys` must be non-empty because password
authentication is disabled, and installer `args` are rejected if they contain
shell metacharacters. `terraform test` covers the template rendering with four
plan-only unit tests that need no credentials and cost nothing.

Examples: [`single-vm`](terraform/examples/single-vm) (one box, SSM access, no
inbound ports) and [`ha-cluster`](terraform/examples/ha-cluster) (web tier
behind an ALB, Jenkins controller, Salt master, with nothing public but the
load balancer).

### 2. Converge (`ansible/`)

Eleven roles, one per installer plus a base and a metrics role.
[`ansible-lint` passes at the **production** profile](ansible/README.md).

```bash
cd ansible
ansible-playbook -i inventory/hosts.yml playbooks/site.yml --check --diff
ansible-playbook -i inventory/hosts.yml playbooks/site.yml --tags web
ansible-playbook -i inventory/hosts.yml playbooks/audit.yml   # read-only fleet audit
```

The roles are deliberately thin. The shell script owns *what* to install; the
role owns *when* it runs, *what arguments* it gets, and *how failure surfaces*.
Nothing is reimplemented in YAML, so a fix lands in exactly one place.

Idempotency is not a claim: CI converges the base role against localhost
twice and **fails the build if the second run reports any change**.

Terraform's `ansible_inventory` output feeds this directly:

```bash
terraform -chdir=terraform/examples/ha-cluster output -json ansible_inventory \
  | python3 -c 'import json,sys,yaml; print(yaml.safe_dump({"all":{"children":json.load(sys.stdin)}}))' \
  > ansible/inventory/hosts.yml
```

### 3. Install and harden (`installation_scripts/`, `server_management/`, `utilities/`)

Nine installers on a shared library ([`lib/common.sh`](lib/common.sh), ~1,200
lines) that gives every script OS detection, a package-manager abstraction
spanning `dnf5`/`dnf`/`yum`/`apt`/`zypper`/`pacman`/`apk`, input validation,
structured logging, a firewall abstraction covering firewalld/ufw/**nftables**,
retry with backoff, atomic file writes, and dry-run support.

| Script | Notes |
|---|---|
| `install_jenkins.sh` | **Java 21+**: LTS 2.555.1 dropped Java 17 in May 2026. Port and heap via a systemd drop-in, because modern packages ignore `/etc/default/jenkins` |
| `install_salt.sh` / `install_salt_minion.sh` | **Broadcom Artifactory** repos, `repo.saltproject.io` was retired in October 2024. Minion supports `master_finger` pinning |
| `install_nginx.sh` | Distro or nginx.org packages, deb822 `.sources`, SELinux booleans, certbot with a renewal dry-run |
| `install_flask.sh` | Gunicorn under a systemd unit with `ProtectSystem=strict`, `SystemCallFilter=@system-service` and an empty `CapabilityBoundingSet` |
| `install_ansible.sh` | Distro, **pipx**, or venv. The three PEP 668-safe paths; never `--break-system-packages` |
| `install_python3.sh` | `make altinstall` only; refuses to shadow the system interpreter without an explicit flag, and verifies the OpenPGP signature |
| `install_squid.sh` | Refuses to be an open proxy quietly; nftables guidance rather than dead `iptables` advice |
| `install_nagios.sh` | Source build with bcrypt htpasswd read from stdin, never the command line |

**Every repository is added the modern way**: `apt-key` has been removed from
Debian 12+ and Ubuntu 24.04+, so keys go in `/etc/apt/keyrings` and repos are
declared as deb822 `.sources` files.

### 4. Observe (`observability/`)

`system_stats.sh` is a Prometheus exporter that needs no daemon:

```bash
sudo ./server_management/system_stats.sh --textfile   # node_exporter textfile collector
sudo systemctl enable --now infra-ops-metrics.timer   # every minute, jittered
docker compose -f observability/compose.yaml up -d    # Prometheus + Grafana
```

It publishes ~30 metric families including a **security posture** set:
`iot_selinux_enforcing`, `iot_firewall_active`, `iot_pending_updates`,
`iot_reboot_required`, that turn "is the fleet patched?" into a PromQL query.
Ships with [alerting rules](observability/prometheus/rules/) in four groups and
a [22-panel Grafana dashboard](observability/grafana/dashboards/) whose host
table is colour-coded by posture.

Package-update counts come from the **local metadata cache only**, so a
minute-by-minute timer never turns your fleet into a mirror DDoS.

---

## Things worth looking at

A few decisions where the interesting part is the reasoning, not the code:

- **`detect_os` falls back to `ID_LIKE`.** A downstream rebuild nobody has
  heard of still resolves to the right family. Tested with synthetic
  `/etc/os-release` fixtures.
- **`os_release_field` sources in a subshell.** The obvious
  `source /etc/os-release` silently overwrites the caller's `$ID`, `$NAME` and
  `$VERSION`. There is a unit test asserting it does not.
- **`validate_ip` rejects leading zeros.** `010.0.0.1` is octal to some
  resolvers and decimal to others; that ambiguity is a documented SSRF filter
  bypass.
- **`make_temp_dir` nests under a PID-keyed root.** Callers use it inside
  `$(...)`, and a subshell cannot append to the parent's cleanup array, so the
  original implementation registered cleanups that never ran. The bats suite
  caught it.
- **Timeouts report `filtered`, not `closed`.** In `portcheck.py`, a refused
  connection proves a port is closed; silence proves only that nothing
  answered. Conflating them hides firewall rules.
- **`read_password` uses a nameref, not `eval`.** A password containing a
  quote would otherwise be re-parsed as shell code.
- **Gunicorn's `--umask 007` plus a `/run` socket.** The web server reaches the
  socket by group membership; nothing else on the box can.
- **X-XSS-Protection is deliberately absent** from the generated vhosts. The
  browser auditor it enabled was removed everywhere and its filtering mode was
  itself exploitable.

---

## Repository layout

```
infra-ops-toolkit/
├── lib/common.sh              shared library: OS, packages, validation, logging, firewall
├── installation_scripts/      9 multi-distro installers
├── server_management/         system stats collector, hostname, SELinux triage
├── utilities/                 encrypted backups, password generation, downloads
├── python-scripts/            async port scanner, CPU/cgroup inspector, benchmarker
├── terraform/
│   ├── modules/               network, compute, bootstrap
│   └── examples/              single-vm, ha-cluster
├── ansible/
│   ├── roles/                 11 roles, production-profile clean
│   └── playbooks/             site.yml, audit.yml
├── observability/             Prometheus rules, Grafana dashboard, systemd timer, compose stack
├── tests/
│   ├── bats/                  64 shell unit tests
│   └── python/                73 pytest tests
└── .github/workflows/         ci, security, release
```

---

## Platform support

Validated in CI on every push:

| Family | Releases |
|---|---|
| RHEL / Rocky / AlmaLinux / CentOS Stream | 9, 10 |
| Fedora | 41+ |
| Ubuntu | 22.04, 24.04, **26.04 LTS** |
| Debian | 12 (bookworm), **13 (trixie)** |
| openSUSE Leap / Tumbleweed, SLES 15+ | best effort |
| Arch, Alpine 3.20+ | best effort |

Requirements: Bash 4.2+, Python 3.9+, systemd. Optional: `gpg`, `terraform`,
`ansible-core`, `docker`.

Unsupported platforms fail fast with a clear message; override with
`IOT_ALLOW_UNSUPPORTED=true`.

---

## Configuration

Every script is configurable by flag or environment variable:

```bash
DRY_RUN=true            # print every change instead of applying it
ASSUME_YES=true         # auto-answer prompts (CI, Ansible, cloud-init)
LOG_LEVEL=debug         # debug | info | warn | error
LOG_FORMAT=json         # machine-readable logs for a log pipeline
OUTPUT_FORMAT=json      # text | json | csv | prometheus
METRIC_PREFIX=iot       # Prometheus namespace
IOT_ALLOW_UNSUPPORTED=true   # proceed on an untested distribution
```

`config/*.conf.example` carries a documented template per component.

---

## Development

```bash
make install-dev   # ruff, mypy, pytest, ansible-lint, yamllint
make check         # everything CI runs
make dry-run       # exercise all 9 installers, changing nothing
make help          # every target
```

`main` is the only long-lived branch and every commit on it has passed the full
matrix. Dependabot opens the `dependabot/*` branches on its own to bump actions,
Python tooling and Terraform providers; see
[CONTRIBUTING.md](CONTRIBUTING.md#branches) for how they are handled and
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for how the layers fit together.

---

## Security

Read [SECURITY.md](SECURITY.md) before running anything as root. It documents
the threat model, what each script touches, and how to report a vulnerability.

CI additionally rejects patterns that would weaken a host: curl-piped-to-shell,
disabled TLS verification, `setenforce 0`, `chmod 777`,
`--break-system-packages`, and SSH open to `0.0.0.0/0`.

---

## License

MIT. See [LICENSE](LICENSE).

## Contact

**Abdelwaheb Abderrahmene SEBA**
Cloud & DevOps Engineering
[github.com/SebaAbdou/infra-ops-toolkit](https://github.com/SebaAbdou/infra-ops-toolkit)
