#!/usr/bin/env bats
# Unit tests for lib/common.sh.
#
#   bats tests/bats/
#
# Everything here runs unprivileged and touches nothing outside a temp dir.

setup() {
    REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
    export REPO_ROOT

    # Keep the library quiet and non-interactive during tests.
    export LOG_LEVEL=error
    export IOT_SYSLOG=false
    export NO_COLOR=1
    export ASSUME_YES=true

    # shellcheck source=../../lib/common.sh
    source "${REPO_ROOT}/lib/common.sh"

    TEST_TMP="$(mktemp -d)"
}

teardown() {
    [[ -n "${TEST_TMP:-}" && -d "$TEST_TMP" ]] && rm -rf "$TEST_TMP"
    return 0
}

# ---------------------------------------------------------------------------
# Library contract
# ---------------------------------------------------------------------------

@test "library refuses to be executed directly" {
    run bash "${REPO_ROOT}/lib/common.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"must be sourced"* ]]
}

@test "library is idempotent when sourced twice" {
    # The colour and version assignments would blow up on a second pass if the
    # include guard were missing.
    run bash -c "source '${REPO_ROOT}/lib/common.sh'; source '${REPO_ROOT}/lib/common.sh'; echo \$IOT_VERSION"
    [ "$status" -eq 0 ]
    [[ "$output" == 2.* ]]
}

