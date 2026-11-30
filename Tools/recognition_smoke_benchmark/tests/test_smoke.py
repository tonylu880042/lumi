import pathlib
import sqlite3
import struct
import tempfile
import unittest

from Tools.recognition_smoke_benchmark import benchmark


class SmokeBenchmarkTests(unittest.TestCase):
    def make_gallery(self, root):
        path = pathlib.Path(root) / "gallery.sqlite"
        db = sqlite3.connect(path)
        db.execute("CREATE TABLE face_embeddings (id INTEGER PRIMARY KEY, member_id TEXT, model_version TEXT, embedding BLOB, created_at REAL)")
        def add(member, vector):
            db.execute("INSERT INTO face_embeddings(member_id, model_version, embedding, created_at) VALUES(?,?,?,?)", (member, benchmark.MODEL_VERSION, struct.pack("<128f", *vector), 1.0))
        a = [1.0, 0.0] + [0.0] * 126
        a2 = [0.8, 0.6] + [0.0] * 126
        b = [0.0, 1.0] + [0.0] * 126
        b2 = [0.0, 0.8, 0.6] + [0.0] * 125
        add("private-A", a)
        add("private-A", a2)
        add("private-B", b)
        add("private-B", b2)
        db.commit()
        db.close()
        return path

    def test_read_and_leave_one_out_never_self_matches_or_exports_ids(self):
        with tempfile.TemporaryDirectory() as root:
            source = self.make_gallery(root)
            result = benchmark.analyze(source)
            self.assertEqual(result["benchmarkLevel"], 1)
            self.assertEqual(result["identityCount"], 2)
            self.assertEqual(result["sampleCount"], 4)
            self.assertEqual(result["genuineDistribution"]["count"], 2)
            self.assertEqual(result["impostorDistribution"]["count"], 4)
            self.assertEqual(len(result["leaveOneOut"]), 4)
            self.assertTrue(all(row["sampleClass"] == "ENROLLMENT_CROSS_SAMPLE" for row in result["leaveOneOut"]))
            self.assertTrue(all(row["gallerySampleCount"] == 3 for row in result["leaveOneOut"]))
            self.assertTrue(all(row["top1Score"] < 1 for row in result["leaveOneOut"]))
            self.assertEqual(result["distinctEmbeddingCount"], 4)
            self.assertNotIn("private-A", str(result))
            self.assertNotIn("private-B", str(result))
            out = pathlib.Path(root) / "out"
            benchmark.write_outputs(result, out)
            for path in out.iterdir():
                self.assertNotIn("private-A", path.read_text())
                self.assertNotIn("private-B", path.read_text())

    def test_single_sample_identity_has_no_genuine_or_loo_claim(self):
        with tempfile.TemporaryDirectory() as root:
            source = self.make_gallery(root)
            db = sqlite3.connect(source)
            db.execute("DELETE FROM face_embeddings WHERE id = 2")
            db.commit()
            db.close()
            result = benchmark.analyze(source)
            self.assertEqual(result["genuineDistribution"]["count"], 1)
            self.assertEqual(len(result["leaveOneOut"]), 2)
            self.assertEqual(result["samplesPerIdentity"], {"P01": 1, "P02": 2} if result["samplesPerIdentity"]["P01"] == 1 else {"P01": 2, "P02": 1})

    def test_rejects_invalid_blob_and_never_changes_source(self):
        with tempfile.TemporaryDirectory() as root:
            source = self.make_gallery(root)
            before = source.read_bytes()
            db = sqlite3.connect(source)
            db.execute("UPDATE face_embeddings SET embedding = x'00' WHERE id = 1")
            db.commit()
            db.close()
            invalid = source.read_bytes()
            with self.assertRaises(ValueError):
                benchmark.analyze(source)
            self.assertEqual(source.read_bytes(), invalid)
            self.assertNotEqual(before, invalid)

    def test_duplicate_embedding_is_excluded_from_cross_sample_evidence(self):
        with tempfile.TemporaryDirectory() as root:
            source = self.make_gallery(root)
            db = sqlite3.connect(source)
            db.execute("UPDATE face_embeddings SET embedding=(SELECT embedding FROM face_embeddings WHERE id=1) WHERE id=2")
            db.commit()
            db.close()
            result = benchmark.analyze(source)
            self.assertEqual(result["excludedSelfMatchPairCount"], 1)
            self.assertEqual(result["excludedSelfMatchQueryCount"], 2)
            self.assertEqual(result["genuineDistribution"]["count"], 1)
            self.assertEqual(len(result["leaveOneOut"]), 2)


if __name__ == "__main__":
    unittest.main()
