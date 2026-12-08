#!/usr/bin/env python3
r"""Read-only exporter & Velora v7 distillation builder for Typeless local history.

Workflow:
  1. Export phase (run on macOS where Typeless lives, read-only against typeless.db):
       python3 scripts/finetune/export_typeless_corpus.py export \
         --db ~/Library/Application\ Support/Typeless/typeless.db \
         --out-dir ~/workspace/velora-data/typeless_corpus \
         [--copy-audio] [--convert-wav]

     Produces/updates `<out-dir>/manifest.jsonl` incrementally (deduped by `id`)
     without reading user credentials or encrypted `audio_context`.

  2. Build v7 distillation dataset (run on ovps-sg or Mac once local ASR transcripts
     have been generated for the exported audio clips via X-ASR / Qwen3-ASR 1.7B):
       python3 scripts/finetune/export_typeless_corpus.py build-v7 \
         --manifest ~/workspace/velora-data/typeless_corpus/manifest.jsonl \
         --asr-transcripts ~/workspace/velora-data/typeless_corpus/local_asr.jsonl \
         --out-dir ~/workspace/velora-data/v7_distill \
         --eval-ratio 0.15 --valid-ratio 0.10

     Outputs MLX-LM / LoRA chat JSONL matching Velora's canonical v7 contract:
       - `train.jsonl`
       - `valid.jsonl`
       - `eval.jsonl` (chronologically newest held-out set for unbiased eval)
       - `summary.json`
"""
from __future__ import annotations

import argparse
import json
import shutil
import sqlite3
import subprocess
import sys
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from v7_prompt import (
    VALID_APP_CATEGORIES,
    build_v7_dictate_sample,
    build_v7_translate_sample,
    classify_app_category,
    language_tag,
    normalize_lang_code,
    normalized_dedup_key,
)

DEFAULT_TYPELESS_DB = Path.home() / "Library" / "Application Support" / "Typeless" / "typeless.db"


def _parse_json_maybe(raw: Any) -> dict[str, Any]:
    if raw is None:
        return {}
    if isinstance(raw, (bytes, bytearray)):
        try:
            raw = raw.decode("utf-8")
        except UnicodeDecodeError:
            return {}
    if isinstance(raw, str):
        raw = raw.strip()
        if not raw:
            return {}
        try:
            obj = json.loads(raw)
            return obj if isinstance(obj, dict) else {}
        except json.JSONDecodeError:
            return {}
    return {}


def _map_typeless_mode(raw_mode: str | None) -> str:
    mode = (raw_mode or "voice_transcript").strip().lower()
    if mode in ("voice_translation", "translation", "translate"):
        return "translate"
    if mode in ("voice_command", "command"):
        return "command"
    return "dictate"


def read_typeless_db(db_path: Path) -> list[dict[str, Any]]:
    """Reads completed history rows from typeless.db in strict read-only mode."""
    if not db_path.exists():
        raise FileNotFoundError(f"Typeless DB not found: {db_path}")

    uri = f"file:{db_path.resolve()}?mode=ro"
    conn = sqlite3.connect(uri, uri=True)
    conn.row_factory = sqlite3.Row
    try:
        tables = {
            r[0]
            for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
        }
        records: list[dict[str, Any]] = []
        seen_ids: set[str] = set()

        if "history_v2" in tables:
            query = """
                SELECT id, status, mode, refined_text, duration, created_at,
                       updated_at, audio_local_path, app_version, mode_meta
                FROM history_v2
                WHERE status = 'completed'
                  AND refined_text IS NOT NULL
                  AND TRIM(refined_text) != ''
                ORDER BY created_at ASC
            """
            for row in conn.execute(query):
                rec_id = str(row["id"])
                if rec_id in seen_ids:
                    continue
                seen_ids.add(rec_id)
                mode_meta = _parse_json_maybe(row["mode_meta"])
                ai_result = mode_meta.get("ai_result") if isinstance(mode_meta.get("ai_result"), dict) else {}
                refined = (row["refined_text"] or ai_result.get("refined_text") or "").strip()
                if not refined:
                    continue
                audio_path = (row["audio_local_path"] or "").strip() or None
                audio_exists = bool(audio_path and Path(audio_path).exists())
                out_lang = normalize_lang_code(mode_meta.get("output_language")) or None
                records.append(
                    {
                        "id": rec_id,
                        "source_table": "history_v2",
                        "mode": _map_typeless_mode(row["mode"]),
                        "raw_mode": row["mode"],
                        "refined_text": refined,
                        "duration_sec": float(row["duration"]) if row["duration"] is not None else None,
                        "created_at": row["created_at"],
                        "app_version": row["app_version"],
                        "output_language": out_lang,
                        "audio_local_path": audio_path,
                        "audio_exists": audio_exists,
                        "app_bundle": None,
                        "app_window_title": None,
                        "app": "general",
                    }
                )

        # Fallback to legacy `history` table for any rows not already present in history_v2.
        if "history" in tables:
            query = """
                SELECT id, status, mode, refined_text, edited_text, duration,
                       created_at, audio_local_path, app_version,
                       focused_app_bundle_id, focused_app_window_title, mode_meta
                FROM history
                WHERE status = 'completed'
                  AND refined_text IS NOT NULL
                  AND TRIM(refined_text) != ''
                ORDER BY created_at ASC
            """
            for row in conn.execute(query):
                rec_id = str(row["id"])
                if rec_id in seen_ids:
                    continue
                seen_ids.add(rec_id)
                mode_meta = _parse_json_maybe(row["mode_meta"])
                refined = (row["edited_text"] or row["refined_text"] or "").strip()
                if not refined:
                    continue
                audio_path = (row["audio_local_path"] or "").strip() or None
                audio_exists = bool(audio_path and Path(audio_path).exists())
                bundle = row["focused_app_bundle_id"]
                window = row["focused_app_window_title"] or ""
                records.append(
                    {
                        "id": rec_id,
                        "source_table": "history",
                        "mode": _map_typeless_mode(row["mode"]),
                        "raw_mode": row["mode"],
                        "refined_text": refined,
                        "duration_sec": float(row["duration"]) if row["duration"] is not None else None,
                        "created_at": row["created_at"],
                        "app_version": row["app_version"],
                        "output_language": normalize_lang_code(mode_meta.get("output_language")) or None,
                        "audio_local_path": audio_path,
                        "audio_exists": audio_exists,
                        "app_bundle": bundle,
                        "app_window_title": window or None,
                        "app": classify_app_category(bundle, window),
                    }
                )

        records.sort(key=lambda r: (r.get("created_at") or "", r["id"]))
        return records
    finally:
        conn.close()