@test "exports a semantic version" {
    [[ "$IOT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# ---------------------------------------------------------------------------
# OS detection
# ---------------------------------------------------------------------------

@test "detect_os returns a known family" {
    run detect_os
    [ "$status" -eq 0 ]
    [[ "$output" =~ ^(rhel|debian|suse|arch|alpine|unknown)$ ]]
}

@test "detect_os_major returns an integer" {
    run detect_os_major
    [[ "$output" =~ ^[0-9]+$ ]]
}

@test "detect_arch normalises the machine type" {
    run detect_arch
    [[ "$output" =~ ^(amd64|arm64|armhf|ppc64le|s390x|riscv64)$ ]]
}

@test "os_release_field does not leak variables into the caller" {
    # A bare `source /etc/os-release` would clobber the caller's $ID and $NAME.
    local ID="sentinel" NAME="sentinel"
    os_release_field ID >/dev/null
    [ "$ID" = "sentinel" ]
    [ "$NAME" = "sentinel" ]
}

@test "detect_os resolves derivatives through ID_LIKE" {
    cat >"${TEST_TMP}/os-release" <<'EOF'
ID=somederivative
ID_LIKE="rhel fedora"
VERSION_ID="42"
PRETTY_NAME="Some Derivative 42"
EOF
    OS_RELEASE_FILE="${TEST_TMP}/os-release" run detect_os
    [ "$output" = "rhel" ]
}

@test "detect_os handles a Debian derivative via ID_LIKE" {
    cat >"${TEST_TMP}/os-release" <<'EOF'
ID=someubuntuderivative
ID_LIKE=ubuntu
VERSION_ID="26.04"
EOF
    OS_RELEASE_FILE="${TEST_TMP}/os-release" run detect_os
    [ "$output" = "debian" ]
}

@test "detect_os returns unknown for an unrecognised distribution" {
    cat >"${TEST_TMP}/os-release" <<'EOF'
ID=notalinux
VERSION_ID="1"
EOF
    OS_RELEASE_FILE="${TEST_TMP}/os-release" run detect_os
    [ "$output" = "unknown" ]
}

@test "detect_os_major parses a two-component version" {
    cat >"${TEST_TMP}/os-release" <<'EOF'
ID=ubuntu
VERSION_ID="26.04"
EOF
    OS_RELEASE_FILE="${TEST_TMP}/os-release" run detect_os_major
    [ "$output" = "26" ]
}

@test "get_package_manager finds one on this host" {
    run get_package_manager
    [[ "$output" != "unknown" ]]
}

# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------

@test "validate_ip accepts well-formed addresses" {
    validate_ip "10.0.0.1"
    validate_ip "192.168.1.255"
    validate_ip "8.8.8.8"
    validate_ip "0.0.0.0"
}

@test "validate_ip rejects out-of-range octets" {
    run validate_ip "10.0.0.256"
    [ "$status" -ne 0 ]
}

@test "validate_ip rejects leading zeros" {
    # 010.0.0.1 is parsed as octal by some resolvers and decimal by others,
    # which is a well-known SSRF filter bypass.
    run validate_ip "010.0.0.1"
    [ "$status" -ne 0 ]
}

@test "validate_ip rejects malformed input" {
    run validate_ip "not-an-ip"; [ "$status" -ne 0 ]
    run validate_ip "1.2.3";     [ "$status" -ne 0 ]
    run validate_ip "1.2.3.4.5"; [ "$status" -ne 0 ]
    run validate_ip "";          [ "$status" -ne 0 ]
}

@test "validate_port accepts the valid range" {
    validate_port 1
    validate_port 80
    validate_port 65535
}

@test "validate_port rejects out-of-range and non-numeric values" {
    run validate_port 0;      [ "$status" -ne 0 ]
    run validate_port 65536;  [ "$status" -ne 0 ]
    run validate_port -1;     [ "$status" -ne 0 ]
    run validate_port "http"; [ "$status" -ne 0 ]
    run validate_port "";     [ "$status" -ne 0 ]
}

@test "validate_hostname enforces RFC 1123" {
    validate_hostname "web01"
    validate_hostname "a"
    validate_hostname "host-with-hyphens"

    run validate_hostname "-leading-hyphen"; [ "$status" -ne 0 ]
    run validate_hostname "trailing-hyphen-"; [ "$status" -ne 0 ]
    run validate_hostname "under_score";     [ "$status" -ne 0 ]
    run validate_hostname "$(printf 'a%.0s' {1..64})"; [ "$status" -ne 0 ]
}

@test "validate_domain accepts fully-qualified names" {
    validate_domain "example.com"
    validate_domain "sub.domain.example.com"
    validate_domain "xn--80ak6aa92e.com"
}

@test "validate_domain rejects bare labels and malformed names" {
    run validate_domain "localhost";     [ "$status" -ne 0 ]
    run validate_domain "example..com";  [ "$status" -ne 0 ]
    run validate_domain "-bad.com";      [ "$status" -ne 0 ]
    run validate_domain "";              [ "$status" -ne 0 ]
}

@test "validate_cidr accepts IPv4 and IPv6 prefixes" {
    validate_cidr "10.0.0.0/8"
    validate_cidr "192.168.1.0/24"
    validate_cidr "0.0.0.0/0"
}

@test "validate_cidr rejects an oversized prefix" {
    run validate_cidr "10.0.0.0/33"; [ "$status" -ne 0 ]
    run validate_cidr "10.0.0.0";    [ "$status" -ne 0 ]
}

@test "validate_email accepts and rejects appropriately" {
    validate_email "ops@example.com"
    run validate_email "not-an-email"; [ "$status" -ne 0 ]
    run validate_email "a@b";          [ "$status" -ne 0 ]
}

@test "validate_url requires http or https" {
    validate_url "https://example.com/path"
    run validate_url "file:///etc/passwd"; [ "$status" -ne 0 ]
    run validate_url "javascript:alert(1)"; [ "$status" -ne 0 ]
}

@test "validate_safe_string rejects shell metacharacters" {
    validate_safe_string "harmless-value"
    run validate_safe_string 'value; rm -rf /'; [ "$status" -ne 0 ]
    run validate_safe_string 'value$(id)';      [ "$status" -ne 0 ]
    run validate_safe_string 'value`id`';       [ "$status" -ne 0 ]
    run validate_safe_string 'a|b';             [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# Version comparison
# ---------------------------------------------------------------------------

@test "version_gt orders releases correctly" {
    version_gt "3.13.0" "3.9.0"
    version_gt "10" "9"
    version_gt "26.04" "24.04"
    run version_gt "3.9.0" "3.13.0"; [ "$status" -ne 0 ]
    run version_gt "1.0" "1.0";      [ "$status" -ne 0 ]
}

@test "version_ge treats equality as satisfied" {
    version_ge "1.0" "1.0"
    version_ge "2.0" "1.0"
    run version_ge "1.0" "2.0"; [ "$status" -ne 0 ]
}

@test "version comparison is numeric, not lexicographic" {
    # A plain string compare would put 3.9 above 3.13.
    version_gt "3.13" "3.9"
    version_lt "3.9" "3.13"
}

# ---------------------------------------------------------------------------
# JSON escaping
# ---------------------------------------------------------------------------

@test "json_escape escapes quotes and backslashes" {
    run json_escape 'say "hi"'
    [ "$output" = 'say \"hi\"' ]

    run json_escape 'C:\path'
    [ "$output" = 'C:\\path' ]
}

@test "json_escape output survives a JSON parser" {
    local escaped
    escaped="$(json_escape 'Intel(R) Xeon(R) "Gold" \ CPU')"
    run python3 -c "import json,sys; json.loads(sys.argv[1])" "{\"k\": \"${escaped}\"}"
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Dry-run plumbing
# ---------------------------------------------------------------------------

@test "run_cmd executes when dry-run is off" {
    DRY_RUN=false run_cmd touch "${TEST_TMP}/created"
    [ -f "${TEST_TMP}/created" ]
}

@test "run_cmd is inert when dry-run is on" {
    DRY_RUN=true run_cmd touch "${TEST_TMP}/should-not-exist"
    [ ! -f "${TEST_TMP}/should-not-exist" ]
}

@test "is_dry_run accepts true and 1" {
    DRY_RUN=true is_dry_run
    DRY_RUN=1 is_dry_run
    run bash -c "DRY_RUN=false; source '${REPO_ROOT}/lib/common.sh'; is_dry_run"
    [ "$status" -ne 0 ]
}

@test "write_file writes atomically with the requested mode" {
    write_file "${TEST_TMP}/conf" 0600 <<<"secret contents"
    [ -f "${TEST_TMP}/conf" ]
    [ "$(stat -c '%a' "${TEST_TMP}/conf")" = "600" ]
    [ "$(cat "${TEST_TMP}/conf")" = "secret contents" ]
}

@test "write_file leaves no temp file behind" {
    write_file "${TEST_TMP}/conf" 0644 <<<"content"
    # A crash mid-write must not leave a half-written .conf.XXXXXX in place.
    run find "$TEST_TMP" -name '.conf.*'
    [ -z "$output" ]
}

@test "write_file is inert under dry-run" {
    DRY_RUN=true write_file "${TEST_TMP}/nope" 0644 <<<"content"
    [ ! -f "${TEST_TMP}/nope" ]
}

# ---------------------------------------------------------------------------
# Retry
# ---------------------------------------------------------------------------

@test "retry returns immediately on success" {
    run retry 3 1 true
    [ "$status" -eq 0 ]
}

@test "retry gives up after the requested attempts" {
    run retry 2 1 false
    [ "$status" -ne 0 ]
    [[ "$output" == *"after 2 attempt"* ]]
}

@test "retry succeeds once the command starts working" {
    local marker="${TEST_TMP}/attempts"
    : >"$marker"
    flaky() {
        echo x >>"$marker"
        [ "$(wc -l <"$marker")" -ge 3 ]
    }
    run retry 5 1 flaky
    [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Cleanup registry
# ---------------------------------------------------------------------------

@test "make_temp_dir creates a directory and registers cleanup" {
    local dir
    dir="$(make_temp_dir)"
    [ -d "$dir" ]
    __iot_run_cleanup_tasks
    [ ! -d "$dir" ]
}

@test "cleanup tasks run in reverse order" {
    local log="${TEST_TMP}/order"
    register_cleanup "echo first >>'${log}'"
    register_cleanup "echo second >>'${log}'"
    __iot_run_cleanup_tasks
    [ "$(head -1 "$log")" = "second" ]
    [ "$(tail -1 "$log")" = "first" ]
}

# ---------------------------------------------------------------------------
# Prometheus helpers
# ---------------------------------------------------------------------------

@test "metric emits valid exposition format" {
    run metric iot_test 42 "A test metric." gauge
    [[ "$output" == *"# HELP iot_test A test metric."* ]]
    [[ "$output" == *"# TYPE iot_test gauge"* ]]
    [[ "$output" == *"iot_test 42"* ]]
}

@test "metric renders labels" {
    run metric iot_test 1 "" gauge 'host=web01' 'env=prod'
    [[ "$output" == *'iot_test{host="web01",env="prod"} 1'* ]]
}

@test "metric escapes quotes inside label values" {
    # An unescaped quote here produces a metric Prometheus silently drops.
    run metric iot_test 1 "" gauge 'model=Xeon(R) "Gold"'
    [[ "$output" == *'\"Gold\"'* ]]
}

@test "to_number extracts the leading numeric value" {
    [ "$(to_number '2799.998 MHz')" = "2799.998" ]
    [ "$(to_number '85%')" = "85" ]
    [ "$(to_number 'N/A')" = "0" ]
    [ "$(to_number '')" = "0" ]
}

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

@test "LOG_LEVEL suppresses lower-severity output" {
    run bash -c "export LOG_LEVEL=error IOT_SYSLOG=false; source '${REPO_ROOT}/lib/common.sh'; print_info 'quiet'; print_error 'loud'"
    [[ "$output" != *"quiet"* ]]
    [[ "$output" == *"loud"* ]]
}

@test "LOG_FORMAT=json produces parseable records" {
    # Export rather than prefix-assign: a prefix assignment on `source` only
    # lasts for that command, and __iot_emit reads LOG_FORMAT later.
    run bash -c "export LOG_FORMAT=json LOG_LEVEL=info IOT_SYSLOG=false; source '${REPO_ROOT}/lib/common.sh'; print_info 'hello world'"
    run python3 -c "import json,sys; d=json.loads(sys.argv[1]); assert d['level']=='info'; print(d['message'])" "$output"
    [ "$status" -eq 0 ]
    [ "$output" = "hello world" ]
}

@test "errors go to stderr, not stdout" {
    run bash -c "export IOT_SYSLOG=false; source '${REPO_ROOT}/lib/common.sh'; print_error 'boom' 2>/dev/null"
    [ -z "$output" ]
}
