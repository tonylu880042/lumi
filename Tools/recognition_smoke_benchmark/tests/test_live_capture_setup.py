import json
import pathlib
import tempfile
import unittest

from Tools.recognition_smoke_benchmark import live_capture_setup


class LiveCaptureSetupTests(unittest.TestCase):
    def test_duplicate_labels_show_local_enrollment_dates_without_member_ids(self):
        people = [("private-new", 3, "Tony"), ("private-other", 3, "Cheryl"),
                  ("private-old", 3, "Tony"), ("private-fourth", 3, "Angela")]
        times = {"private-new": 1790055323.214998,
                 "private-old": 1787627058.160947}
        lines = live_capture_setup.participant_display_lines(people, times)
        self.assertIn("2026-09-22 13:35", lines[0])
        self.assertIn("2026-08-25 11:04", lines[2])
        self.assertNotIn("private-new", "\n".join(lines))
        self.assertTrue(live_capture_setup.has_duplicate_labels(people))

    def test_assignment_is_explicit_and_unique(self):
        people = [(f"private-{n}", 3, f"Local {n}") for n in range(4)]
        self.assertEqual(live_capture_setup.assign_tokens(people, [3, 1, 4, 2]),
                         {"P01": "private-2", "P02": "private-0",
                          "P03": "private-3", "P04": "private-1"})
        with self.assertRaises(ValueError):
            live_capture_setup.assign_tokens(people, [1, 1, 3, 4])

    def test_local_map_is_private_and_bound_to_gallery(self):
        people = [(f"private-{n}", 3, None) for n in range(4)]
        with tempfile.TemporaryDirectory() as root:
            path = pathlib.Path(root) / "map.json"
            token_map = live_capture_setup.assign_tokens(people, [1, 2, 3, 4])
            live_capture_setup.save_local_map(path, token_map)
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(live_capture_setup.load_local_map(path, people), token_map)
            with self.assertRaises(FileExistsError):
                live_capture_setup.save_local_map(path, token_map)
            path.write_text(json.dumps({"schemaVersion": 1, "tokens": token_map}))
            with self.assertRaises(ValueError):
                live_capture_setup.load_local_map(
                    path, [("different-member", 3, None), *people[1:]])


if __name__ == "__main__":
    unittest.main()
