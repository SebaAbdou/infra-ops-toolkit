# Architecture

How the four layers fit together, and why the boundaries fall where they do.

## The central idea

The nine scripts in `installation_scripts/` are the **only** place that knows
how to install anything. Three different callers drive them:

```mermaid
flowchart TB
    subgraph provision["1 · Provision"]
        TF["Terraform modules<br/>network · compute · bootstrap"]
    end

    subgraph bootstrap["2 · Bootstrap"]
        CI["cloud-init<br/>(rendered by the bootstrap module)"]
    end

    subgraph converge["3 · Converge"]
        AN["Ansible roles<br/>(11, production profile)"]
        OP["Operator<br/>(SSH + ./install_*.sh)"]
    end

    subgraph core["The single source of truth"]
        LIB["lib/common.sh"]
        INST["installation_scripts/*.sh"]
        MGMT["server_management/ · utilities/"]
        INST --> LIB
        MGMT --> LIB
    end

    subgraph observe["4 · Observe"]
        STATS["system_stats.sh --textfile"]
        NE["node_exporter<br/>textfile collector"]
        PROM["Prometheus<br/>+ alert rules"]
        GRAF["Grafana dashboard"]
        STATS --> NE --> PROM --> GRAF
    end

    TF --> CI --> INST
    AN --> INST
    OP --> INST
    MGMT --> STATS
    PROM -.->|"posture drift<br/>feeds the next change"| AN
```

Adding a tenth installer means writing one shell script. The Ansible role and
the Terraform wiring are a handful of lines each, because neither of them
reimplements any logic.

## Layer boundaries

| Layer | Owns | Explicitly does not own |
|---|---|---|
| Terraform | Cloud resources, network topology, IAM, what the machine *is* | What software runs on it |
| cloud-init | First-boot identity: hostname, SSH, sysctl, the toolkit checkout | Anything that must converge repeatedly |
| Ansible | *When* an installer runs, with which arguments, and how failure surfaces | *How* to install — that is the script's job |
| Bash | Package repositories, service configuration, firewall, SELinux | Orchestration, inventory, scheduling |
| Prometheus | Whether reality still matches intent | Changing anything |

## The shared library

`lib/common.sh` is what makes nine installers behave like one system. It is
sourced, never executed, and is idempotent when sourced twice.

```
lib/common.sh
├── logging          print_* / log_* · LOG_LEVEL · LOG_FORMAT=json · syslog
├── OS detection     detect_os (ID + ID_LIKE) · detect_os_major · detect_arch
├── packages         pkg_install / pkg_refresh / pkg_is_installed / enable_epel
│                    across dnf5 · dnf · yum · apt-get · zypper · pacman · apk
├── repositories     add_apt_repo (deb822 + /etc/apt/keyrings) · add_yum_repo
├── validation       ip · ipv6 · cidr · port · hostname · domain · email · url
│                    · safe_string
├── execution        run_cmd (DRY_RUN) · retry (backoff) · write_file (atomic)
├── lifecycle        init_script · traps · ERR backtrace · cleanup registry
├── services         start_and_enable · wait_for_service · wait_for_port
├── firewall         firewalld · ufw · nftables, behind one interface
├── SELinux          selinux_status · set_selinux_boolean
├── Python           python_is_externally_managed · python_venv_install (PEP 668)
└── metrics          metric() — Prometheus exposition format
```

### Why these particular abstractions

**Package manager, not distribution.** Scripts branch on
`get_package_manager()` rather than on the distro name, so Fedora's move to
`dnf5` needed one line in the library instead of nine `case` statements.

**`run_cmd` everywhere.** Every mutating call goes through it, which is what
makes `DRY_RUN=true` genuinely exercise the whole code path — argument parsing,
OS branching, config rendering — while changing nothing. CI relies on this:
all nine installers are dry-run on nine distributions on every push.

**`init_script` as the single preamble.** One call installs the EXIT/INT/TERM
traps, the ERR backtrace, the root check and the platform gate. A new script
gets all of it by not forgetting one line, instead of by remembering six.

