# Configuration templates

Documented `.conf.example` files for the toolkit's components. Copy one, edit
it, and source it — or skip the files entirely and set the same names as
environment variables, which is what the scripts actually read.

```bash
cp config/backup.conf.example /etc/infra-ops-toolkit/backup.conf
$EDITOR /etc/infra-ops-toolkit/backup.conf
set -a; source /etc/infra-ops-toolkit/backup.conf; set +a
sudo ./utilities/dirbackup.sh /srv/data
```

| File | Covers |
|---|---|
| `defaults.conf` | Toolkit-wide defaults: log level, dry-run, colour |
| `ansible.conf.example` | Control-node install method, collections |
| `backup.conf.example` | Destination, retention, compression, GPG encryption |
| `flask.conf.example` | Domain, workers, repository, TLS |
| `jenkins.conf.example` | Channel, port, Java version, heap |

## Precedence

Command-line flag → environment variable → config file → built-in default.

A flag always wins, which is what makes `DRY_RUN=true ./install_x.sh` and
`./install_x.sh --dry-run` interchangeable.

## Secrets

Do not put passwords in these files. Every script that needs one either prompts
with `read -s` or reads it from the environment, so it never reaches `ps`,
`/proc/*/cmdline`, or shell history. Under Ansible, supply them from a vault.
