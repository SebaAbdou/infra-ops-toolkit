# Contributing to Infrastructure Operations Toolkit

This document provides guidelines and instructions for contributing to this project.

## Table of Contents

- [How Can I Contribute?](#how-can-i-contribute)
- [Development Setup](#development-setup)
- [Coding Standards](#coding-standards)
- [Testing](#testing)
- [Submitting Changes](#submitting-changes)
- [Branches](#branches)

## How Can I Contribute?

### Reporting Bugs

Before creating bug reports, check existing issues to avoid duplicates. When creating a bug report, include:

- **Clear title and description**
- **Steps to reproduce** the behavior
- **Expected behavior**
- **Actual behavior**
- **Environment details** (OS, version, etc.)
- **Log output** if applicable

### Suggesting Enhancements

Enhancement suggestions are welcome. Please provide:

- **Clear use case**: why is this needed?
- **Proposed solution**: how should it work?
- **Alternatives considered**: what other approaches did you evaluate?

### Pull Requests

1. Fork the repository
2. Create a feature branch (`git checkout -b feature/amazing-feature`)
3. Make your changes
4. Test thoroughly on at least one supported OS
5. Commit your changes (`git commit -m 'feat: add amazing feature'`)
6. Push to the branch (`git push origin feature/amazing-feature`)
7. Open a Pull Request

## Development Setup

### Prerequisites

- Bash 4.0+ or compatible shell
- Python 3.9+ (3.13 is what CI lints and formats against)
- ShellCheck and shfmt (shell linting and formatting)
- bats (shell testing)
- Terraform 1.9+ and ansible-core, only if you touch those layers

### Initial Setup

```bash
git clone https://github.com/SebaAbdou/infra-ops-toolkit.git
cd infra-ops-toolkit

# Python tooling: ruff, mypy, pytest, ansible-lint, yamllint
make install-dev

# System tooling
sudo dnf install -y ShellCheck bats   # RHEL/Rocky/AlmaLinux/Fedora
sudo apt install -y shellcheck bats   # Debian/Ubuntu
go install mvdan.cc/sh/v3/cmd/shfmt@latest

make help    # every available target
```

Formatting and linting are ruff's job now; `black` and `flake8` are no longer
used anywhere in this repository.

## Coding Standards

### Shell Scripts

#### 1. Shebang and Headers

```bash
#!/usr/bin/env bash
#################################################
#                                               #
#     Script Name and Description               #
#                                               #
#################################################
# Author: Abdelwaheb Abderrahmene SEBA
# Maintainer: Abdelwaheb Abderrahmene SEBA
# Email: abdelwaheb.seba@gmail.com
```

#### 2. Error Handling

Always use strict error handling:

```bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"

trap cleanup_on_exit EXIT
```

#### 3. Functions

- Use descriptive function names
- Validate inputs
- Use `local` for function-scoped variables

```bash
# Install package using detected package manager
# Usage: install_package <package_name>
install_package() {
    local package="$1"
    local pkg_mgr

    if [ -z "$package" ]; then
        print_error "Package name required"
        return 1
    fi

    pkg_mgr=$(get_package_manager)
    print_info "Installing $package using $pkg_mgr"

    case "$pkg_mgr" in
        dnf|yum) $pkg_mgr install -y "$package" ;;
        apt)     apt-get install -y "$package" ;;
        *)       print_error "Unsupported package manager: $pkg_mgr"; return 1 ;;
    esac
}
```

#### 4. Variable Naming

- `UPPERCASE` for constants and environment variables
- `lowercase` for local variables
- Meaningful names, not abbreviations

#### 5. Quoting

Always quote variables unless you specifically need word splitting:

```bash
# Good
if [ -f "$config_file" ]; then
    source "$config_file"
fi
```

#### 6. Use Common Library Functions

```bash
# Good
require_root
validate_domain "$domain"
log_info "Starting installation"
```

### Python Scripts

#### Style Guide

Follow PEP 8 and use type hints:

```python
#!/usr/bin/env python3
"""
Module description.

Author: Abdelwaheb Abderrahmene SEBA
"""
import argparse
from typing import Dict, List, Optional


def process_data(input_data: List[str], options: Optional[Dict] = None) -> List[str]:
    """Process input data according to options."""
    if options is None:
        options = {}
    return []
```

#### Modern Python Practices

- Python 3.9+ features
- Type hints everywhere
- Dataclasses for data structures
- f-strings for formatting

## Testing

### Shell Script Testing with BATS

```bash
#!/usr/bin/env bats

load test_helper

@test "detect_os returns valid os family" {
    source lib/common.sh
    result=$(detect_os)
    [[ "$result" =~ ^(rhel|debian|arch|unknown)$ ]]
}

@test "validate_ip accepts valid IP" {
    source lib/common.sh
    run validate_ip "192.168.1.1"
    [ "$status" -eq 0 ]
}
```

Run tests:

```bash
bats tests/test_common.sh
```

### Python Testing with pytest

```python
import pytest
from python.port_check import check_port

def test_check_port_valid():
    result = check_port("localhost", 22, timeout=1)
    assert isinstance(result, dict)
    assert "open" in result
```

Run tests:

```bash
pytest tests/ -v
```

## Submitting Changes

### Commit Messages

Follow conventional commit format:

```
type(scope): subject
```

Types: `feat`, `fix`, `docs`, `style`, `refactor`, `test`, `chore`

Example:

```
feat(backup): add S3 support for remote backups

- Implement S3 upload functionality
- Add AWS credentials configuration
- Update backup.conf.example with S3 options
```

### Pull Request Process

1. **Update documentation** if adding features
2. **Add tests** for new functionality
3. **Run everything CI runs**, in one command:
   ```bash
   make check
   ```
   That covers ShellCheck, shfmt, bats, ruff, mypy, pytest, ansible-lint,
   yamllint and `terraform fmt`/`validate`/`test`. Run `make dry-run` as well
   if you touched an installer: it exercises all nine of them without changing
   anything on the machine.
4. **Update CHANGELOG.md** with your changes

A pull request needs a green **CI passed** check before it can merge. That
single check aggregates every job in `ci.yml`, so branch protection stays a
one-line rule instead of a list that drifts every time a job is added.

## Branches

`main` is the only long-lived branch, and it is always releasable: every
commit on it has passed the full matrix.

Everything else is short-lived and deleted once merged.

| Prefix | Opened by | Purpose |
| --- | --- | --- |
| `feature/`, `fix/`, `docs/` | you | One change, one branch, deleted after merge |
| `dependabot/` | Dependabot | Automated dependency and action bumps, see below |

If you see a branch that fits neither pattern, it is a leftover and can be
deleted.

### Automated dependency updates

`.github/dependabot.yml` watches four ecosystems and opens a pull request when
something it tracks falls behind:

| Ecosystem | Scope | Cadence |
| --- | --- | --- |
| `github-actions` | every `uses:` in `.github/workflows/` | Weekly, Monday |
| `pip` | the Python tooling in `pyproject.toml` | Weekly |
| `terraform` | provider constraints in `modules/network` and `modules/compute` | Monthly |

Pinned versions go stale silently, and a workflow that quietly runs a
three-year-old action is a supply-chain problem nobody gets an alert about.
Dependabot is what turns that silence into a pull request.

Treat its pull requests like any other: CI runs against them, and a bump that
breaks the matrix shows up as a red check rather than a surprise on `main`.
A major-version bump deserves a look at the upstream release notes before
merging; a patch bump with green CI does not.

Several bumps can be applied in a single commit instead of merging each pull
request separately. Dependabot notices the dependency is already current and
closes its own pull request on the next run.
