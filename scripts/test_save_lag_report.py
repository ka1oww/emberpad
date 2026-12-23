"""Tests for scripts/save_lag_report.py, on summaries shaped as the stress test writes them.

    python3 -I scripts/test_save_lag_report.py
"""
import importlib.util
import json
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("save_lag_report", os.path.join(HERE, "save_lag_report.py"))
save_lag_report = importlib.util.module_from_spec(spec)
spec.loader.exec_module(save_lag_report)


def summary(save, p95=20.0, failed=None):
    metrics = {key: 1.0 for key, _, _ in save_lag_report.COLUMNS}
    metrics["penToInkP95Ms"] = p95
    checks = [{"name": "pen to ink is quick", "passed": failed is None, "detail": failed or "fine"},
              {"name": "no blips of landed ink", "passed": False, "detail": "one", "advisory": True}]
    return {"passed": failed is None, "device": {"maximumFramesPerSecond": 120},
            "tools": [{"tool": "sampler", "passed": True, "checks": [], "metrics": {}, "notes": []},
                      {"tool": "saveWhileWriting." + save, "passed": failed is None, "checks": checks, "metrics": metrics,
                       "notes": ["save 1: 80 ms", "began at 1"]}]}


class SaveLagReportTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.out = folder.name
        for n, save in enumerate(save_lag_report.RUNS, 1):
            os.mkdir(os.path.join(self.out, "run-%d-%s" % (n, save)))
            self.write(n, save, summary(save))

    def path(self, n, save):
        return os.path.join(self.out, "run-%d-%s" % (n, save), "summary.json")

    def write(self, n, save, content):
        with open(self.path(n, save), "w", encoding="utf-8") as file:
            json.dump(content, file)

    def test_six_good_runs_pass(self):
        text, passed = save_lag_report.report(self.out)
        self.assertTrue(passed, text)
        self.assertIn("**Result: PASS**", text)
        self.assertIn("- Run 1, save 1: 80 ms", text)
        self.assertIn("Save on, all three runs: 3 strokes", text)
        self.assertNotIn("not the save's doing", text)

    def test_a_run_with_no_summary_fails(self):
        os.remove(self.path(3, "on"))
        text, passed = save_lag_report.report(self.out)
        self.assertFalse(passed)
        self.assertIn("DID NOT FINISH", text)

    def test_a_run_whose_writing_never_finished_fails_though_its_summary_says_it_passed(self):
        for tools in ([], summary("on")["tools"][:1]):
            self.write(1, "on", {"passed": True, "device": {"maximumFramesPerSecond": 120}, "tools": tools})
            text, passed = save_lag_report.report(self.out)
            self.assertFalse(passed)
            self.assertIn("DID NOT FINISH", text)

    def test_a_run_made_with_the_other_setting_fails(self):
        self.write(1, "on", summary("off"))
        self.assertFalse(save_lag_report.report(self.out)[1])

    def test_a_failed_check_fails_and_is_named(self):
        self.write(2, "off", summary("off", failed="p95 70 ms"))
        text, passed = save_lag_report.report(self.out)
        self.assertFalse(passed)
        self.assertIn("not the save's doing", text)
        self.assertIn("Run 2 (save off) failed: pen to ink is quick: p95 70 ms", text)

    def test_a_slower_pen_with_the_save_on_fails(self):
        for n in (1, 3):
            self.write(n, "on", summary("on", p95=29.0))
        self.assertFalse(save_lag_report.report(self.out)[1])
        self.write(3, "on", summary("on", p95=28.0))
        self.assertTrue(save_lag_report.report(self.out)[1], "within one display frame")


if __name__ == "__main__":
    unittest.main()
