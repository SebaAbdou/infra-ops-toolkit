# Usage examples

Practical workflows across the four layers. Every installer takes a domain or
target as a positional argument and options as flags; run any of them with
`--help` for the full list.

## Try it safely first

`DRY_RUN=true` walks the entire code path (argument parsing, OS detection,
package selection, config rendering) and applies nothing.

```bash
sudo DRY_RUN=true ./installation_scripts/install_nginx.sh --type static example.com
sudo DRY_RUN=true ./installation_scripts/install_jenkins.sh --port 9090 --heap 4g
make dry-run    # all nine installers, one after another
```

---

## Layer 1. Provision with Terraform

```bash
cd terraform/examples/single-vm
cp terraform.tfvars.example terraform.tfvars
$EDITOR terraform.tfvars          # at minimum, add your SSH public key

terraform init
terraform plan
terraform apply
```

Outputs include an SSM command that opens a shell with no inbound port at all:

```bash
$(terraform output -raw ssm_session_command)
```

Multi-tier cluster: web tier behind an ALB, Jenkins controller, Salt master,
all in private subnets:

```bash
cd terraform/examples/ha-cluster
terraform apply -var-file=terraform.tfvars

# Reach the Jenkins UI without exposing it
$(terraform output -raw jenkins_port_forward_command)
```

Run the module unit tests. They are plan-only: no credentials, no cost.

```bash
terraform -chdir=terraform/modules/bootstrap test
```

---

## Layer 2. Converge with Ansible

```bash
cd ansible
ansible-galaxy collection install -r requirements.yml

# Preview, change nothing
ansible-playbook -i inventory/hosts.yml playbooks/site.yml --check --diff

# One tier at a time
ansible-playbook -i inventory/hosts.yml playbooks/site.yml --tags web
ansible-playbook -i inventory/hosts.yml playbooks/site.yml --tags ci

# One environment
ansible-playbook -i inventory/hosts.yml playbooks/site.yml --limit staging

# Read-only fleet audit -> reports/fleet-audit.json
ansible-playbook -i inventory/hosts.yml playbooks/audit.yml
```

Turn a Terraform-provisioned cluster straight into an inventory:

```bash
terraform -chdir=terraform/examples/ha-cluster output -json ansible_inventory \
  | python3 -c 'import json,sys,yaml; print(yaml.safe_dump({"all":{"children":json.load(sys.stdin)}}))' \
  > ansible/inventory/hosts.yml
```

---

## Layer 3. Install and harden

### Web application stack

```bash
# Static site with TLS
sudo ./installation_scripts/install_nginx.sh --ssl --email ops@example.com example.com

# Reverse proxy to a backend on 3000
sudo ./installation_scripts/install_nginx.sh --type proxy --backend 3000 api.example.com

# Flask app from a Git repository, behind Gunicorn and Nginx
sudo ./installation_scripts/install_flask.sh \
  --repo https://github.com/me/app.git --workers 8 app.example.com
```

The Flask installer creates a service account, builds a virtualenv, writes a
sandboxed systemd unit and configures Nginx to proxy a UNIX socket in `/run`.

### CI/CD

```bash
sudo ./installation_scripts/install_jenkins.sh --port 9090 --heap 4g
sudo cat /var/lib/jenkins/secrets/initialAdminPassword

# Configuration-as-code: skip the setup wizard entirely
sudo ./installation_scripts/install_jenkins.sh --skip-wizard
```

Jenkins LTS requires Java 21 or newer; the installer refuses anything older
rather than producing a controller that will not start.

### Configuration management

```bash
# Master
sudo ./installation_scripts/install_salt.sh --salt-version 3007 --with-api

# Read the fingerprint the minions should pin
sudo salt-key -F master | grep master.pub

# Minion, with the master's key pinned
sudo ./installation_scripts/install_salt_minion.sh \
  --id web01 --fingerprint ab:cd:ef:... 10.0.0.10

# Accept it on the master
sudo salt-key -a web01
sudo salt 'web01' test.ping
```

Without `--fingerprint`, the first connection trusts whatever answers on port
4506: fine on a trusted network, a man-in-the-middle opportunity anywhere else.

### Proxy

```bash
# Never leave this open: --network is the ACL that keeps it yours
sudo ./installation_scripts/install_squid.sh --network 10.0.0.0/8 --cache-size 4096
sudo ./installation_scripts/install_squid.sh --mode reverse --backend 10.0.0.20
```

### Monitoring server

```bash
sudo NAGIOS_ADMIN_PASSWORD='...' ./installation_scripts/install_nagios.sh \
  --email ops@example.com
```

### Python

```bash
sudo ./installation_scripts/install_python3.sh                      # distro package
sudo ./installation_scripts/install_python3.sh --method source 3.13.7
```

Source builds use `make altinstall` and never replace `/usr/bin/python3`,
because dnf, firewalld and cloud-init are all written against the vendor's
interpreter.

---

## Layer 4. Observe

