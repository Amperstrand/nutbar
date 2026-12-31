#!/usr/bin/env python3
"""Offline self-test for report.py (ops#726): synthetic probe and status logs.

Run: python3 -m unittest tests/e2e/probe/test_report.py   (or pytest)
No network, no cashud: every scenario is written as JSONL into a temp dir and
read back through the same loader the real report uses.
"""
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import report  # noqa: E402


def write_jsonl(rows):
    fd, path = tempfile.mkstemp(suffix=".jsonl")
    with os.fdopen(fd, "w") as fh:
        for r in rows:
            fh.write(json.dumps(r) + "\n")
    return path


def probe_log(n, interval=1.0, fails=(), end=True):
    rows = [{"type": "start", "t": "t0", "t_epoch": 1000.0, "url": "http://example.com/",
             "source": "10.99.99.100", "interval": interval, "timeout": 2.0, "ok": [200, 399]}]
    for i in range(n):
        t = 1000.0 + i * interval
        bad = i in fails
        rows.append({"type": "probe", "i": i, "t": "t", "t_epoch": t, "ok": not bad,
                     "ms": 90.0 if not bad else 2000.0,
                     "status": 200 if not bad else None,
                     "err": None if not bad else "timeout: timed out", "src": "10.99.99.100"})
    if end:
        rows.append({"type": "end", "t": "t", "t_epoch": 1000.0 + n * interval, "probes": n})
    return rows


def status_log(n, interval=1.0, renewals_at=None, off_ap=None, halted=()):
    """renewals_at: iterable of sample indexes where the counter increments.
    off_ap: (first_sample, last_sample) inclusive where on_tollgate_ap is False."""
    renewals_at = list(renewals_at or [])
    rows, ren = [], 0
    for i in range(n):
        if i in renewals_at:
            ren += 1
        on = not (off_ap and off_ap[0] <= i <= off_ap[1])
        rows.append({"t_epoch": 1000.0 + i * interval, "renewals": ren, "autopay_halted": i in halted,
                     "quarantined_payments": 0,
                     "wifi": {"on_tollgate_ap": on, "active_ssid": "TollGate" if on else "fallback"}})
    return rows


def run(probes, status, min_renewals=13):
    return report.summarise(probes, status, min_renewals)


