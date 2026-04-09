# Contributing to Infrastructure Operations Toolkit

This document provides guidelines and instructions for contributing to this project.

## Table of Contents

- [How Can I Contribute?](#how-can-i-contribute)
- [Development Setup](#development-setup)
- [Coding Standards](#coding-standards)
- [Testing](#testing)
- [Submitting Changes](#submitting-changes)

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

- **Clear use case** — why is this needed?
- **Proposed solution** — how should it work?
- **Alternatives considered** — what other approaches did you evaluate?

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
- Python 3.9+ (for Python scripts)
- ShellCheck (for linting)
- BATS (for testing)

### Initial Setup

```bash
# Clone the repository
git clone https://github.com/SebaAbdou/infra-ops-toolkit.git
cd infra-ops-toolkit

# Install ShellCheck
sudo dnf install ShellCheck  # RHEL/CentOS/Rocky/AlmaLinux
sudo apt install shellcheck  # Debian/Ubuntu

# Install BATS
git clone https://github.com/bats-core/bats-core.git
cd bats-core
sudo ./install.sh /usr/local

# Install Python development dependencies
pip install pytest pytest-cov black flake8
```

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
3. **Run linters**:
   ```bash
   shellcheck installation_scripts/*.sh server_management/*.sh utilities/*.sh
   black python-scripts/*.py
   flake8 python-scripts/*.py
   ```
4. **Run tests**:
   ```bash
   bats tests/*.sh
   pytest tests/
   ```
5. **Update CHANGELOG.md** with your changes
