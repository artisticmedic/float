import importlib.util
from pathlib import Path
import unittest

module_path = Path(__file__).parents[1] / "summarize-performance.py"
spec = importlib.util.spec_from_file_location("performance_summary", module_path)
summary = importlib.util.module_from_spec(spec)
spec.loader.exec_module(summary)


class PerformanceSummaryTests(unittest.TestCase):
    def test_baseline_opening_and_in_path_attribution(self):
        result = summary.parse_log([
            "17:00:00.000 summon reached — source=Finder",
            "17:00:00.700 lane attribution — elapsed=700ms",
            "17:00:00.800 overlay shown — source=Finder",
        ])
        self.assertAlmostEqual(result.sources["Finder"][0], 800.0)
        self.assertEqual(result.stages["Lane attribution"].completed, [700.0])
        self.assertEqual(result.presented, 1)

    def test_abandoned_request_does_not_pair_with_new_show(self):
        result = summary.parse_log([
            "17:00:00.000 summon reached — request=A source=Finder",
            "17:00:00.050 summon reached — request=B source=Chrome",
            "17:00:00.100 overlay show skipped — request=A",
            "17:00:00.200 overlay shown — request=B source=Chrome",
        ])
        self.assertAlmostEqual(result.sources["Chrome"][0], 150.0)
        self.assertEqual(result.abandoned, 1)
        self.assertEqual(result.pending, 0)

    def test_enumerations_and_cancelled_samples_are_separate(self):
        result = summary.parse_log([
            "enumerate — scope=fleet pids=4 elapsed=40ms",
            "enumerate — scope=pid pids=1 elapsed=3ms",
            "enumerate — pids=8 elapsed=50ms",
            "thumbnail pass finished — elapsed=250ms",
            "thumbnail pass cancelled — elapsed=300ms",
            "thumbnail pass failed — elapsed=400ms",
            "capture pass skipped — Screen Recording not granted",
            "lane attribution cancelled — elapsed=600ms",
            "lane attribution unavailable — elapsed=3000ms",
        ])
        self.assertEqual(result.stages["Fleet AX enumeration"].completed, [40.0])
        self.assertEqual(result.unscoped, 1)
        capture = result.stages["Capture pass"]
        self.assertEqual((capture.completed, capture.cancelled, capture.failed, capture.skipped), ([250.0], 1, 1, 1))
        self.assertEqual(result.stages["Lane attribution"].cancelled, 1)
        self.assertEqual(result.stages["Lane attribution"].failed, 1)

    def test_process_restarts_and_midnight(self):
        result = summary.parse_log([
            "23:59:59.900 Flotilla[1:a] summon reached — source=Finder",
            "00:00:00.100 Flotilla[2:a] overlay shown — source=Finder",
            "00:00:00.200 Flotilla[1:a] overlay shown — source=Finder",
        ])
        self.assertAlmostEqual(result.sources["Finder"][0], 300.0)
        self.assertEqual(result.unpaired, 1)

    def test_percentiles_have_known_values(self):
        self.assertEqual(summary.percentiles([10, 20, 30, 40]), (25.0, 40, 40))


if __name__ == "__main__":
    unittest.main()
