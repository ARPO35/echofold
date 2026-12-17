"""CER/WER 评分器：编辑距离，空参考与空输出记 0，空参考有输出则比率未定义。"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Sequence

from .normalize import cer_characters, wer_tokens


@dataclass(frozen=True)
class ErrorRate:
    rate: float | None
    edits: int
    ref_units: int
    hyp_units: int
    insertions: int
    status: str

    def to_dict(self) -> dict[str, object]:
        return {
            "rate": self.rate,
            "edits": self.edits,
            "refUnits": self.ref_units,
            "hypUnits": self.hyp_units,
            "insertions": self.insertions,
            "status": self.status,
        }


def levenshtein(reference: Sequence[str], hypothesis: Sequence[str]) -> int:
    """标准编辑距离，只用两行内存。"""
    if not reference:
        return len(hypothesis)
    if not hypothesis:
        return len(reference)
    previous = list(range(len(hypothesis) + 1))
    for ref_index, ref_item in enumerate(reference, start=1):
        current = [ref_index]
        for hyp_index, hyp_item in enumerate(hypothesis, start=1):
            current.append(min(
                current[hyp_index - 1] + 1,
                previous[hyp_index] + 1,
                previous[hyp_index - 1] + (ref_item != hyp_item),
            ))
        previous = current
    return previous[-1]


def _rate(reference: Sequence[str], hypothesis: Sequence[str]) -> ErrorRate:
    ref_units, hyp_units = len(reference), len(hypothesis)
    edits = levenshtein(reference, hypothesis)
    if ref_units == 0:
        if hyp_units == 0:
            return ErrorRate(0.0, 0, 0, 0, 0, "measured-empty-reference")
        return ErrorRate(None, edits, 0, hyp_units, hyp_units, "undefined-empty-reference")
    return ErrorRate(edits / ref_units, edits, ref_units, hyp_units, 0, "measured")


def _missing_hypothesis() -> ErrorRate:
    return ErrorRate(None, 0, 0, 0, 0, "missing-hypothesis")


def character_error_rate(reference: str, hypothesis: str | None, *, punctuation_insensitive: bool) -> ErrorRate:
    if hypothesis is None:
        return _missing_hypothesis()
    return _rate(
        cer_characters(reference, punctuation_insensitive=punctuation_insensitive),
        cer_characters(hypothesis, punctuation_insensitive=punctuation_insensitive),
    )


def word_error_rate(reference: str, hypothesis: str | None, *, punctuation_insensitive: bool) -> ErrorRate:
    if hypothesis is None:
        return _missing_hypothesis()
    return _rate(
        wer_tokens(reference, punctuation_insensitive=punctuation_insensitive),
        wer_tokens(hypothesis, punctuation_insensitive=punctuation_insensitive),
    )