class ReportTests(unittest.TestCase):
    def test_perfect_run_passes_with_thirteen_renewals(self):
        r = run(probe_log(900), status_log(900, renewals_at=range(60, 900, 60)))
        self.assertEqual(r["renewals"], 14)            # 60,120,...,840 = 14 increments
        self.assertEqual(r["verdict"], "PASS")
        self.assertEqual(r["downtime_seconds"], 0.0)
        self.assertEqual(r["downtime_seconds_unexpected"], 0.0)
        self.assertEqual(r["gap_count"], 0)
        self.assertAlmostEqual(r["resolution_seconds"], 1.0)

    def test_renewals_below_minimum_fails_even_with_zero_downtime(self):
        r = run(probe_log(300), status_log(300, renewals_at=range(60, 300, 60)))
        self.assertEqual(r["renewals"], 4)
        self.assertEqual(r["verdict"], "FAIL")
        self.assertIn("renewals 4 < 13", " ".join(r["reasons"]))

    def test_three_failed_probes_are_a_four_second_gap(self):
        r = run(probe_log(600, fails=(300, 301, 302)), status_log(600))
        self.assertEqual(r["downtime_seconds"], 4.0)    # t(299) -> t(303)
        self.assertEqual(r["downtime_seconds_ge2"], 4.0)
        self.assertEqual(r["max_gap_seconds"], 4.0)
        self.assertEqual(r["downtime_seconds_unexpected"], 4.0)
        self.assertEqual(r["gaps"][0]["errors"], ["timeout: timed out"])
        self.assertTrue(any("unexpected downtime 4.0" in x for x in r["reasons"]))

    def test_single_lost_request_counts_strictly_but_not_at_two(self):
        r = run(probe_log(600, fails=(100,)), status_log(600))
        self.assertEqual(r["downtime_seconds"], 2.0)    # t(99) -> t(101)
        self.assertEqual(r["downtime_seconds_ge2"], 0.0)
        self.assertEqual(r["verdict"], "FAIL")

    def test_watchdog_window_is_expected_downtime(self):
        # off the AP for samples 200..230; probes fail 200..225 then succeed
        r = run(probe_log(600, fails=range(200, 226)),
                status_log(600, renewals_at=range(60, 600, 40), off_ap=(200, 230)))
        self.assertGreater(r["downtime_seconds"], 0.0)
        self.assertEqual(len(r["off_ap_windows"]), 1)
        self.assertEqual(r["downtime_seconds_unexpected"], 0.0)
        self.assertEqual(r["verdict"], "PASS")

    def test_probe_without_end_record_is_incomplete(self):
        r = run(probe_log(600, end=False), status_log(600, renewals_at=range(60, 600, 40)))
        self.assertFalse(r["probe_complete"])
        self.assertTrue(any("no end record" in x for x in r["reasons"]))

    def test_autopay_halt_and_quarantine_fail_the_run(self):
        s = status_log(600, renewals_at=range(60, 600, 40), halted=(300, 301))
        s[450]["quarantined_payments"] = 1
        r = run(probe_log(600), s)
        self.assertEqual(r["autopay_halted_samples"], 2)
        self.assertEqual(r["quarantined_payments_max"], 1)
        self.assertTrue(any("autopay halted" in x for x in r["reasons"]))
        self.assertTrue(any("quarantined" in x for x in r["reasons"]))

    def test_resolution_is_measured_not_assumed(self):
        r = run(probe_log(100, interval=0.5), [])
        self.assertAlmostEqual(r["resolution_seconds"], 0.5)

    def test_torn_last_line_is_ignored(self):
        path = write_jsonl(probe_log(10))
        with open(path, "a") as fh:
            fh.write('{"type": "probe", "i": 10, "t_epoch": 1010.0, "ok": tr')  # torn
        r = report.summarise(report.load_jsonl(path), [], 0)
        self.assertEqual(r["probes"], 10)
        os.unlink(path)

    def test_markdown_states_resolution_and_unexpected_downtime(self):
        r = run(probe_log(600, fails=(300, 301)), status_log(600))
        md = report.to_markdown(r)
        self.assertIn("**verdict: FAIL**", md)
        self.assertIn("resolution **1.0 s**", md)
        self.assertIn("3.0 s unexpected", md)      # t(299) -> t(302)
        self.assertIn("Definitions", md)

    def test_ethernet_venue_windows_come_from_gateway_probe_not_ssid(self):
        # cashud's wifi.on_tollgate_ap is SSID-based and reads False all run on
        # a wired client; the gateway advertisement probe is the truth there.
        s = status_log(600, renewals_at=range(60, 600, 40))
        for i, row in enumerate(s):
            row["wifi"]["on_tollgate_ap"] = False          # wired: never "on AP" by SSID
            row["gateway_up"] = not (200 <= i <= 230)     # gateway silent for a window
        r = run(probe_log(600, fails=range(200, 226)), s)
        self.assertEqual(r["off_ap_source"], "gateway :2121 advertisement")
        self.assertEqual(len(r["off_ap_windows"]), 1)
        self.assertEqual(r["downtime_seconds_unexpected"], 0.0)
        self.assertEqual(r["verdict"], "PASS")

    def test_without_gateway_probe_the_ssid_flag_is_used(self):
        s = status_log(600, renewals_at=range(60, 600, 40), off_ap=(200, 230))
        r = run(probe_log(600, fails=range(200, 226)), s)
        self.assertEqual(r["off_ap_source"], "cashud wifi.on_tollgate_ap")
        self.assertEqual(r["downtime_seconds_unexpected"], 0.0)

    def test_too_few_probes_is_inconclusive(self):
        r = run(probe_log(1), [])
        self.assertEqual(r["verdict"], "INCONCLUSIVE")


if __name__ == "__main__":
    unittest.main()
