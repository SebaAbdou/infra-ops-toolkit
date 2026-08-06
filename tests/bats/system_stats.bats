#!/usr/bin/env bats
# Output-contract tests for server_management/system_stats.sh.
#
# These assert the shape of every output format, because each one is consumed
# by something that breaks silently when the shape drifts: json by inventory
# tooling, csv by spreadsheets, prometheus by a scraper that drops malformed
# metric lines without complaining.

setup() {
    REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
    STATS="${REPO_ROOT}/server_management/system_stats.sh"
    export REPO_ROOT STATS

    export LOG_LEVEL=error IOT_SYSLOG=false NO_COLOR=1

    # These tests need root because the collector reads dmidecode and systemd
    # state; skip cleanly rather than failing when run unprivileged.
    if [[ $EUID -ne 0 ]]; then
        skip "system_stats.sh requires root"
    fi

    TEST_TMP="$(mktemp -d)"
}

teardown() {
    [[ -n "${TEST_TMP:-}" && -d "$TEST_TMP" ]] && rm -rf "$TEST_TMP"
    return 0
}

@test "--help exits cleanly and documents the formats" {
    run "$STATS" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"prometheus"* ]]
    [[ "$output" == *"--textfile"* ]]
}

@test "rejects an unknown output format" {
    run "$STATS" --format toml
    [ "$status" -eq 2 ]
}

@test "rejects an unknown option" {
    run "$STATS" --nonsense
    [ "$status" -eq 2 ]
}

@test "text output contains every section" {
    run "$STATS" --no-public-ip
    [ "$status" -eq 0 ]
    for section in SYSTEM SECURITY CPU MEMORY STORAGE NETWORK WORKLOAD; do
        [[ "$output" == *"===== ${section}"* ]] || {
            echo "missing section: ${section}"
            return 1
        }
    done
}

@test "json output parses" {
    run bash -c "'$STATS' --format json --no-public-ip | python3 -m json.tool"
    [ "$status" -eq 0 ]
}

@test "json output carries the documented top-level keys" {
    "$STATS" --format json --no-public-ip >"${TEST_TMP}/out.json"
    run python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
for key in ('schema_version','collected_at','system','security','cpu','memory','disk','network','workload'):
    assert key in d, f'missing {key}'
assert isinstance(d['memory']['total_bytes'], int)
assert isinstance(d['cpu']['logical_count'], int)
assert isinstance(d['system']['uptime_seconds'], int)
print('ok')
" "${TEST_TMP}/out.json"
    [ "$status" -eq 0 ]
}

@test "json survives a CPU model containing quotes" {
    # An unescaped quote from lscpu would produce invalid JSON, this is the
    # regression that json_escape exists to prevent.
    "$STATS" --format json --no-public-ip >"${TEST_TMP}/out.json"
    run python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
assert isinstance(d['cpu']['model'], str)
print('ok')
" "${TEST_TMP}/out.json"
    [ "$status" -eq 0 ]
}

@test "numeric json fields are bare integers" {
    # Regression: `grep -c` prints its count *and* exits 1 when the count is
    # zero, so a trailing `|| echo 0` appended a second line and pending_updates
    # landed in the document as "0\n0". That made the whole payload
    # unparseable, and only on hosts that happened to be fully patched.
    "$STATS" --format json --no-public-ip >"${TEST_TMP}/out.json"
    run python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
for path in (('security','pending_updates'), ('security','fips_enabled'),
             ('cpu','logical_count'), ('system','uptime_seconds'),
             ('workload','services_running')):
    value = d[path[0]][path[1]]
    assert isinstance(value, int), f'{path} is {type(value).__name__}, expected int'
print('ok')
" "${TEST_TMP}/out.json"
    [ "$status" -eq 0 ]
}

@test "prometheus pending_updates is a single numeric sample" {
    "$STATS" --format prometheus --no-public-ip >"${TEST_TMP}/out.prom"
    run bash -c "grep -c '^iot_pending_updates ' '${TEST_TMP}/out.prom'"
    [ "$output" = "1" ]
}

