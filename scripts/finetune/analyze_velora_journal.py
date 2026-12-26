#!/usr/bin/env python3
r"""Analyze Velora's local corrections.jsonl for:
1. Fair A/B ASR comparison metrics (`ab_asr_choice`), stratified by
   `first_finished_side`, language, and utterance length, reporting pure
   first-finished P50/P90/P95 latency and real win rates.
2. Hard-case mining (`insertion` + `post_insert_edit` + A/B inline edits)
   and optional export to Velora v7 SFT/eval JSONL.

Usage:
  python3 scripts/finetune/analyze_velora_journal.py \
      --journal ~/Library/Application\ Support/Velora/corrections.jsonl \
      [--export-hard-cases /tmp/velora_hard_cases.jsonl] \
      [--export-v7-jsonl /tmp/velora_v7_from_journal.jsonl] \
      [--json]
"""
from __future__ import annotations

import argparse
import json
import math
import sys
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from v7_prompt import (
    build_v7_dictate_sample,
    build_v7_translate_sample,
    char_edit_ratio,
    classify_app_category,
    language_tag,
    normalized_dedup_key,
)

DEFAULT_JOURNAL = Path.home() / "Library" / "Application Support" / "Velora" / "corrections.jsonl"


def percentile(values: list[int | float], p: float) -> float | None:
    if not values:
        return None
    ordered = sorted(values)
    if len(ordered) == 1:
        return float(ordered[0])
    idx = (len(ordered) - 1) * (p / 100.0)
    lo = int(math.floor(idx))
    hi = int(math.ceil(idx))
    if lo == hi:
        return float(ordered[lo])
    frac = idx - lo
    return float(ordered[lo]) * (1.0 - frac) + float(ordered[hi]) * frac


def latency_summary(values: list[int | float]) -> dict[str, Any]:
    if not values:
        return {"n": 0, "p50": None, "p90": None, "p95": None, "max": None}
    return {
        "n": len(values),
        "p50": round(percentile(values, 50.0) or 0.0, 1),
        "p90": round(percentile(values, 90.0) or 0.0, 1),
        "p95": round(percentile(values, 95.0) or 0.0, 1),
        "max": round(float(max(values)), 1),
    }


def length_bucket(text: str) -> str:
    n = len((text or "").strip())
    if n <= 25:
        return "short(<=25)"
    if n <= 80:
        return "medium(26-80)"
    return "long(>80)"


def load_jsonl(path: Path) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    if not path.exists():
        return rows
    with path.open("r", encoding="utf-8") as fh:
        for lineno, line in enumerate(fh, start=1):
            line = line.strip()
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except json.JSONDecodeError:
                print(f"[warn] skipping malformed JSON on line {lineno}", file=sys.stderr)
    return rows


