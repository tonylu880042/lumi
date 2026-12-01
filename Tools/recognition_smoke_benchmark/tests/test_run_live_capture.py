import tempfile
import pathlib
import unittest

from Tools.recognition_smoke_benchmark import run_live_capture


class RunLiveCaptureTests(unittest.TestCase):
    def test_only_live_bundle_and_private_environment(self):
        mapping = {f"P{n:02}": f"private-{n}" for n in range(1, 5)}
        values = run_live_capture.launch_environment(
            mapping, "P01", 10, 12, "session-20261026010101000000")
        self.assertEqual(run_live_capture.BUNDLE_ID, "com.curves.lumi.live")
        self.assertEqual(values["DEVICECTL_CHILD_LUMI_VALIDATION_GROUND_TRUTH_TOKEN"],
                         "P01")
        self.assertEqual(values["DEVICECTL_CHILD_LUMI_VALIDATION_PLANNED_EVENTS"],
                         "10")
        self.assertEqual(values["DEVICECTL_CHILD_LUMI_LIVE_QUERY_TARGET_VALID_QUERIES"],
                         "10")
        self.assertTrue(all(key.startswith("DEVICECTL_CHILD_") for key in values))

    def test_session_manifest_has_no_member_ids(self):
        with tempfile.TemporaryDirectory() as root:
            path = pathlib.Path(root) / "sessions.json"
            run_live_capture.append_session(path, "session-100", "P01", 10)
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertNotIn("private-", path.read_text())


if __name__ == "__main__":
    unittest.main()
