"""CLI 契约：成功只写报告，任何输入错误都非零退出且不触碰输出文件。"""

import io
import json
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
import tempfile
import unittest

from echofold_benchmark.cli import main
from echofold_benchmark.errors import ReportError
from echofold_benchmark.manifest import freeze_manifest
from echofold_benchmark.prereg import create_preregistration
from echofold_benchmark.report import build_report

SAMPLE_ID = "mix-0001"
DEVICE_ID = "fixture-device"
REFERENCE_TEXT = "打开 SQLite 数据库"


def _fixture_inputs(root: Path) -> dict[str, Path]:
    """用临时目录生成真实结构的 manifest/预注册/运行结果（fixture 标记用）。"""

    audio_dir = root / "audio"
    audio_dir.mkdir()
    (audio_dir / f"{SAMPLE_ID}.wav").write_bytes(b"fixture-audio-bytes")

    reference_path = root / "reference.json"
    reference_path.write_text(
        json.dumps(
            [
                {
                    "sampleId": SAMPLE_ID,
                    "category": "zh-en-mix",
                    "language": "mixed",
                    "file": f"{SAMPLE_ID}.wav",
                    "text": REFERENCE_TEXT,
                    "speaker": "fixture",
                    "accent": "putonghua",
                    "source": "fixture",
                    "license": "fixture-only",
                }
            ],
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )
    manifest_path = root / "manifest.json"
    frozen = freeze_manifest(
        audio_dir=audio_dir,
        reference=reference_path,
        out=manifest_path,
        dataset_id="fixture-dataset",
        revision="fixture-r1",
        split="pilot",
        probe=False,
        generated_at="2026-11-18T00:00:00Z",
    )

    config_path = root / "prereg-config.json"
    config_path.write_text(
        json.dumps(
            {
                "schemaVersion": 1,
                "decisionId": "fixture-decision",
                "devices": [
                    {
                        "deviceId": DEVICE_ID,
                        "model": "fixture",
                        "soc": "fixture",
                        "ramGb": 4,
                        "thresholds": {
                            "cerMaxByCategory": {"zh-en-mix": 0.2},
                            "werMaxByCategory": {"zh-en-mix": 0.2},
                            "rtfMax": 0.5,
                            "p95AsrLagMsMax": 5000,
                        },
                    }
                ],
            },
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )
    prereg_path = root / "prereg.json"
    create_preregistration(
        manifest_path=manifest_path,
        config_path=config_path,
        out=prereg_path,
        generated_at="2026-11-18T00:00:00Z",
    )

    results_path = root / "results.json"
    results_path.write_text(
        json.dumps(
            {
                "manifestSha256": frozen.manifest["manifestSha256"],
                "referenceRevision": "fixture-r1",
                "device": {
                    "deviceId": DEVICE_ID,
                    "model": "fixture",
                    "soc": "fixture",
                    "ramGb": 4,
                },
                "model": {
                    "file": "fixture-model.bin",
                    "source": "fixture",
                    "revision": "fixture",
                    "sha256": "0" * 64,
                },
                "run": {"window": "fixture"},
                "results": [
                    {
                        "sampleId": SAMPLE_ID,
                        "hypothesis": REFERENCE_TEXT,
                        "asrLagMs": 1200,
                        "partialLatencyMs": 400,
                        "rtf": 0.25,
                        "gapIntervals": [],
                        "failed": False,
                    }
                ],
            },
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )
    return {
        "manifest": manifest_path,
        "prereg": prereg_path,
        "results": results_path,
    }


def _run_cli(argv: list[str]) -> tuple[int, str, str]:
    stdout = io.StringIO()
    stderr = io.StringIO()
    with redirect_stdout(stdout), redirect_stderr(stderr):
        code = main(argv)
    return code, stdout.getvalue(), stderr.getvalue()


class CliContractTests(unittest.TestCase):
    def _evaluate_argv(self, inputs: dict[str, Path], output: Path, *extra: str) -> list[str]:
        return [
            "evaluate",
            "--manifest",
            str(inputs["manifest"]),
            "--prereg",
            str(inputs["prereg"]),
            "--results",
            str(inputs["results"]),
            "--output",
            str(output),
            *extra,
        ]

    def test_evaluate_help_lists_all_required_options(self) -> None:
        stdout = io.StringIO()
        with redirect_stdout(stdout), self.assertRaises(SystemExit) as context:
            main(["evaluate", "--help"])
        self.assertEqual(context.exception.code, 0)
        helped = stdout.getvalue()
        for option in ("--manifest", "--prereg", "--results", "--output"):
            with self.subTest(option=option):
                self.assertIn(option, helped)

    def test_evaluate_writes_report_only_after_success(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            inputs = _fixture_inputs(root)
            output = root / "report.md"

            code, stdout, stderr = _run_cli(self._evaluate_argv(inputs, output))

            self.assertEqual(code, 0, stderr)
            self.assertEqual(stderr, "")
            self.assertIn("报告已写入", stdout)
            report = output.read_text(encoding="utf-8")
            self.assertIn("# ASR / 重识别基准报告", report)
            self.assertIn("> 数据来源：**device**", report)
            self.assertIn("## 3. 本项目实测", report)
            self.assertIn(DEVICE_ID, report)

    def test_fixture_marker_is_stated_in_report(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            inputs = _fixture_inputs(root)
            output = root / "report.md"

            code, _, stderr = _run_cli(
                self._evaluate_argv(inputs, output, "--fixture")
            )

            self.assertEqual(code, 0, stderr)
            report = output.read_text(encoding="utf-8")
            self.assertIn("> 数据来源：**fixture**", report)
            self.assertIn("## 3. 输入运行结果（fixture，非实测）", report)
            self.assertNotIn("## 3. 本项目实测", report)

    def test_missing_manifest_keeps_existing_output_untouched(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            inputs = _fixture_inputs(root)
            inputs["manifest"] = root / "absent-manifest.json"
            output = root / "report.md"
            output.write_text("上一份通过报告", encoding="utf-8")

            code, stdout, stderr = _run_cli(self._evaluate_argv(inputs, output))

            self.assertEqual(code, 2)
            self.assertEqual(stdout, "")
            self.assertIn("文件不存在", stderr)
            self.assertNotIn("Traceback", stderr)
            self.assertEqual(output.read_text(encoding="utf-8"), "上一份通过报告")
            self.assertEqual(list(root.glob(".report.md.*")), [])

    def test_tampered_manifest_hash_is_rejected_without_creating_output(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            inputs = _fixture_inputs(root)
            manifest = json.loads(inputs["manifest"].read_text(encoding="utf-8"))
            manifest["dataset"]["revision"] = "tampered-r2"
            inputs["manifest"].write_text(
                json.dumps(manifest, ensure_ascii=False), encoding="utf-8"
            )
            output = root / "report.md"

            code, _, stderr = _run_cli(self._evaluate_argv(inputs, output))

            self.assertEqual(code, 2)
            self.assertIn("哈希不一致", stderr)
            self.assertFalse(output.exists())

    def test_tampered_preregistration_hash_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            inputs = _fixture_inputs(root)
            preregistration = json.loads(inputs["prereg"].read_text(encoding="utf-8"))
            preregistration["decisionId"] = "tampered"
            inputs["prereg"].write_text(
                json.dumps(preregistration, ensure_ascii=False), encoding="utf-8"
            )
            output = root / "report.md"

            code, _, stderr = _run_cli(self._evaluate_argv(inputs, output))

            self.assertEqual(code, 2)
            self.assertIn("自哈希不一致", stderr)
            self.assertFalse(output.exists())

    def test_missing_results_file_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            inputs = _fixture_inputs(root)
            inputs["results"] = root / "absent-results.json"
            output = root / "report.md"

            code, _, stderr = _run_cli(self._evaluate_argv(inputs, output))

            self.assertEqual(code, 2)
            self.assertIn("系统输出不存在", stderr)
            self.assertFalse(output.exists())

    def test_malformed_results_structure_is_rejected(self) -> None:
        for payload in ([], {"results": []}, {"results": [], "device": {}}):
            with self.subTest(payload=payload), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                inputs = _fixture_inputs(root)
                inputs["results"].write_text(
                    json.dumps(payload, ensure_ascii=False), encoding="utf-8"
                )
                output = root / "report.md"

                code, _, stderr = _run_cli(self._evaluate_argv(inputs, output))

                self.assertEqual(code, 2)
                self.assertIn("错误：", stderr)
                self.assertFalse(output.exists())

    def test_missing_required_option_exits_with_usage_error(self) -> None:
        stdout = io.StringIO()
        stderr = io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            with self.assertRaises(SystemExit) as context:
                main(["evaluate", "--manifest", "manifest.json"])
        self.assertEqual(context.exception.code, 2)
        self.assertIn("required", stderr.getvalue())

    def test_no_subcommand_prints_help_and_fails(self) -> None:
        code, stdout, stderr = _run_cli([])
        self.assertEqual(code, 2)
        self.assertEqual(stdout, "")
        self.assertIn("evaluate", stderr)

    def test_unknown_data_source_is_rejected_by_report(self) -> None:
        with self.assertRaisesRegex(ReportError, "数据来源标记非法"):
            build_report(score_path=Path("unused.json"), data_source="unknown")


if __name__ == "__main__":
    unittest.main()