**`write_file` is atomic.** Render to a temp file in the same directory, then
rename. A crash mid-write cannot leave a service reading half a config.

## Data flow: metrics

```mermaid
sequenceDiagram
    participant T as systemd timer<br/>(1 min, jittered)
    participant S as system_stats.sh
    participant F as textfile collector dir
    participant N as node_exporter
    participant P as Prometheus
    participant G as Grafana / Alertmanager

    T->>S: --textfile
    S->>S: read /proc, /sys, systemd,<br/>package cache (never the network)
    S->>F: write .tmp, then rename (atomic)
    N->>F: scrape on its own schedule
    P->>N: /metrics
    P->>P: evaluate rules
    P->>G: dashboards · alerts
```

The toolkit runs **no daemon**. Metrics ride the node_exporter scrape that
already exists, which means no extra port, no extra process to supervise, no
extra firewall rule, and the same `instance` labels as every other node metric.

For hosts Prometheus cannot reach — autoscaled instances, CI runners, anything
behind NAT — the same collector pushes to a Pushgateway instead.

## Data flow: provisioning

```mermaid
sequenceDiagram
    participant O as Operator
    participant TF as Terraform
    participant EC2 as Instance
    participant CI as cloud-init
    participant GH as Git

    O->>TF: terraform apply
    TF->>TF: render cloud-config<br/>(bootstrap module)
    TF->>EC2: launch with user_data
    EC2->>CI: first boot
    CI->>CI: hostname · sshd drop-in · sysctl · admin user
    CI->>GH: clone the toolkit at a pinned ref
    CI->>CI: run the requested installers (ASSUME_YES=true)
    CI->>CI: enable the metrics timer
    CI->>EC2: write /etc/infra-ops-toolkit-release
    TF-->>O: ansible_inventory output
```

`/etc/infra-ops-toolkit-release` records the toolkit revision the host was
built from — the difference between "we think it was provisioned in March" and
knowing the commit.

## Deliberate constraints

**Terraform never runs Ansible.** No `local-exec` provisioner, no
`remote-exec`. Terraform's job ends when the machine exists and its inventory
entry is emitted. Coupling them makes `terraform plan` lie about what an apply
will do.

**Ansible roles never reimplement an installer.** A role that duplicated
`install_nginx.sh` in YAML would drift from it within a release. The roles call
the script with a `creates:` guard.

**cloud-init runs once, by design.** It sets identity and installs software at
first boot. Anything that must converge repeatedly belongs in Ansible, because
cloud-init will not run again.

**Installers assume nothing about the caller.** They prompt when a TTY is
present, auto-answer under `ASSUME_YES=true`, and use the default under a
non-interactive stdin. That is what lets the same script serve an operator,
Ansible and cloud-init without a wrapper.

## Testing strategy

| Level | Tool | What it catches |
|---|---|---|
| Unit — shell | bats (64) | Validation edge cases, JSON escaping, dry-run inertness, cleanup ordering, output contracts |
| Unit — Python | pytest (73) | Parsing, renderers, exit codes, real socket behaviour |
| Unit — Terraform | `terraform test` (4) | cloud-init rendering per OS family, size limits, flag propagation |
| Static | ShellCheck, ruff, mypy, ansible-lint, tflint | Correctness and style, at the strictest available profiles |
| Integration | container matrix (9 distros) | OS detection, package names, every installer dry-run, every output format |
| Behavioural | Ansible double-converge | Idempotency — the build fails if the second run changes anything |
| Security | Trivy, Checkov, gitleaks, custom grep gates | Misconfiguration, secrets, host-weakening patterns |

The distro matrix is the highest-value job. Package names, repository layouts
and command syntax drift constantly — `dnf groupinstall` becoming
`dnf group install`, `apt-key` disappearing, Salt's repository moving to
Broadcom. Static analysis cannot see any of that; running on the real image can.
