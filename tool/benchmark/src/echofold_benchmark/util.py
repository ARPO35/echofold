"""通用常量、规范化 JSON 与哈希工具。"""

from __future__ import annotations

import hashlib
import json
import os
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, TextIO

from .errors import ValidationError

SCHEMA_VERSION = 1
SCORER_NAME = "echofold-benchmark"
SCORER_VERSION = "0.1.0"
# 与 docs/evaluation.md 的类别表一致，顺序即报告顺序。
CATEGORY_ORDER = ("zh-clear", "zh-en-mix", "noise", "accent", "long-session", "silence")
LANGUAGES = ("zh", "en", "mixed")
SPLITS = ("pilot", "final")


def canonical_json(value: Any) -> str:
    """返回可复算的规范化 JSON 字符串。"""
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)


def sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def hash_excluding(obj: dict[str, Any], field: str) -> str:
    """对去掉自哈希字段后的对象计算 SHA-256。"""
    return sha256_text(canonical_json({key: value for key, value in obj.items() if key != field}))


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def normalize_timestamp(value: str | None) -> str:
    """接受 UTC ISO-8601 时间并统一成 ``YYYY-MM-DDTHH:MM:SSZ``。"""
    if value is None:
        return utc_now_iso()
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as exc:
        raise ValidationError(f"时间格式无效（需要 UTC ISO-8601）：{value}") from exc
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read_json(path: Path) -> Any:
    try:
        with path.open("r", encoding="utf-8") as handle:
            return json.load(handle)
    except FileNotFoundError as exc:
        raise ValidationError(f"文件不存在：{path}") from exc
    except json.JSONDecodeError as exc:
        raise ValidationError(f"JSON 解析失败：{path}: {exc}") from exc


def read_jsonl_objects(
    path: Path,
    *,
    error_type: type[Exception],
    parse_error: Callable[[int, json.JSONDecodeError], str],
    non_object_error: Callable[[int], str],
) -> list[dict[str, Any]]:
    """逐行读取 JSONL 对象：utf-8-sig、跳过空行、行号定位错误。"""
    rows: list[dict[str, Any]] = []
    with path.open("r", encoding="utf-8-sig") as handle:
        for line_number, line in enumerate(handle, start=1):
            if not line.strip():
                continue
            try:
                row = json.loads(line)
            except json.JSONDecodeError as exc:
                raise error_type(parse_error(line_number, exc)) from exc
            if not isinstance(row, dict):
                raise error_type(non_object_error(line_number))
            rows.append(row)
    return rows


def check_self_hash(
    obj: dict[str, Any],
    field: str,
    *,
    error_type: type[Exception],
    missing_message: str,
    mismatch_message: Callable[[str, str], str],
    validate_stored: Callable[[Any], bool] = lambda value: isinstance(value, str),
) -> str:
    """校验对象自哈希；缺失/非法与不一致的文案由调用方保持原契约。"""
    stored = obj.get(field)
    if not validate_stored(stored):
        raise error_type(missing_message)
    computed = hash_excluding(obj, field)
    if computed != stored:
        raise error_type(mismatch_message(stored, computed))
    return stored


def _atomic_write(path: Path, write: Callable[[TextIO], None]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            write(handle)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_path, path)
    finally:
        if tmp_path.exists():
            tmp_path.unlink()


def write_json(
    path: Path,
    value: Any,
    *,
    overwrite: bool = True,
    backup: bool = False,
) -> Path | None:
    """原子写入 JSON；可选保留旧文件备份，返回备份路径。"""
    backup_path: Path | None = None
    if path.exists():
        if not overwrite:
            raise ValidationError(f"拒绝覆盖已有文件：{path}（使用 --force 显式覆盖）")
        if backup:
            stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
            candidate = path.with_name(f"{path.name}.bak-{stamp}")
            index = 1
            while candidate.exists():
                candidate = path.with_name(f"{path.name}.bak-{stamp}-{index}")
                index += 1
            path.replace(candidate)
            backup_path = candidate
    write_text_atomic(path, json.dumps(value, ensure_ascii=False, indent=2, sort_keys=False) + "\n")
    return backup_path


def write_text_atomic(path: Path, content: str) -> None:
    _atomic_write(path, lambda handle: handle.write(content))