def analyze_ab_records(records: list[dict[str, Any]]) -> dict[str, Any]:
    ab_rows = [r for r in records if r.get("kind") == "ab_asr_choice"]
    wins: Counter[str] = Counter()
    wins_by_first: dict[str, Counter[str]] = defaultdict(Counter)
    wins_by_lang: dict[str, Counter[str]] = defaultdict(Counter)
    wins_by_bucket: dict[str, Counter[str]] = defaultdict(Counter)

    # Pure latency: only rounds where this track was explicitly `first_finished_side`.
    pure_lat: dict[str, dict[str, list[int]]] = {
        "xasr": defaultdict(list),
        "qwen3_chunked": defaultdict(list),
    }
    all_lat: dict[str, dict[str, list[int]]] = {
        "xasr": defaultdict(list),
        "qwen3_chunked": defaultdict(list),
    }
    inline_edited_count = 0

    for row in ab_rows:
        winner = row.get("winner") or "unknown"
        first_side = row.get("first_finished_side") or "unrecorded"
        lang = row.get("lang") or "unknown"
        inserted = row.get("inserted_text") or ""
        bucket = length_bucket(inserted)

        wins[winner] += 1
        wins_by_first[first_side][winner] += 1
        wins_by_lang[lang][winner] += 1
        wins_by_bucket[bucket][winner] += 1

        ta = row.get("track_a") or {}
        tb = row.get("track_b") or {}
        chosen_polished = (ta if winner == "xasr" else tb).get("polished_text") or ""
        if inserted and chosen_polished and inserted.strip() != chosen_polished.strip():
            inline_edited_count += 1

        for engine, track in (("xasr", ta), ("qwen3_chunked", tb)):
            for metric in ("asr_ms", "polish_ms", "total_ms"):
                val = track.get(metric)
                if isinstance(val, (int, float)) and val >= 0:
                    all_lat[engine][metric].append(int(val))
                    if first_side == engine:
                        pure_lat[engine][metric].append(int(val))

    return {
        "total_ab_samples": len(ab_rows),
        "inline_edited_before_insert": inline_edited_count,
        "wins": dict(wins),
        "wins_by_first_finished_side": {k: dict(v) for k, v in wins_by_first.items()},
        "wins_by_lang": {k: dict(v) for k, v in wins_by_lang.items()},
        "wins_by_length": {k: dict(v) for k, v in wins_by_bucket.items()},
        "pure_first_side_latency_ms": {
            eng: {m: latency_summary(pure_lat[eng][m]) for m in ("asr_ms", "polish_ms", "total_ms")}
            for eng in ("xasr", "qwen3_chunked")
        },
        "all_rounds_latency_ms": {
            eng: {m: latency_summary(all_lat[eng][m]) for m in ("asr_ms", "polish_ms", "total_ms")}
            for eng in ("xasr", "qwen3_chunked")
        },
    }


