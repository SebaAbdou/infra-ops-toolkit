"""Unit tests for python-scripts/checkcpu.py."""

from __future__ import annotations

import json
import platform
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python-scripts"))

import checkcpu

LINUX_ONLY = pytest.mark.skipif(platform.system() != "Linux", reason="reads /proc and /sys")


class TestReaders:
    def test_read_returns_none_for_a_missing_path(self):
        assert checkcpu._read("/nonexistent/path/xyz") is None

    def test_read_int_returns_none_for_non_numeric_content(self, tmp_path):
        f = tmp_path / "value"
        f.write_text("not a number")
        assert checkcpu._read_int(f) is None

    def test_read_int_takes_the_first_field(self, tmp_path):
        f = tmp_path / "value"
        f.write_text("2400000 extra fields here")
        assert checkcpu._read_int(f) == 2400000


class TestParseCpuList:
    def test_single_value(self):
        assert checkcpu._parse_cpu_list("3") == [3]

    def test_range_is_inclusive(self):
        assert checkcpu._parse_cpu_list("0-3") == [0, 1, 2, 3]

    def test_mixed_ranges_and_singles(self):
        assert checkcpu._parse_cpu_list("0-1,4,6-7") == [0, 1, 4, 6, 7]

    def test_empty_string(self):
        assert checkcpu._parse_cpu_list("") == []

    def test_malformed_chunks_are_skipped(self):
        assert checkcpu._parse_cpu_list("0,x,2") == [0, 2]


@LINUX_ONLY
class TestCollection:
    def test_cpu_counts_are_positive_and_consistent(self):
        counts = checkcpu.get_cpu_counts()
        assert counts["logical"] >= 1
        assert counts["physical"] >= 1
        assert counts["affinity"] >= 1
        # A process can never be scheduled on more CPUs than exist.
        assert counts["affinity"] <= counts["logical"]

    def test_identity_reports_a_model(self):
        identity = checkcpu.get_cpu_identity()
        assert identity["model"]
        assert isinstance(identity["flags"], list)
        assert identity["flag_count"] == len(identity["flags"])

    def test_cgroup_limits_have_the_documented_shape(self):
        limits = checkcpu.get_cgroup_limits()
        assert set(limits) >= {"version", "quota_cores", "period_us", "cpuset"}
        if limits["quota_cores"] is not None:
            assert limits["quota_cores"] > 0

    def test_load_average_has_three_windows(self):
        load = checkcpu.get_load_average()
        assert set(load) == {"1m", "5m", "15m"}
        assert all(v >= 0 for v in load.values())

    def test_vulnerabilities_map_names_to_status_strings(self):
        vulns = checkcpu.get_vulnerabilities()
        assert isinstance(vulns, dict)
        assert all(isinstance(k, str) and isinstance(v, str) for k, v in vulns.items())

    def test_usage_sampling_sums_to_roughly_one_hundred(self):
        usage = checkcpu.sample_cpu_usage(0.1)
        assert usage is not None
        # busy + idle + iowait should account for the whole sample window.
        total = usage["busy"] + usage["idle"] + usage["iowait"]
        assert 99.0 <= total <= 101.0

    def test_usage_percentages_are_in_range(self):
        usage = checkcpu.sample_cpu_usage(0.1)
        assert all(0.0 <= v <= 100.0 for v in usage.values())


@LINUX_ONLY
class TestCollectPayload:
    @staticmethod
    @pytest.fixture(scope="class")
    def payload():
        return checkcpu.collect(sample_interval=0.1)

    def test_top_level_keys(self, payload):
        expected = {
            "schema_version",
            "tool",
            "collected_at",
            "platform",
            "count",
            "identity",
            "cache",
            "frequency",
            "cgroup",
            "numa",
            "vulnerabilities",
            "usage",
            "load_average",
            "temperature_celsius",
        }
        assert set(payload) == expected

    def test_payload_is_json_serialisable(self, payload):
        json.dumps(payload)


@LINUX_ONLY
class TestRenderers:
    @staticmethod
    @pytest.fixture(scope="class")
    def payload():
        return checkcpu.collect(sample_interval=0.1)

    def test_text_render_includes_the_key_sections(self, payload):
        out = checkcpu.render_text(payload, verbose=False)
        assert "CPU Information" in out
        assert "Logical CPUs" in out
        assert "Usable by process" in out
        assert "Load average" in out

    def test_verbose_render_lists_flags(self, payload):
        out = checkcpu.render_text(payload, verbose=True)
        if payload["identity"].get("flags"):
            assert "Instruction set flags" in out

    def test_prometheus_render_is_wellformed(self, payload):
        import re

        out = checkcpu.render_prometheus(payload)
        metric = re.compile(r"^[a-zA-Z_:][a-zA-Z0-9_:]*(\{[^}]*\})? -?[0-9.eE+-]+$")
        for line in filter(None, out.splitlines()):
            if line.startswith("#"):
                assert re.match(r"^# (HELP|TYPE) ", line), line
            else:
                assert metric.match(line), f"malformed: {line}"

    def test_prometheus_declares_a_type_for_every_metric(self, payload):
        import re

        declared, used = set(), set()
        for line in checkcpu.render_prometheus(payload).splitlines():
            if line.startswith("# TYPE "):
                declared.add(line.split()[2])
            elif line and not line.startswith("#"):
                used.add(re.match(r"^([a-zA-Z_:][a-zA-Z0-9_:]*)", line).group(1))
        assert not used - declared

    def test_prometheus_escapes_quotes_in_the_cpu_model(self, payload):
        payload = dict(payload)
        payload["identity"] = dict(payload["identity"], model='Xeon(R) "Gold" 6248')
        out = checkcpu.render_prometheus(payload)
        assert r"\"Gold\"" in out


class TestCli:
    def test_json_output_parses(self, capsys):
        checkcpu.main(["--json", "--sample", "0"])
        payload = json.loads(capsys.readouterr().out)
        assert payload["tool"]["name"] == "checkcpu"

    def test_non_verbose_json_omits_the_flag_list(self, capsys):
        checkcpu.main(["--json", "--sample", "0"])
        payload = json.loads(capsys.readouterr().out)
        # The flag list is dozens of entries and drowns the useful fields.
        assert "flags" not in payload["identity"]
        assert "flag_count" in payload["identity"]

    def test_verbose_json_includes_the_flag_list(self, capsys):
        checkcpu.main(["--json", "--verbose", "--sample", "0"])
        payload = json.loads(capsys.readouterr().out)
        if payload["identity"].get("flag_count"):
            assert "flags" in payload["identity"]

    def test_sample_zero_skips_utilisation(self, capsys):
        checkcpu.main(["--json", "--sample", "0"])
        assert json.loads(capsys.readouterr().out)["usage"] is None

    @LINUX_ONLY
    def test_exit_code_signals_unmitigated_vulnerabilities(self, capsys):
        code = checkcpu.main(["--json", "--sample", "0"])
        payload = json.loads(capsys.readouterr().out)
        vulnerable = any(v.startswith("Vulnerable") for v in payload["vulnerabilities"].values())
        assert code == (1 if vulnerable else 0)

    def test_prometheus_format_runs(self, capsys):
        checkcpu.main(["--format", "prometheus", "--sample", "0"])
        assert "checkcpu_logical_count" in capsys.readouterr().out
