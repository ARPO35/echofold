"""CER/WER 聚合以可评分样本的参考单位加权，缺失输出不补零。"""

import json
from pathlib import Path
import tempfile
import unittest

from echofold_benchmark.evaluate import score
from echofold_benchmark.manifest import freeze_manifest


class MetricAggregationTests(unittest.TestCase):
    def test_nonempty_error_rates_aggregate_and_missing_hypothesis_stays_missing(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            audio_dir = root / "audio"
            audio_dir.mkdir()
            rows = []
            for sample_id, reference in (
                ("short", "你好"),
                ("mixed", "hi 世界"),
                ("missing", "参考文字"),
                ("null", "另一份参考"),
                ("omitted", "未返回的参考"),
                ("empty", "空"),
            ):
                filename = f"{sample_id}.wav"
                (audio_dir / filename).write_bytes(sample_id.encode("utf-8"))
                rows.append(
                    {
                        "sampleId": sample_id,
                        "category": "zh-en-mix",
                        "text": reference,
                        "language": "mixed",
                        "file": filename,
                        "speaker": "speaker-1",
                        "accent": "普通话",
                        "source": "测试内生成",
                        "license": "CC0-1.0",
                    }
                )
            reference_path = root / "reference.json"
            reference_path.write_text(
                json.dumps(rows, ensure_ascii=False), encoding="utf-8"
            )
            manifest_path = root / "manifest.json"
            freeze_manifest(
                audio_dir=audio_dir,
                reference=reference_path,
                out=manifest_path,
                dataset_id="metric-aggregation",
                revision="r1",
                split="pilot",
                probe=False,
                generated_at="2026-11-16T00:00:00Z",
            )
            system_path = root / "system.json"
            system_path.write_text(
                json.dumps(
                    {
                        "device": {"deviceId": "device-1"},
                        "results": [
                            {"sampleId": "short", "hypothesis": "你坏"},
                            {"sampleId": "mixed", "hypothesis": "hi 地球"},
                            {"sampleId": "missing"},
                            {"sampleId": "null", "hypothesis": None},
                            {"sampleId": "empty", "hypothesis": ""},
                        ],
                    },
                    ensure_ascii=False,
                ),
                encoding="utf-8",
            )

            result = score(manifest_path=manifest_path, system_paths=[system_path])

            device = result["devices"][0]
            overall = device["overall"]
            self.assertEqual(overall["sampleCount"], 6)
            self.assertEqual(overall["scoredCount"], 3)
            self.assertEqual(overall["missingCount"], 3)
            self.assertEqual(overall["cerEdits"], 4)
            self.assertEqual(overall["cerRefUnits"], 7)
            self.assertAlmostEqual(overall["cer"], 4 / 7)
            self.assertEqual(overall["werEdits"], 3)
            self.assertEqual(overall["werRefUnits"], 4)
            self.assertEqual(overall["wer"], 0.75)
            self.assertEqual(device["categories"]["zh-en-mix"]["missingCount"], 3)
            samples = {sample["sampleId"]: sample for sample in device["samples"]}
            for sample_id in ("missing", "null", "omitted"):
                with self.subTest(sample_id=sample_id):
                    sample = samples[sample_id]
                    self.assertIsNone(sample["hypothesis"])
                    self.assertIn("hypothesis", sample["missingFields"])
                    for metric in ("cer", "wer"):
                        self.assertIsNone(sample[metric]["rate"])
                        self.assertEqual(sample[metric]["status"], "missing-hypothesis")
            self.assertEqual(samples["empty"]["cer"]["rate"], 1.0)
            self.assertEqual(samples["empty"]["wer"]["rate"], 1.0)

            system_path.write_text(
                json.dumps({"device": {"deviceId": "device-1"}, "results": []}),
                encoding="utf-8",
            )
            empty_overall = score(
                manifest_path=manifest_path, system_paths=[system_path]
            )["devices"][0]["overall"]
            self.assertEqual(empty_overall["sampleCount"], 6)
            self.assertEqual(empty_overall["scoredCount"], 0)
            self.assertEqual(empty_overall["missingCount"], 6)
            self.assertIsNone(empty_overall["cer"])
            self.assertIsNone(empty_overall["wer"])

    def test_silence_insertions_contribute_to_corpus_errors(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            audio_dir = root / "audio"
            audio_dir.mkdir()
            rows = []
            for sample_id, reference, category in (
                ("speech", "hello world", "zh-en-mix"),
                ("silence", "", "silence"),
            ):
                filename = f"{sample_id}.wav"
                (audio_dir / filename).write_bytes(sample_id.encode("utf-8"))
                rows.append(
                    {
                        "sampleId": sample_id,
                        "category": category,
                        "text": reference,
                        "language": "en",
                        "file": filename,
                        "speaker": "speaker-1",
                        "accent": "测试口音",
                        "source": "测试内生成",
                        "license": "CC0-1.0",
                    }
                )
            reference_path = root / "reference.json"
            reference_path.write_text(json.dumps(rows), encoding="utf-8")
            manifest_path = root / "manifest.json"
            freeze_manifest(
                audio_dir=audio_dir,
                reference=reference_path,
                out=manifest_path,
                dataset_id="silence-aggregation",
                revision="r1",
                split="pilot",
                probe=False,
            )
            for hypothesis in ("", "extra word"):
                with self.subTest(hypothesis=hypothesis):
                    system_path = root / "system.json"
                    system_path.write_text(
                        json.dumps(
                            {
                                "device": {"deviceId": "device-1"},
                                "results": [
                                    {"sampleId": "speech", "hypothesis": "hello world"},
                                    {"sampleId": "silence", "hypothesis": hypothesis},
                                ],
                            }
                        ),
                        encoding="utf-8",
                    )
                    device = score(
                        manifest_path=manifest_path, system_paths=[system_path]
                    )["devices"][0]
                    overall = device["overall"]
                    silence = device["samples"][1]
                    undefined = int(bool(hypothesis))
                    for metric, units, edits in (
                        ("cer", 10, len(hypothesis.replace(" ", ""))),
                        ("wer", 2, len(hypothesis.split())),
                    ):
                        self.assertEqual(overall[f"{metric}RefUnits"], units)
                        self.assertEqual(overall[f"{metric}Edits"], edits)
                        self.assertEqual(overall[metric], edits / units)
                        self.assertEqual(overall[f"{metric}UndefinedCount"], undefined)
                        self.assertEqual(silence[metric]["insertions"], edits)
                        self.assertEqual(silence[metric]["rate"], None if hypothesis else 0.0)
                        category = device["categories"]["silence"]
                        self.assertEqual(category[f"{metric}Edits"], edits)
                        self.assertIsNone(category[metric])


if __name__ == "__main__":
    unittest.main()