def extract_hard_cases_and_v7(
    records: list[dict[str, Any]],
    max_edit_ratio: float = 0.35,
    before_iso: str | None = None,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    insertions_by_sid: dict[str, dict[str, Any]] = {}
    latest_edit_by_sid: dict[str, dict[str, Any]] = {}
    ab_by_sid: dict[str, dict[str, Any]] = {}
    translate_edits: list[dict[str, Any]] = []

    for row in records:
        at = row.get("at") or ""
        if before_iso and at and at >= before_iso:
            continue
        kind = row.get("kind")
        sid = row.get("session_id")
        if kind == "translate_review_edit":
            translate_edits.append(row)
            continue
        if not sid:
            continue
        if kind == "insertion":
            insertions_by_sid[sid] = row
        elif kind == "post_insert_edit":
            latest_edit_by_sid[sid] = row
        elif kind == "ab_asr_choice":
            ab_by_sid[sid] = row

    hard_cases: list[dict[str, Any]] = []
    v7_samples: list[dict[str, Any]] = []
    seen_keys: set[str] = set()
    emitted_sids: set[str] = set()

    # 1. Post-insert edits joined with insertions (takes precedence over A/B inline edits on same session_id).
    for sid, ins in insertions_by_sid.items():
        if ins.get("mode") != "input":
            continue
        asr_text = (ins.get("asr_text") or "").strip()
        polished_text = (ins.get("polished_text") or "").strip()
        if not asr_text or not polished_text:
            continue

        warnings = ins.get("compose_warnings") or []
        fallback = bool(ins.get("compose_fallback"))
        edit = latest_edit_by_sid.get(sid)
        user_final = ""
        edit_blocks: list[dict[str, Any]] = []
        is_rewrite = False
        baseline_text = (ins.get("final_text") or polished_text).strip() or polished_text
        if edit:
            user_final = (edit.get("user_final_span") or "").strip()
            edit_blocks = edit.get("edit_blocks") or []
            is_rewrite = bool(edit.get("is_rewrite"))
            if edit.get("inserted_text"):
                baseline_text = (edit.get("inserted_text") or "").strip() or baseline_text

        # Filter out pure tail-appends / continued typing after insertion (keep asr_fix / style edits only).
        len_ratio = len(user_final) / max(1, len(baseline_text)) if user_final else 0.0
        has_only_content_append = (
            bool(edit_blocks)
            and all(b.get("type") == "content" and not (b.get("before") or "").strip() for b in edit_blocks)
        )
        meaningful_edit = (
            bool(user_final)
            and not is_rewrite
            and not has_only_content_append
            and user_final != baseline_text
            and 0.5 <= len_ratio <= 1.6
            and char_edit_ratio(baseline_text, user_final) <= max_edit_ratio
        )
        if warnings or fallback or meaningful_edit:
            app_cat = classify_app_category(ins.get("app_bundle"))
            hard_cases.append(
                {
                    "source": "velora_journal",
                    "session_id": sid,
                    "at": ins.get("at"),
                    "app_bundle": ins.get("app_bundle"),
                    "app": app_cat,
                    "asr_text": asr_text,
                    "polished_text": polished_text,
                    "inserted_text": baseline_text,
                    "user_final": user_final if meaningful_edit else None,
                    "compose_warnings": warnings,
                    "compose_fallback": fallback,
                    "edit_blocks": edit_blocks,
                    "audio_ref": ins.get("audio_ref"),
                }
            )
            if meaningful_edit:
                # Attach <terms> for explicit asr_fix targets so we never teach context-free blind substitution.
                fix_terms = [
                    (b.get("after") or "").strip()
                    for b in edit_blocks
                    if b.get("type") == "asr_fix" and (b.get("after") or "").strip()
                ]
                dedup = normalized_dedup_key(f"{asr_text}\t{user_final}")
                if dedup not in seen_keys:
                    seen_keys.add(dedup)
                    emitted_sids.add(sid)
                    v7_samples.append(
                        build_v7_dictate_sample(
                            transcript=asr_text,
                            target=user_final,
                            app=app_cat,
                            terms=fix_terms,
                            meta={
                                "source": "velora_post_insert_edit",
                                "session_id": sid,
                                "at": ins.get("at"),
                                "conditioned_terms": fix_terms,
                            },
                        )
                    )

    # 2. A/B inline edits before insert (only when no post_insert_edit already superseded this session_id).
    for sid, ab in ab_by_sid.items():
        if sid in emitted_sids:
            continue
        winner = ab.get("winner")
        track = ab.get("track_a") if winner == "xasr" else ab.get("track_b")
        if not isinstance(track, dict):
            continue
        asr_text = (track.get("asr_text") or "").strip()
        polished = (track.get("polished_text") or "").strip()
        inserted = (ab.get("inserted_text") or "").strip()
        if not asr_text or not inserted or inserted == polished:
            continue
        len_ratio = len(inserted) / max(1, len(polished))
        if not (0.5 <= len_ratio <= 1.6) or char_edit_ratio(polished, inserted) > max_edit_ratio:
            continue
        app_cat = classify_app_category(ab.get("app_bundle"))
        hard_cases.append(
            {
                "source": "velora_ab_inline_edit",
                "session_id": sid,
                "at": ab.get("at"),
                "app_bundle": ab.get("app_bundle"),
                "app": app_cat,
                "winner_engine": winner,
                "asr_text": asr_text,
                "polished_text": polished,
                "user_final": inserted,
                "audio_ref": ab.get("audio_ref"),
            }
        )
        dedup = normalized_dedup_key(f"{asr_text}\t{inserted}")
        if dedup not in seen_keys:
            seen_keys.add(dedup)
            emitted_sids.add(sid)
            v7_samples.append(
                build_v7_dictate_sample(
                    transcript=asr_text,
                    target=inserted,
                    app=app_cat,
                    meta={
                        "source": "velora_ab_inline_edit",
                        "session_id": sid,
                        "winner_engine": winner,
                        "at": ab.get("at"),
                    },
                )
            )

    # 3. Two-step translate review edits (contract-aligned clean source -> human-accepted target).
    for tr in translate_edits:
        inserted_choice = tr.get("inserted")
        if inserted_choice is not None and inserted_choice not in ("target", True):
            continue
        src = (tr.get("source_after") or tr.get("source_before") or "").strip()
        tgt_before = (tr.get("target_before") or "").strip()
        tgt_after = (tr.get("target_after") or "").strip()
        if not src or not tgt_after or tgt_after == tgt_before:
            continue
        pair_src, pair_tgt = "", ""
        lang_pair = (tr.get("language_pair") or "").strip()
        if "->" in lang_pair:
            pair_src, pair_tgt = [p.strip() for p in lang_pair.split("->", 1)]
        elif "-" in lang_pair:
            pair_src, pair_tgt = [p.strip() for p in lang_pair.split("-", 1)]
        src_lang = tr.get("source_language") or pair_src or language_tag(src)
        tgt_lang = tr.get("target_language") or pair_tgt or ("en" if src_lang == "zh" else "zh")
        dedup = normalized_dedup_key(f"tr\t{src_lang}\t{tgt_lang}\t{src}\t{tgt_after}")
        if dedup in seen_keys:
            continue
        seen_keys.add(dedup)
        v7_samples.append(
            build_v7_translate_sample(
                source_text=src,
                target_text=tgt_after,
                source_language=src_lang,
                target_language=tgt_lang,
                meta={
                    "source": "velora_translate_review_edit",
                    "session_id": tr.get("session_id"),
                    "at": tr.get("at"),
                },
            )
        )

    return hard_cases, v7_samples


def write_jsonl(path: Path, rows: list[dict[str, Any]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as fh:
        for row in rows:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")


def print_human_report(ab_report: dict[str, Any], hard_cases: list[dict[str, Any]], v7_samples: list[dict[str, Any]]) -> None:
    print("=== Velora A/B ASR Comparison ===")
    print(f"Total A/B samples: {ab_report['total_ab_samples']} (inline card edits: {ab_report['inline_edited_before_insert']})")
    print(f"Overall wins:      {ab_report['wins']}")
    print(f"By first_side:     {ab_report['wins_by_first_finished_side']}")
    print(f"By language:       {ab_report['wins_by_lang']}")
    print(f"By length bucket:  {ab_report['wins_by_length']}")
    print("\nPure First-Side Latency (ms, unbiased by GPU wait):")
    for eng, metrics in ab_report["pure_first_side_latency_ms"].items():
        print(f"  [{eng}] asr={metrics['asr_ms']} polish={metrics['polish_ms']} total={metrics['total_ms']}")
    print("\nAll-Rounds Latency (ms):")
    for eng, metrics in ab_report["all_rounds_latency_ms"].items():
        print(f"  [{eng}] asr={metrics['asr_ms']} polish={metrics['polish_ms']} total={metrics['total_ms']}")
    print("\n=== Hard-Case & Training Signal Mining ===")
    print(f"Hard cases extracted: {len(hard_cases)}")
    print(f"Clean v7 SFT samples: {len(v7_samples)}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Analyze Velora corrections.jsonl (A/B + hard cases + v7 SFT export)")
    parser.add_argument("--journal", type=Path, default=DEFAULT_JOURNAL, help="Path to corrections.jsonl")
    parser.add_argument("--export-hard-cases", type=Path, default=None, help="Optional JSONL path for mined hard cases")
    parser.add_argument("--export-v7-jsonl", type=Path, default=None, help="Optional JSONL path for v7 SFT samples")
    parser.add_argument("--max-edit-ratio", type=float, default=0.35, help="Drop whole-rewrites above this char edit ratio")
    parser.add_argument("--before-iso", type=str, default=None, help="Optional ISO cutoff (exclude events at/after this timestamp for eval hygiene)")
    parser.add_argument("--json", action="store_true", help="Print full report as JSON")
    args = parser.parse_args(argv)

    records = load_jsonl(args.journal)
    ab_report = analyze_ab_records(records)
    hard_cases, v7_samples = extract_hard_cases_and_v7(
        records, max_edit_ratio=args.max_edit_ratio, before_iso=args.before_iso
    )

    if args.export_hard_cases:
        write_jsonl(args.export_hard_cases, hard_cases)
    if args.export_v7_jsonl:
        write_jsonl(args.export_v7_jsonl, v7_samples)

    if args.json:
        print(
            json.dumps(
                {
                    "ab": ab_report,
                    "hard_cases_count": len(hard_cases),
                    "v7_samples_count": len(v7_samples),
                },
                ensure_ascii=False,
                indent=2,
            )
        )
    else:
        print_human_report(ab_report, hard_cases, v7_samples)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
