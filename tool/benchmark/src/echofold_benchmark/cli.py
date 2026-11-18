"""命令行入口：只做参数解析、错误到退出码的映射与报告写出。

评分、输入读取与报告文本沿用 ``evaluate.score``（内部使用 load_manifest、
load_preregistration、load_runs）和 ``report.build_report``，本模块不复制规则。
任何输入错误都转成非零退出码，且不会创建或覆盖 ``--output``。
"""

from __future__ import annotations

import argparse
import sys
import tempfile
from pathlib import Path
from typing import Sequence

from .errors import BenchmarkError
from .evaluate import score
from .report import build_report
from .util import write_json, write_text_atomic

EXIT_OK = 0
EXIT_INPUT_ERROR = 2


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="echofold-benchmark",
        description="Echofold ASR/重识别基准：冻结 manifest、逐设备评分并生成报告。",
    )
    subparsers = parser.add_subparsers(dest="command", metavar="COMMAND")
    evaluate = subparsers.add_parser(
        "evaluate",
        help="对一份运行结果评分并写出 Markdown 报告",
        description="读取冻结 manifest、预注册和运行结果，逐设备评分后写报告。",
        epilog=(
            "退出码：0 表示报告已写出（门槛结论见报告）；2 表示输入缺失、哈希不一致"
            "或结构非法，此时不创建也不覆盖报告。"
        ),
    )
    evaluate.add_argument(
        "--manifest",
        required=True,
        type=Path,
        metavar="PATH",
        help="冻结的 manifest JSON（自哈希与逐样本字段必须完整）",
    )
    evaluate.add_argument(
        "--prereg",
        required=True,
        type=Path,
        metavar="PATH",
        help="预注册 JSON；必须引用同一 manifest 哈希，否则拒绝评分",
    )
    evaluate.add_argument(
        "--results",
        required=True,
        type=Path,
        metavar="PATH",
        help="运行结果 JSON/JSONL（真机采集，或显式用 --fixture 标记的样例）",
    )
    evaluate.add_argument(
        "--output",
        required=True,
        type=Path,
        metavar="PATH",
        help="报告输出路径；只在全部校验与评分成功后原子写入",
    )
    evaluate.add_argument(
        "--fixture",
        action="store_true",
        help="声明输入是 fixture/sample：报告会标明其仅供工具验证，不代表设备实测",
    )
    evaluate.add_argument(
        "--generated-at",
        metavar="ISO8601",
        default=None,
        help="报告时间戳（默认当前 UTC），便于复现历史报告",
    )
    return parser


def _evaluate(args: argparse.Namespace) -> int:
    result = score(
        manifest_path=args.manifest,
        system_paths=[args.results],
        preregistration_path=args.prereg,
        generated_at=args.generated_at,
    )
    # 报告层只接受 score 文件；中间产物放临时目录，不在工作目录留下半成品。
    with tempfile.TemporaryDirectory(prefix="echofold-benchmark-") as directory:
        score_path = Path(directory) / "score.json"
        write_json(score_path, result)
        report = build_report(
            score_path=score_path,
            preregistration_path=args.prereg,
            generated_at=args.generated_at,
            data_source="fixture" if args.fixture else "device",
        )
    write_text_atomic(args.output, report)
    print(f"报告已写入：{args.output}（status={result['status']}，passed={result['passed']}）")
    return EXIT_OK


def main(argv: Sequence[str] | None = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)
    if args.command is None:
        parser.print_help(sys.stderr)
        return EXIT_INPUT_ERROR
    try:
        return _evaluate(args)
    except BenchmarkError as exc:
        print(f"错误：{exc}", file=sys.stderr)
        return exc.exit_code
    except OSError as exc:
        print(f"错误：文件读写失败：{exc}", file=sys.stderr)
        return EXIT_INPUT_ERROR


if __name__ == "__main__":
    raise SystemExit(main())