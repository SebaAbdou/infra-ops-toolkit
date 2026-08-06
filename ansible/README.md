# Ansible roles

Every installer in `installation_scripts/` has a matching role here. The roles
are deliberately thin: the shell script owns *what* to install, the role owns
*when* it runs, *what arguments* it gets, and *how failure surfaces*. Nothing
is reimplemented in YAML, so there is exactly one place a change has to be
made.

`ansible-lint` passes at the **production** profile.

## Layout

```
ansible/
├── ansible.cfg              control-node defaults
├── requirements.yml         collections the roles depend on
├── inventory/hosts.yml      example inventory, one group per tier
├── playbooks/
│   ├── site.yml             full-fleet convergence
│   └── audit.yml            read-only security & capacity audit
└── roles/
    ├── toolkit              base role — every other role depends on it
    ├── metrics              Prometheus timer (system_stats.sh --textfile)
    ├── nginx                install_nginx.sh
    ├── jenkins              install_jenkins.sh
    ├── flask_app            install_flask.sh
    ├── salt_master          install_salt.sh
    ├── salt_minion          install_salt_minion.sh
    ├── squid                install_squid.sh
    ├── nagios               install_nagios.sh
    ├── python3              install_python3.sh
    └── ansible_control      install_ansible.sh
```

## Getting started

```bash
cd ansible
ansible-galaxy collection install -r requirements.yml

# See what would change, without changing it
ansible-playbook -i inventory/hosts.yml playbooks/site.yml --check --diff

# Converge one tier
ansible-playbook -i inventory/hosts.yml playbooks/site.yml --tags web

# Converge one environment
ansible-playbook -i inventory/hosts.yml playbooks/site.yml --limit staging

# Read-only fleet audit -> reports/fleet-audit.json
ansible-playbook -i inventory/hosts.yml playbooks/audit.yml
```

## How the roles stay idempotent

Each installer role runs its script through `ansible.builtin.command` with a
`creates:` guard pointing at the artefact the installer produces — the vhost
file, the Salt config drop-in, the systemd unit. On a converged host the task
is skipped entirely, so a non-zero return code always means the installer
genuinely failed rather than "it was already done".

`toolkit_env` supplies `ASSUME_YES=true` to every invocation. The installers
prompt interactively when a TTY is present; without that variable a playbook
run would block forever on the first confirmation.

`--check` is supported: the installer tasks are skipped and a debug task prints
the exact command line that would have run.

## The toolkit role

Two ways to get the scripts onto a managed host:

- `toolkit_source: control_node` (default) — copies from the checkout Ansible
  is running out of. Managed hosts need no network access and always run the
  exact revision the operator has in front of them.
- `toolkit_source: git` — clones on the target. Useful when the control node
  cannot reach the fleet's filesystem but an internal Git mirror is reachable.

After deployment the role sources `lib/common.sh` on the target and reads back
the version, OS family and package manager. A library that will not source is
caught here, with a clear message, rather than as a confusing failure three
roles later.

## Wiring Terraform to Ansible

The `compute` Terraform module emits an `ansible_inventory` output in the exact
shape this inventory expects:

```bash
terraform -chdir=terraform/examples/ha-cluster output -json ansible_inventory \
  | python3 -c 'import json,sys,yaml; print(yaml.safe_dump({"all":{"children":json.load(sys.stdin)}}))' \
  > ansible/inventory/hosts.yml
```

## Secrets

Nothing in these roles accepts a password on a command line. `nagios_admin_password`
is passed through the environment and the task is `no_log: true`; supply it from
a vault:

```bash
ansible-vault encrypt_string --name nagios_admin_password 'correct horse battery staple'
```

The role refuses to run without it rather than letting the installer prompt and
hang a playbook that has no TTY.

## Variable naming

Every role variable carries its role's prefix (`nginx_`, `jenkins_`,
`salt_minion_`, …), which is what `ansible-lint`'s `var-naming` rule at the
production profile requires. Shared variables live in the `toolkit` role:
`toolkit_install_path`, `toolkit_env`, `toolkit_source`.