def _load_manifest(path: Path) -> dict[str, dict[str, Any]]:
    existing: dict[str, dict[str, Any]] = {}
    if not path.exists():
        return existing
    with path.open("r", encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            obj = json.loads(line)
            if "id" in obj:
                existing[str(obj["id"])] = obj
    return existing


def _convert_ogg_to_wav16k(src: Path, dst: Path) -> bool:
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        return False
    dst.parent.mkdir(parents=True, exist_ok=True)
    proc = subprocess.run(
        [ffmpeg, "-y", "-loglevel", "error", "-i", str(src), "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(dst)],
        capture_output=True,
        text=True,
    )
    return proc.returncode == 0 and dst.exists()


def cmd_export(args: argparse.Namespace) -> int:
    records = read_typeless_db(args.db)
    args.out_dir.mkdir(parents=True, exist_ok=True)
    manifest_path = args.out_dir / "manifest.jsonl"
    merged = _load_manifest(manifest_path)

    added = 0
    updated = 0
    copied_audio = 0
    converted_wav = 0

    audio_dir = args.out_dir / "audio_ogg"
    wav_dir = args.out_dir / "audio_wav16k"

    for rec in records:
        rec_id = rec["id"]
        src_audio = Path(rec["audio_local_path"]) if rec.get("audio_local_path") else None
        if args.copy_audio and src_audio and src_audio.exists():
            audio_dir.mkdir(parents=True, exist_ok=True)
            dst_ogg = audio_dir / f"{rec_id}{src_audio.suffix or '.ogg'}"
            if not dst_ogg.exists():
                shutil.copy2(src_audio, dst_ogg)
                copied_audio += 1
            rec["exported_ogg_relpath"] = str(dst_ogg.relative_to(args.out_dir))
        if args.convert_wav and src_audio and src_audio.exists():
            dst_wav = wav_dir / f"{rec_id}.wav"
            if not dst_wav.exists() and _convert_ogg_to_wav16k(src_audio, dst_wav):
                converted_wav += 1
            if dst_wav.exists():
                rec["exported_wav_relpath"] = str(dst_wav.relative_to(args.out_dir))

        if rec_id in merged:
            # Preserve any previously attached metadata (e.g. manual app tag or exported paths).
            prev = merged[rec_id]
            for keep_key in ("exported_ogg_relpath", "exported_wav_relpath"):
                if keep_key not in rec and keep_key in prev:
                    rec[keep_key] = prev[keep_key]
            if prev.get("app") not in (None, "", "general") and rec.get("app") == "general":
                rec["app"] = prev["app"]
            merged[rec_id] = rec
            updated += 1
        else:
            merged[rec_id] = rec
            added += 1

    ordered = sorted(merged.values(), key=lambda r: (r.get("created_at") or "", r["id"]))
    with manifest_path.open("w", encoding="utf-8") as fh:
        for row in ordered:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")

    mode_counts: dict[str, int] = {}
    audio_ready = 0
    for row in ordered:
        m = row.get("mode") or "dictate"
        mode_counts[m] = mode_counts.get(m, 0) + 1
        if row.get("audio_exists") or row.get("exported_ogg_relpath") or row.get("exported_wav_relpath"):
            audio_ready += 1

    summary = {
        "manifest": str(manifest_path),
        "total_records": len(ordered),
        "added": added,
        "updated": updated,
        "audio_available": audio_ready,
        "copied_audio": copied_audio,
        "converted_wav": converted_wav,
        "modes": mode_counts,
    }
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    return 0


def _load_asr_map(paths: list[Path]) -> dict[str, list[dict[str, Any]]]:
    """Loads one or more local ASR transcript JSONLs keyed by record `id`.

    Multiple engines per `id` (e.g. both X-ASR and Qwen3-ASR 1.7B) are preserved
    as separate training pairs so the polish model learns robustness to both!
    """
    by_id: dict[str, list[dict[str, Any]]] = {}
    for path in paths:
        if not path.exists():
            raise FileNotFoundError(f"ASR transcript file not found: {path}")
        with path.open("r", encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                obj = json.loads(line)
                rec_id = str(obj.get("id") or "").strip()
                asr_text = (obj.get("asr_text") or obj.get("transcript") or "").strip()
                if not rec_id or not asr_text:
                    continue
                by_id.setdefault(rec_id, []).append(obj)
    return by_id


def build_v7_distillation_splits(
    manifest_rows: list[dict[str, Any]],
    asr_by_id: dict[str, list[dict[str, Any]]],
    *,
    min_chars: int = 2,
    min_length_ratio: float = 0.35,
    max_length_ratio: float = 2.5,
    valid_ratio: float = 0.10,
    eval_ratio: float = 0.15,
    include_translate: bool = True,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]], list[dict[str, Any]], dict[str, Any]]:
    """Joins Typeless manifest + local ASR transcripts into chronological train/valid/eval v7 splits.

    Chronological grouping by utterance `id` guarantees that if both X-ASR and
    Qwen3-ASR transcripts exist for the same utterance, all views of that
    utterance land in the SAME split (zero train/eval leakage!).
    """
    ordered_rows = sorted(manifest_rows, key=lambda r: (r.get("created_at") or "", r["id"]))
    grouped_samples: list[tuple[str, list[dict[str, Any]]]] = []
    seen_pairs: set[str] = set()
    dropped = {"no_asr": 0, "too_short": 0, "length_ratio": 0, "duplicate": 0, "unsupported_mode": 0}

    for rec in ordered_rows:
        rec_id = str(rec["id"])
        mode = rec.get("mode") or "dictate"
        target = (rec.get("refined_text") or "").strip()
        if len(target) < min_chars:
            dropped["too_short"] += 1
            continue
        asr_entries = asr_by_id.get(rec_id)
        if not asr_entries:
            dropped["no_asr"] += 1
            continue

        utterance_samples: list[dict[str, Any]] = []
        for entry in asr_entries:
            asr_text = (entry.get("asr_text") or entry.get("transcript") or "").strip()
            if len(asr_text) < min_chars:
                dropped["too_short"] += 1
                continue

            if mode == "dictate":
                ratio = len(target) / max(1, len(asr_text))
                if ratio < min_length_ratio or ratio > max_length_ratio:
                    dropped["length_ratio"] += 1
                    continue
                app_cat = entry.get("app") or rec.get("app") or "general"
                if app_cat not in VALID_APP_CATEGORIES:
                    app_cat = classify_app_category(entry.get("app_bundle") or rec.get("app_bundle"))
                terms = entry.get("terms") or []
                dedup = normalized_dedup_key(f"dictate\t{app_cat}\t{asr_text}\t{target}")
                if dedup in seen_pairs:
                    dropped["duplicate"] += 1
                    continue
                seen_pairs.add(dedup)
                utterance_samples.append(
                    build_v7_dictate_sample(
                        transcript=asr_text,
                        target=target,
                        app=app_cat,
                        terms=terms,
                        meta={
                            "source": "typeless_distill",
                            "id": rec_id,
                            "asr_engine": entry.get("asr_engine") or "unknown",
                            "created_at": rec.get("created_at"),
                            "duration_sec": rec.get("duration_sec"),
                        },
                    )
                )
            elif mode == "translate" and include_translate:
                src_lang = entry.get("source_language") or language_tag(asr_text)
                tgt_lang = rec.get("output_language") or ("en" if src_lang == "zh" else "zh")
                terms = entry.get("terms") or []
                dedup = normalized_dedup_key(f"translate\t{src_lang}\t{tgt_lang}\t{asr_text}\t{target}")
                if dedup in seen_pairs:
                    dropped["duplicate"] += 1
                    continue
                seen_pairs.add(dedup)
                utterance_samples.append(
                    build_v7_translate_sample(
                        source_text=asr_text,
                        target_text=target,
                        source_language=src_lang,
                        target_language=tgt_lang,
                        terms=terms,
                        meta={
                            "source": "typeless_distill_translate",
                            "id": rec_id,
                            "asr_engine": entry.get("asr_engine") or "unknown",
                            "created_at": rec.get("created_at"),
                            "duration_sec": rec.get("duration_sec"),
                        },
                    )
                )
            else:
                dropped["unsupported_mode"] += 1

        if utterance_samples:
            grouped_samples.append((rec_id, utterance_samples))

    n_groups = len(grouped_samples)
    eval_n = int(round(n_groups * eval_ratio)) if n_groups >= 4 and eval_ratio > 0 else 0
    valid_n = int(round(n_groups * valid_ratio)) if n_groups >= 6 and valid_ratio > 0 else 0
    # Ensure at least 1 group remains in train whenever n_groups > 0.
    while n_groups > 0 and eval_n + valid_n >= n_groups:
        if valid_n > 0:
            valid_n -= 1
        elif eval_n > 0:
            eval_n -= 1

    train_cut = n_groups - eval_n - valid_n
    valid_cut = n_groups - eval_n

    train = [s for _, grp in grouped_samples[:train_cut] for s in grp]
    valid = [s for _, grp in grouped_samples[train_cut:valid_cut] for s in grp]
    eval_set = [s for _, grp in grouped_samples[valid_cut:] for s in grp]

    summary = {
        "utterance_groups": n_groups,
        "train_samples": len(train),
        "valid_samples": len(valid),
        "eval_samples": len(eval_set),
        "dropped": dropped,
    }
    return train, valid, eval_set, summary


def _write_jsonl(path: Path, rows: list[dict[str, Any]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as fh:
        for row in rows:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")


def cmd_build_v7(args: argparse.Namespace) -> int:
    manifest_rows = list(_load_manifest(args.manifest).values())
    asr_by_id = _load_asr_map(args.asr_transcripts)
    train, valid, eval_set, summary = build_v7_distillation_splits(
        manifest_rows,
        asr_by_id,
        min_chars=args.min_chars,
        min_length_ratio=args.min_length_ratio,
        max_length_ratio=args.max_length_ratio,
        valid_ratio=args.valid_ratio,
        eval_ratio=args.eval_ratio,
        include_translate=not args.dictate_only,
    )
    args.out_dir.mkdir(parents=True, exist_ok=True)
    _write_jsonl(args.out_dir / "train.jsonl", train)
    _write_jsonl(args.out_dir / "valid.jsonl", valid)
    _write_jsonl(args.out_dir / "eval.jsonl", eval_set)
    (args.out_dir / "summary.json").write_text(
        json.dumps(summary, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Typeless read-only corpus exporter & Velora v7 distillation builder")
    sub = parser.add_subparsers(dest="command", required=True)

    p_exp = sub.add_parser("export", help="Read-only export from Typeless local typeless.db")
    p_exp.add_argument("--db", type=Path, default=DEFAULT_TYPELESS_DB, help="Path to typeless.db")
    p_exp.add_argument("--out-dir", type=Path, required=True, help="Output corpus directory")
    p_exp.add_argument("--copy-audio", action="store_true", help="Copy local .ogg recordings into out-dir/audio_ogg")
    p_exp.add_argument("--convert-wav", action="store_true", help="Convert local .ogg recordings to 16kHz mono WAV via ffmpeg")
    p_exp.set_defaults(func=cmd_export)

    p_build = sub.add_parser("build-v7", help="Join manifest + local ASR transcripts into v7 train/valid/eval JSONL")
    p_build.add_argument("--manifest", type=Path, required=True, help="Path to exported manifest.jsonl")
    p_build.add_argument("--asr-transcripts", type=Path, nargs="+", required=True, help="One or more local ASR JSONL files")
    p_build.add_argument("--out-dir", type=Path, required=True, help="Output directory for train/valid/eval JSONL")
    p_build.add_argument("--min-chars", type=int, default=2)
    p_build.add_argument("--min-length-ratio", type=float, default=0.35)
    p_build.add_argument("--max-length-ratio", type=float, default=2.5)
    p_build.add_argument("--valid-ratio", type=float, default=0.10)
    p_build.add_argument("--eval-ratio", type=float, default=0.15)
    p_build.add_argument("--dictate-only", action="store_true", help="Exclude voice_translation samples")
    p_build.set_defaults(func=cmd_build_v7)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