```bash
# Inspect what the collector produces
sudo ./server_management/system_stats.sh --format prometheus

# Feed node_exporter
sudo install -d -m 0755 /var/lib/node_exporter/textfile_collector
sudo ./server_management/system_stats.sh --textfile

# Collect every minute from a systemd timer
sudo cp observability/systemd/infra-ops-metrics.* /etc/systemd/system/
sudo systemctl enable --now infra-ops-metrics.timer

# Push from a host Prometheus cannot reach
sudo PUSHGATEWAY_URL=http://pgw:9091 ./server_management/system_stats.sh --push

# Local Prometheus + Grafana
make observability     # http://localhost:3000, admin/admin
```

Useful PromQL once data is flowing:

```promql
# Hosts not enforcing SELinux
iot_selinux_enforcing == 0

# Hosts with no active firewall
iot_firewall_active == 0

# Fleet patch debt
sum(clamp_min(iot_pending_updates, 0))

# Collectors that have gone quiet
time() - iot_scrape_timestamp_seconds > 600
```

---

## System inventory and diagnostics

```bash
# Human, machine, spreadsheet, or scraper
sudo ./server_management/system_stats.sh
sudo ./server_management/system_stats.sh --format json | jq .security
sudo ./server_management/system_stats.sh --format csv -o inventory.csv

# What the box has versus what the cgroup lets it use
python3 python-scripts/checkcpu.py
python3 python-scripts/checkcpu.py --verbose      # flags, per-core clocks, all mitigations
python3 python-scripts/checkcpu.py --json | jq .vulnerabilities

# Exits non-zero when the kernel reports an unmitigated class, usable as a gate
python3 python-scripts/checkcpu.py --json >/dev/null || echo "CPU mitigations incomplete"
```

### Hostname changes

```bash
sudo ./server_management/change_hostname.sh web01.example.com
```

Updates `/etc/hostname`, `/etc/hosts` and sets `preserve_hostname: true` in
cloud-init: without that last step, cloud-init resets the hostname from
instance metadata on the next boot and silently undoes the change.

### SELinux triage

```bash
sudo ./server_management/selinux_troubleshoot.sh
```

Parses `/var/log/audit/audit.log`, pipes denials through `audit2why`, and
suggests the specific boolean or file context to fix, instead of the usual
advice to set permissive mode, which hides the misconfiguration rather than
resolving it.

---

## Port scanning

```bash
# Single port
python3 python-scripts/portcheck.py example.com 443

# Full sweep: 65,535 ports, bounded concurrency, seconds not minutes
python3 python-scripts/portcheck.py 10.0.0.5 1-65535 --workers 2000 --timeout 0.5

# The ports worth knowing about on a fresh Linux host
python3 python-scripts/portcheck.py 10.0.0.5 --top-ports

# Banner grabbing, TLS-aware
python3 python-scripts/portcheck.py example.com 22,443,8443 --banner

# A whole subnet
python3 python-scripts/portcheck.py 10.0.0.0/28 22,80,443

# UDP, with protocol-aware probes
python3 python-scripts/portcheck.py 10.0.0.1 53,123,161 --protocol udp

# As a synthetic monitoring check
python3 python-scripts/portcheck.py db.internal 5432,6379 -f prometheus \
  -o /var/lib/node_exporter/textfile_collector/portcheck.prom
```

Exit codes: `0` every probed port is open, `1` something was closed, filtered
or errored, `2` bad arguments, `130` interrupted. That makes it usable directly
in a CI gate:

```bash
python3 python-scripts/portcheck.py "$SERVICE" 443 --timeout 5 || exit 1
```

---

## Backups

```bash
# Encrypted, checksummed, with retention
sudo ENCRYPT=yes RETENTION_DAYS=90 ./utilities/dirbackup.sh /srv/data

# /etc snapshot before a risky change
sudo ENCRYPT=yes ./utilities/etcbackup.sh

# Incremental snapshots with hard links against the previous run
sudo BACKUP_TYPE=incremental ./utilities/dirbackup.sh /srv/data
```

Exclude patterns are passed as an array, never through `eval`, so a pattern
containing shell metacharacters is data rather than code.

---

## Password generation

```bash
./utilities/passgen.sh                          # one 16-character password
PASSWORD_TYPE=special ./utilities/passgen.sh 10 32
PASSWORD_TYPE=passphrase ./utilities/passgen.sh 5
OUTPUT_FORMAT=json ./utilities/passgen.sh 20 24 | jq -r '.passwords[].password'
```

Entropy comes from `/dev/urandom`, and each password is reported with its
calculated entropy in bits.

---

## Automation patterns

### Structured logs into a pipeline

```bash
LOG_FORMAT=json LOG_LEVEL=info sudo ./installation_scripts/install_nginx.sh example.com \
  | tee >(logger -t infra-ops-toolkit)
```

### Nightly inventory across a fleet

```bash
ansible all -i ansible/inventory/hosts.yml -b \
  -m command -a "/opt/infra-ops-toolkit/server_management/system_stats.sh --format json" \
  --tree /var/log/fleet-inventory/
```

### Pre-deployment gate

```bash
set -euo pipefail
python3 python-scripts/checkcpu.py --json --sample 0 >/dev/null
python3 python-scripts/portcheck.py "$TARGET" 22,443 --timeout 5
sudo ./server_management/system_stats.sh --format json \
  | jq -e '.security.reboot_required == false'
```
