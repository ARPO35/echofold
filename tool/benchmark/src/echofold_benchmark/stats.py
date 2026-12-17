"""分位数与延迟统计：nearest-rank p50/p95；无样本返回 None 而不是 0。"""

from __future__ import annotations

import math
from typing import Iterable, Sequence


def _percentile_sorted(ordered: Sequence[float], quantile: float) -> float | None:
    if not ordered:
        return None
    if not 0 < quantile <= 1:
        raise ValueError("quantile 必须在 (0, 1] 内")
    return ordered[max(0, math.ceil(quantile * len(ordered)) - 1)]


def percentile(values: Iterable[float], quantile: float) -> float | None:
    return _percentile_sorted(sorted(values), quantile)


def latency_stats(values: Iterable[float], missing_count: int = 0) -> dict[str, object]:
    ordered = sorted(values)
    if not ordered:
        return {"p50": None, "p95": None, "max": None, "sampleCount": 0,
                "missingCount": missing_count, "status": "unavailable"}
    return {
        "p50": _percentile_sorted(ordered, 0.50),
        "p95": _percentile_sorted(ordered, 0.95),
        "max": ordered[-1],
        "sampleCount": len(ordered),
        "missingCount": missing_count,
        "status": "partial" if missing_count else "measured",
    }
