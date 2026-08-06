# Installation scripts

Nine multi-distribution installers built on [`lib/common.sh`](../lib/common.sh).
Every one of them supports `--help`, `DRY_RUN=true`, and `ASSUME_YES=true`, and
is dry-run in CI on nine distributions on every push.

| Script | Installs | Notable behaviour |
|---|---|---|
| `install_ansible.sh` | Ansible control node | Distro packages, **pipx**, or a venv — the three PEP 668-safe paths. Writes an `/etc/ansible/ansible.cfg` with `host_key_checking = True`. |
| `install_flask.sh` | Flask + Gunicorn + Nginx | Everything in a virtualenv. systemd unit with `ProtectSystem=strict`, `SystemCallFilter=@system-service`, empty `CapabilityBoundingSet`. Socket in `/run`, reached by group membership. |
| `install_jenkins.sh` | Jenkins controller | **Java 21+** — LTS 2.555.1 (May 2026) dropped Java 17. Port and heap configured via a systemd drop-in, because modern packages ignore `/etc/default/jenkins`. |
| `install_nagios.sh` | Nagios Core + plugins + NRPE | Source build. bcrypt htpasswd read from stdin, never the command line. Relabels the CGIs for SELinux. |
| `install_nginx.sh` | Nginx + a virtual host | Distro or nginx.org packages. deb822 `.sources`, SELinux booleans, certbot with a renewal dry-run. Static, reverse-proxy or Flask modes. |
| `install_python3.sh` | CPython | `make altinstall` only — refuses to shadow the system interpreter without `--make-default`. Verifies the release OpenPGP signature. |
| `install_salt.sh` | Salt master | **Broadcom Artifactory** repositories. Version pinning via package specifier plus an apt pin or dnf versionlock. |
| `install_salt_minion.sh` | Salt minion | Supports `--fingerprint` to pin the master's public key, closing the trust-on-first-use window. |
| `install_squid.sh` | Squid proxy | Forward, transparent or reverse. Warns loudly when no client CIDR is restricted. nftables guidance, not dead `iptables` advice. |

## Common options

```bash
--dry-run           # print every change without applying it
--no-firewall       # leave the host firewall alone
--help              # full usage
```

```bash
DRY_RUN=true                 # same as --dry-run
ASSUME_YES=true              # auto-answer prompts (CI, Ansible, cloud-init)
LOG_LEVEL=debug              # debug | info | warn | error
LOG_FORMAT=json              # structured logs
IOT_ALLOW_UNSUPPORTED=true   # proceed on an untested distribution
```

## Repository handling

Every APT repository is added as a deb822 `.sources` file with its key under
`/etc/apt/keyrings`. `apt-key` was removed from Debian 12+ and Ubuntu 24.04+;
anything still calling it is broken on a current release. RPM repositories are
written with `gpgcheck=1` and an explicit `gpgkey`.

## Also here

`saltstack.repo` — a standalone RPM repository file, for when you would rather
manage the repository declaratively than run the installer.
