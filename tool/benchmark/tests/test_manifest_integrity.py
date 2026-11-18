"""冻结转写完整性的消费者契约：整体自哈希不能代替逐样本校验。"""

import json
from pathlib import Path
import tempfile
import unittest

from echofold_benchmark.errors import ManifestError
from echofold_benchmark.evaluate import score
from echofold_benchmark.manifest import FreezeResult, freeze_manifest, load_manifest
from echofold_benchmark.util import hash_excluding


class ManifestIntegrityTests(unittest.TestCase):
    def _freeze_reference(
        self, root: Path, reference: str, *, category: str = "zh-en-mix"
    ) -> FreezeResult:
        audio_dir = root / "audio"
        audio_dir.mkdir()
        (audio_dir / "sample.wav").write_bytes(b"benchmark-input")
        reference_path = root / "reference.json"
        reference_path.write_text(
            json.dumps(
                [
                    {
                        "sampleId": "sample-1",
                        "category": category,
                        "text": reference,
                        "language": "mixed",
                        "file": "sample.wav",
                        "speaker": "speaker-1",
                        "accent": "普通话",
                        "source": "测试内生成",
                        "license": "CC0-1.0",
                    }
                ],
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )
        return freeze_manifest(
            audio_dir=audio_dir,
            reference=reference_path,
            out=root / "manifest.json",
            dataset_id="reference-integrity",
            revision="r1",
            split="pilot",
            probe=False,
            generated_at="2026-11-16T00:00:00Z",
        )

    def test_score_rejects_reference_mismatch_despite_valid_manifest_hash(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            frozen = self._freeze_reference(root, "中文 Ａ Café")
            manifest_path = frozen.manifest_path
            system_path = root / "system.json"
            system_path.write_text(
                json.dumps(
                    {
                        "device": {"deviceId": "device-1"},
                        "results": [{"sampleId": "sample-1", "hypothesis": "中文 Ａ Café"}],
                    },
                    ensure_ascii=False,
                ),
                encoding="utf-8",
            )
            system_before = system_path.read_bytes()
            frozen.manifest["samples"][0]["reference"] = "另一份转写"
            frozen.manifest["manifestSha256"] = hash_excluding(
                frozen.manifest, "manifestSha256"
            )
            manifest_path.write_text(
                json.dumps(frozen.manifest, ensure_ascii=False), encoding="utf-8"
            )
            manifest_before = manifest_path.read_bytes()

            with self.assertRaisesRegex(
                ManifestError, "sample-1.*referenceSha256.*不一致"
            ):
                score(manifest_path=manifest_path, system_paths=[system_path])

            self.assertEqual(manifest_path.read_bytes(), manifest_before)
            self.assertEqual(system_path.read_bytes(), system_before)

    def test_load_rejects_tampering_without_recomputed_manifest_hash(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            frozen = self._freeze_reference(Path(directory), "原始转写")
            frozen.manifest["samples"][0]["reference"] = "修改转写"
            frozen.manifest_path.write_text(
                json.dumps(frozen.manifest, ensure_ascii=False), encoding="utf-8"
            )

            with self.assertRaisesRegex(ManifestError, "哈希不一致"):
                load_manifest(frozen.manifest_path)

    def test_load_accepts_raw_unicode_and_explicit_silence_reference(self) -> None:
        for reference, category in (
            ("  中文 Ａ Cafe\u0301\n", "zh-en-mix"),
            ("", "silence"),
        ):
            with self.subTest(reference=reference), tempfile.TemporaryDirectory() as directory:
                frozen = self._freeze_reference(Path(directory), reference, category=category)

                loaded = load_manifest(frozen.manifest_path)

                self.assertEqual(loaded, frozen.manifest)
                self.assertEqual(loaded["samples"][0]["reference"], reference)

    def test_load_rejects_changes_even_when_nfkc_text_is_equivalent(self) -> None:
        for original, changed in (
            ("中文 Ａ Café", "中文 A Café"),
            ("中文 Cafe\u0301", "中文 Café"),
        ):
            with self.subTest(original=original), tempfile.TemporaryDirectory() as directory:
                frozen = self._freeze_reference(Path(directory), original)
                frozen.manifest["samples"][0]["reference"] = changed
                frozen.manifest["manifestSha256"] = hash_excluding(
                    frozen.manifest, "manifestSha256"
                )
                frozen.manifest_path.write_text(
                    json.dumps(frozen.manifest, ensure_ascii=False), encoding="utf-8"
                )

                with self.assertRaisesRegex(
                    ManifestError, "sample-1.*referenceSha256.*不一致"
                ):
                    load_manifest(frozen.manifest_path)

    def test_load_rejects_missing_or_non_string_reference_as_silence(self) -> None:
        for invalid in ("missing", None, 0, [], {}):
            with self.subTest(reference=invalid), tempfile.TemporaryDirectory() as directory:
                frozen = self._freeze_reference(Path(directory), "", category="silence")
                if invalid == "missing":
                    del frozen.manifest["samples"][0]["reference"]
                else:
                    frozen.manifest["samples"][0]["reference"] = invalid
                frozen.manifest["manifestSha256"] = hash_excluding(
                    frozen.manifest, "manifestSha256"
                )
                frozen.manifest_path.write_text(
                    json.dumps(frozen.manifest, ensure_ascii=False), encoding="utf-8"
                )

                with self.assertRaisesRegex(
                    ManifestError, "sample-1.*reference.*必须是字符串"
                ):
                    load_manifest(frozen.manifest_path)

    def test_load_rejects_inconsistent_dataset_scope(self) -> None:
        for field, value in (
            ("sampleCount", 0),
            ("categoryOrder", ["silence"]),
            ("categoryOrder", ["zh-en-mix", "zh-en-mix"]),
            ("categoryCounts", {"zh-en-mix": 0}),
        ):
            with self.subTest(field=field, value=value), tempfile.TemporaryDirectory() as directory:
                frozen = self._freeze_reference(Path(directory), "参考转写")
                frozen.manifest["dataset"][field] = value
                frozen.manifest["manifestSha256"] = hash_excluding(
                    frozen.manifest, "manifestSha256"
                )
                frozen.manifest_path.write_text(
                    json.dumps(frozen.manifest, ensure_ascii=False), encoding="utf-8"
                )

                with self.assertRaisesRegex(ManifestError, field):
                    load_manifest(frozen.manifest_path)

    def test_load_rejects_empty_reference_outside_silence(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            frozen = self._freeze_reference(Path(directory), "", category="silence")
            frozen.manifest["samples"][0]["category"] = "zh-en-mix"
            frozen.manifest["dataset"]["categoryCounts"]["silence"] = 0
            frozen.manifest["dataset"]["categoryCounts"]["zh-en-mix"] = 1
            frozen.manifest["manifestSha256"] = hash_excluding(
                frozen.manifest, "manifestSha256"
            )
            frozen.manifest_path.write_text(
                json.dumps(frozen.manifest), encoding="utf-8"
            )

            with self.assertRaisesRegex(ManifestError, "sample-1.*silence"):
                load_manifest(frozen.manifest_path)


if __name__ == "__main__":
    unittest.main()