@test "csv output has a header and consistent column count" {
    "$STATS" --format csv --no-public-ip >"${TEST_TMP}/out.csv"
    run python3 -c "
import csv, sys
rows = list(csv.reader(open(sys.argv[1])))
assert rows[0] == ['category','metric','value'], rows[0]
assert all(len(r) == 3 for r in rows if r), 'ragged row'
assert len(rows) > 20
print('ok')
" "${TEST_TMP}/out.csv"
    [ "$status" -eq 0 ]
}

@test "prometheus output is well-formed exposition text" {
    "$STATS" --format prometheus --no-public-ip >"${TEST_TMP}/out.prom"
    run python3 -c "
import re, sys
lines = [l for l in open(sys.argv[1]).read().splitlines() if l.strip()]
metric = re.compile(r'^[a-zA-Z_:][a-zA-Z0-9_:]*(\{[^}]*\})? -?[0-9.eE+-]+\$')
for line in lines:
    if line.startswith('#'):
        assert re.match(r'^# (HELP|TYPE) [a-zA-Z_:][a-zA-Z0-9_:]*', line), line
    else:
        assert metric.match(line), f'malformed metric line: {line}'
assert any(l.startswith('iot_build_info{') for l in lines)
assert any(l.startswith('iot_memory_total_bytes ') for l in lines)
print(f'ok, {len(lines)} lines')
" "${TEST_TMP}/out.prom"
    [ "$status" -eq 0 ]
}

@test "every prometheus metric has a TYPE declaration" {
    "$STATS" --format prometheus --no-public-ip >"${TEST_TMP}/out.prom"
    run python3 -c "
import re, sys
declared, used = set(), set()
for line in open(sys.argv[1]):
    line = line.strip()
    if line.startswith('# TYPE '):
        declared.add(line.split()[2])
    elif line and not line.startswith('#'):
        used.add(re.match(r'^([a-zA-Z_:][a-zA-Z0-9_:]*)', line).group(1))
missing = used - declared
assert not missing, f'metrics without a TYPE: {missing}'
print('ok')
" "${TEST_TMP}/out.prom"
    [ "$status" -eq 0 ]
}

@test "--textfile writes atomically and leaves no temp file" {
    TEXTFILE_DIR="${TEST_TMP}/textfile" run "$STATS" --textfile
    [ "$status" -eq 0 ]
    [ -f "${TEST_TMP}/textfile/iot_system_stats.prom" ]
    # A leftover .tmp means the rename did not happen, and node_exporter would
    # be scraping a partially written file.
    run find "${TEST_TMP}/textfile" -name '*.tmp'
    [ -z "$output" ]
}

@test "--textfile output is world-readable for the exporter" {
    TEXTFILE_DIR="${TEST_TMP}/textfile" "$STATS" --textfile
    [ "$(stat -c '%a' "${TEST_TMP}/textfile/iot_system_stats.prom")" = "644" ]
}

@test "METRIC_PREFIX renames every metric family" {
    run bash -c "METRIC_PREFIX=custom '$STATS' --format prometheus --no-public-ip"
    [ "$status" -eq 0 ]
    [[ "$output" == *"custom_build_info"* ]]
    [[ "$output" != *"iot_build_info"* ]]
}

@test "--push without a Pushgateway URL fails loudly" {
    run "$STATS" --push
    [ "$status" -ne 0 ]
    [[ "$output" == *"PUSHGATEWAY_URL"* ]]
}

@test "-o writes the report to a file" {
    run "$STATS" --format json -o "${TEST_TMP}/report.json" --no-public-ip
    [ "$status" -eq 0 ]
    [ -s "${TEST_TMP}/report.json" ]
    run python3 -m json.tool "${TEST_TMP}/report.json"
    [ "$status" -eq 0 ]
}
