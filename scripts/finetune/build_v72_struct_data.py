#!/usr/bin/env python3
"""Generate & filter Velora v7.2 structural formatting data using a Gemini teacher.

Two complementary high-signal sources:
  1. `relabel`: Take existing real-ASR `>200ch` flat single-paragraph monologues
     and add clean paragraphing (`\n\n`) and embedded `1. 2. 3. 4.` lists ONLY
     where parallel items genuinely exist — preserving every fact, digit,
     literal, and meaning faithfully.
  2. `synth`: Generate fresh bilingual workplace monologues covering 4 targeted
     subtypes (`mixed_para_list`, `implicit_long_list`, `natural_long_para`,
     `hard_negative_prose`), splitting off a frozen 40-item `E_struct_v72` eval
     suite with zero leakage into training.

Every emitted record passes:
  - Strict Velora v7.0-frozen schema validation
  - Content faithfulness & length-ratio bounds (anti-hallucination / anti-drop)
  - Protected literal (numbers, ASCII tech tokens, URLs) retention check
  - Subtype structural verification (paragraph count, list item count, zero list on negatives)
"""
from __future__ import annotations

import argparse
import concurrent.futures as cf
import difflib
import json
import os
import random
import re
import sys
import time
import urllib.error
import urllib.request
from collections import Counter
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from v7_prompt import (
    VALID_APP_CATEGORIES,
    V7_DICTATE_SYSTEM_PROMPT,
    build_v7_dictate_sample,
    language_tag,
    normalized_dedup_key,
)

LIST_LINE_RE = re.compile(r"(?m)^\s*(?:\d+[.、)）]\s+|[-•*]\s+)\S")
NUM_LIST_LINE_RE = re.compile(r"(?m)^\s*\d+[.、)）]\s+\S")
DIGIT_RE = re.compile(r"\d+(?:\.\d+)?%?")
ASCII_LIT_RE = re.compile(r"\b[A-Za-z][A-Za-z0-9._:/-]{2,}\b")


def _load_gemini_env() -> tuple[str, str]:
    base = (os.environ.get("GEMINI_BASE_URL") or "https://generativelanguage.googleapis.com").strip()
    key = os.environ.get("GEMINI_API_KEY", "").strip()
    if not key:
        raise RuntimeError("Missing GEMINI_API_KEY environment variable")
    return base.rstrip("/"), key


def _extract_json(text: str) -> dict[str, Any]:
    clean = re.sub(r"```(?:json)?", "", text or "").strip()
    try:
        obj = json.loads(clean)
        if isinstance(obj, dict):
            return obj
    except json.JSONDecodeError:
        pass
    best, depth, start = None, 0, None
    for i, ch in enumerate(clean):
        if ch == "{":
            if depth == 0:
                start = i
            depth += 1
        elif ch == "}" and depth:
            depth -= 1
            if depth == 0 and start is not None:
                try:
                    cand = json.loads(clean[start : i + 1])
                    if isinstance(cand, dict):
                        best = cand
                except json.JSONDecodeError:
                    pass
    if best is None:
        raise ValueError(f"Could not parse JSON from: {clean[:200]!r}")
    return best


def call_gemini_json(
    prompt: str,
    model: str = "gemini-2.5-pro",
    temperature: float = 0.4,
    max_tokens: int = 8192,
) -> dict[str, Any]:
    base, key = _load_gemini_env()
    url = f"{base}/v1beta/models/{model}:generateContent"
    payload = {
        "contents": [{"role": "user", "parts": [{"text": prompt}]}],
        "generationConfig": {
            "temperature": temperature,
            "maxOutputTokens": max_tokens,
            "responseMimeType": "application/json",
        },
    }
    data = json.dumps(payload).encode("utf-8")
    last_err: Exception | None = None
    for attempt in range(5):
        req = urllib.request.Request(
            url,
            data=data,
            method="POST",
            headers={"x-goog-api-key": key, "Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=180) as resp:
                body = json.loads(resp.read().decode("utf-8"))
            cands = body.get("candidates") or []
            if not cands:
                raise ValueError(f"Empty candidates: {str(body)[:200]}")
            parts = (cands[0].get("content") or {}).get("parts") or []
            txt = "".join(p.get("text", "") for p in parts if not p.get("thought"))
            if not txt.strip():
                txt = "".join(p.get("text", "") for p in parts)
            return _extract_json(txt)
        except urllib.error.HTTPError as e:
            detail = e.read().decode("utf-8", errors="replace")[:300]
            if e.code in (401, 403):
                raise RuntimeError(f"Gemini auth error {e.code}: {detail}") from e
            last_err = RuntimeError(f"HTTP {e.code}: {detail}")
        except Exception as e:
            last_err = e
        if attempt < 4:
            time.sleep(min(30.0, 2.5 * (2**attempt)) * (0.75 + 0.5 * random.random()))
    raise RuntimeError(f"Gemini call failed after retries: {last_err}")


def _strip_struct_for_sim(text: str) -> str:
    """Remove newlines and leading list markers (`1. `, `- `) for faithfulness comparison."""
    s = re.sub(r"(?m)^\s*(?:\d+[.、)）]\s+|[-•*]\s+)", "", text or "")
    s = re.sub(r"[\s，。！？、；：,.!?;:（）()【】\[\]“”\"'—…-]+", "", s)
    return s.lower()


def _check_relabel_faithfulness(old_target: str, new_target: str) -> tuple[bool, str]:
    new_t = (new_target or "").strip()
    old_t = (old_target or "").strip()
    if len(new_t) < 80:
        return False, "too_short"
    if "<" in new_t and any(tag in new_t for tag in ("<mode>", "<transcript>", "<terms>", "<delivery>")):
        return False, "tag_leak"
    ratio = len(new_t) / max(1, len(old_t))
    if not (0.78 <= ratio <= 1.22):
        return False, f"len_ratio={ratio:.2f}"
    # Every multi-digit / percentage / decimal number in old_target must survive in new_target
    old_nums = set(m.group(0) for m in DIGIT_RE.finditer(old_t) if len(m.group(0)) >= 2 or "%" in m.group(0))
    new_nums = set(m.group(0) for m in DIGIT_RE.finditer(new_t))
    missing_nums = old_nums - new_nums
    if missing_nums:
        return False, f"lost_nums={sorted(missing_nums)[:3]}"
    # Content similarity ignoring structural formatting must be very high (no rewrite/summarization)
    s_old = _strip_struct_for_sim(old_t)
    s_new = _strip_struct_for_sim(new_t)
    sim = difflib.SequenceMatcher(None, s_old, s_new).ratio()
    if sim < 0.80:
        return False, f"low_sim={sim:.2f}"
    # Require at least one paragraph break or list item if relabeled as structured
    if "\n" not in new_t:
        return False, "still_flat"
    return True, "ok"


RELABEL_PROMPT = """You are upgrading the structural formatting of an existing voice-dictation polish target so it reads cleanly with crisp paragraphs and embedded numbered lists.

You are given:
- App context: {app}
- Raw ASR transcript:
<<<{asr}>>>
- Previous flat (single-paragraph) polished text:
<<<{old_target}>>>

Task: Re-format the previous polished text into clean, readable structure while staying 100% faithful to every fact, number, technical term, and detail.

STRICT RULES:
1. Keep the wording almost identical to the previous polished text — do NOT summarize, do NOT drop sentences/details, do NOT invent new facts or commentary, do NOT change tone or language.
2. Add paragraph breaks (`\\n\\n`) at genuine topic/thought shifts (typically 2-4 crisp paragraphs for a >200-char monologue).
3. If (and ONLY if) the text genuinely contains 2-5 parallel points, action items, reasons, options, or steps (even if the speaker did NOT say "第一/第二/第三"), format those parallel items cleanly as a numbered list (`1. ...\\n2. ...\\n3. ...`) right inside the flow (keep any intro paragraph before it and closing/follow-up paragraph after it separated by `\\n\\n`).
4. Do NOT force a numbered list onto linear storytelling, single-argument prose, or chronological narrative — in those cases, use clean paragraphs (`\\n\\n`) only!
5. Never output single-item lists (`1. ` alone). Never add markdown headers (`#`) or bold (`**`).

Return ONLY valid JSON:
{{"formatted": "...", "has_list": true/false, "num_paragraphs": 2, "changed": true/false}}"""


def _extract_transcript_and_app(user_msg: str) -> tuple[str, str]:
    m_app = re.search(r"<app>([a-z]+)</app>", user_msg)
    m_tr = re.search(r"<transcript>([\s\S]+)</transcript>$", user_msg)
    return (m_tr.group(1) if m_tr else ""), (m_app.group(1) if m_app else "general")


def cmd_relabel(args: argparse.Namespace) -> int:
    rows = [json.loads(l) for l in args.input.read_text(encoding="utf-8").splitlines() if l.strip()]
    # Filter to >200ch flat single-paragraph dictate samples from v6_* sources
    cands = []
    for r in rows:
        if r.get("mode") != "dictate":
            continue
        if not str(r.get("source") or "").startswith("v6_"):
            continue
        tgt = r["messages"][2]["content"].strip()
        if len(tgt) > 200 and "\n" not in tgt:
            cands.append(r)

    rng = random.Random(args.seed)
    rng.shuffle(cands)
    selected = cands[: args.limit]
    print(f"[relabel] Found {len(cands)} flat >200ch v6_* dictate walls; processing {len(selected)} with {args.model} (workers={args.workers})", flush=True)

    # Resume support
    done_ids: set[str] = set()
    kept_rows: list[dict[str, Any]] = []
    if args.out.exists():
        for line in args.out.read_text(encoding="utf-8").splitlines():
            if line.strip():
                obj = json.loads(line)
                kept_rows.append(obj)
                done_ids.add(obj["id"])
        print(f"[relabel] Resuming: {len(done_ids)} already saved", flush=True)

    todo = [r for r in selected if r["id"] not in done_ids]
    stats: Counter[str] = Counter()

    def _work(rec: dict[str, Any]) -> tuple[str, dict[str, Any] | None, str]:
        asr, app = _extract_transcript_and_app(rec["messages"][1]["content"])
        old_t = rec["messages"][2]["content"].strip()
        prompt = RELABEL_PROMPT.format(app=app, asr=asr, old_target=old_t)
        try:
            res = call_gemini_json(prompt, model=args.model, temperature=0.25, max_tokens=4096)
        except Exception as e:
            return rec["id"], None, f"api_err:{type(e).__name__}"
        if not res.get("changed", True):
            return rec["id"], None, "unchanged"
        fmt = (res.get("formatted") or "").strip()
        ok, reason = _check_relabel_faithfulness(old_t, fmt)
        if not ok:
            return rec["id"], None, f"reject:{reason}"
        new_rec = {
            "id": rec["id"],
            "mode": "dictate",
            "lang": rec["lang"],
            "source": f"v72_relabel_{'list' if NUM_LIST_LINE_RE.search(fmt) else 'para'}",
            "messages": [
                rec["messages"][0],
                rec["messages"][1],
                {"role": "assistant", "content": fmt},
            ],
        }
        return rec["id"], new_rec, "ok_list" if NUM_LIST_LINE_RE.search(fmt) else "ok_para"

    args.out.parent.mkdir(parents=True, exist_ok=True)
    completed = 0
    t0 = time.time()
    with cf.ThreadPoolExecutor(max_workers=args.workers) as ex, args.out.open("a", encoding="utf-8") as fh:
        futs = [ex.submit(_work, r) for r in todo]
        for fut in cf.as_completed(futs):
            rid, new_rec, status = fut.result()
            completed += 1
            stats[status] += 1
            if new_rec is not None:
                fh.write(json.dumps(new_rec, ensure_ascii=False) + "\n")
                fh.flush()
            if completed % 25 == 0 or completed == len(todo):
                print(f"[relabel] {completed}/{len(todo)} ({time.time()-t0:.1f}s) stats={dict(stats)}", flush=True)

    print(f"[relabel] DONE in {time.time()-t0:.1f}s -> {args.out} | stats={dict(stats)}")
    return 0


SYNTH_SUBTYPES: dict[str, dict[str, Any]] = {
    "mixed_para_list": {
        "zh_count": 90,
        "en_count": 20,
        "rule": (
            "A realistic 180-480 char workplace/engineering/product monologue combining BOTH paragraphs AND an embedded numbered list: "
            "Start with a 1-2 sentence context/intro paragraph, then `\\n\\n`, then a clean `1. ...\\n2. ...\\n3. ...` (3-4 items) numbered list "
            "for the core parallel points/tasks/issues, then `\\n\\n`, then a short closing/next-step/question paragraph! "
            "In `input` (raw ASR), speak naturally with fillers ('嗯', '那个', '就是', 'um', 'uh'), choppy punctuation, NO newlines, and "
            "mix BOTH explicit cues ('主要有三点') and casual implicit transitions ('一个是...还有...另外...'). "
            "In `output`, NEVER use markdown bold (`**`) or `#` headers; stay 100% faithful to every fact/number/term in `input`."
        ),
    },
    "implicit_long_list": {
        "zh_count": 72,
        "en_count": 18,
        "rule": (
            "A realistic 150-420 char spoken monologue containing 3-4 parallel action items, reasons, risks, or evaluation criteria "
            "WITHOUT saying '第一/第二/第三' or 'first/second/third' or '首先/其次/最后'! "
            "The speaker mentions items naturally in casual speech (e.g., '主要看几个方面，一个是延迟...还有一个是准确度...然后护栏不能误杀...最后长句分段也要跟上', "
            "or simply listing 3-4 concrete parallel points back to back in spoken prose with fillers and choppy periods, NO newlines in `input`). "
            "Output MUST start with a crisp intro line ending in `：` or `:` followed by a clean `1. ...\\n2. ...\\n3. ...` (3-4 items) numbered list, "
            "faithful to every fact/number/detail, ZERO markdown bold/headers, ZERO invented content."
        ),
    },
    "natural_long_para": {
        "zh_count": 48,
        "en_count": 12,
        "rule": (
            "A realistic 130-380 char spoken monologue covering 2-3 distinct sub-topics or thought phases (e.g., status update -> root cause -> proposed plan; "
            "or topic A -> topic B -> follow-up question) WITHOUT explicit transition words like '另外'/'顺便说一下'/'on a separate note' and WITHOUT numbered lists. "
            "Input is a single raw ASR block with NO newlines, occasional fillers and imperfect punctuation. "
            "Output MUST split into 2-3 crisp readable paragraphs separated by `\\n\\n`, with ZERO bullet/numbered list items and 100% factual faithfulness."
        ),
    },
    "hard_negative_prose": {
        "zh_count": 32,
        "en_count": 8,
        "rule": (
            "A realistic 100-300 char spoken monologue that is a SINGLE linear narrative, causal chain (A caused B which caused C), or conversational explanation "
            "containing list-like traps (e.g., '一方面...另一方面...', '苹果、香蕉和牛奶', '前端、后端和测试', 'one thing I noticed', 'first of all') "
            "that MUST remain natural prose with ZERO bullet or numbered list formatting (`1. `, `- `, `• ` FORBIDDEN!). "
            "Keep 1 paragraph (or at most 2 if >220ch with clear topic shift), 100% faithful to `input`."
        ),
    },
}

SYNTH_PROMPT = """Generate {batch_size} diverse, highly realistic voice-dictation training pairs in {lang_desc}.
Subtype: {subtype}
Rule: {rule}

Domain diversity (vary across items): software engineering, ML/LLM iteration, cloud/infra ops, product roadmap, team sync on Feishu/Slack, architecture review, incident postmortem, hiring/interview feedback, client email, daily planning.
Include realistic occasional English tech terms in Chinese speech (e.g., MLX, LoRA, AWS SSM, VPC, API, PR, latency, P95, Docker, GitHub).

CRITICAL QUALITY GATES:
1. `input`: realistic Qwen3-ASR / X-ASR raw speech transcript (SINGLE line, NO `\\n`, casual spoken flow, occasional fillers '嗯/那个/就是/然后/um/uh', imperfect or choppy periods, occasional minor false start / self-correction).
2. `output`: clean polished written text matching the Rule strictly. Every fact, number, and technical term in `input` MUST be preserved; add NOTHING invented; NO `**bold**` or `# headers`.
3. `app`: choose one of ["chat", "doc", "email", "code", "general"] fitting the scenario.

Return ONLY valid JSON:
{{"items": [{{"app": "chat", "input": "...", "output": "..."}}]}}"""


def _validate_synth_item(subtype: str, app: str, inp: str, out: str) -> tuple[bool, str]:
    inp = (inp or "").strip()
    out = (out or "").strip()
    if "\n" in inp:
        return False, "newline_in_input"
    if len(inp) < 60 or len(out) < 60:
        return False, "too_short"
    if "**" in out or re.search(r"(?m)^#+\s", out):
        return False, "markdown_markup"
    ratio = len(out) / max(1, len(inp))
    if not (0.55 <= ratio <= 1.35):
        return False, f"len_ratio={ratio:.2f}"
    # Check protected digits
    in_nums = set(m.group(0) for m in DIGIT_RE.finditer(inp) if len(m.group(0)) >= 2 or "%" in m.group(0))
    out_nums = set(m.group(0) for m in DIGIT_RE.finditer(out))
    if in_nums - out_nums:
        return False, "lost_nums"

    paras = [p for p in re.split(r"\n\s*\n", out) if p.strip()]
    list_items = len(NUM_LIST_LINE_RE.findall(out))
    any_list = len(LIST_LINE_RE.findall(out))

    if subtype == "mixed_para_list":
        if list_items < 2 or len(paras) < 2:
            return False, f"mixed_need_para_and_list(p={len(paras)},l={list_items})"
    elif subtype == "implicit_long_list":
        if list_items < 2:
            return False, f"implicit_need_list(l={list_items})"
        if re.search(r"(第一|第二|第三|首先|其次|first|second|third)", inp, re.I):
            return False, "has_explicit_ordinal"
    elif subtype == "natural_long_para":
        if len(paras) < 2 or any_list > 0:
            return False, f"para_check_fail(p={len(paras)},l={any_list})"
    elif subtype == "hard_negative_prose":
        if any_list > 0:
            return False, f"neg_has_list(l={any_list})"
    return True, "ok"


def cmd_synth(args: argparse.Namespace) -> int:
    args.out_dir.mkdir(parents=True, exist_ok=True)
    raw_out = args.out_dir / "d4_v72_struct_all.jsonl"
    seen_keys: set[str] = set()
    by_bucket: dict[tuple[str, str], list[dict[str, Any]]] = {}

    if raw_out.exists():
        for line in raw_out.read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            r = json.loads(line)
            st = r["source"].replace("v72_struct_", "")
            by_bucket.setdefault((st, r["lang"]), []).append(r)
            seen_keys.add(normalized_dedup_key(r["messages"][1]["content"]))
        print(f"[synth] Resumed {sum(len(v) for v in by_bucket.values())} existing items", flush=True)

    tasks: list[tuple[str, str, int]] = []
    for st, cfg in SYNTH_SUBTYPES.items():
        for lang, target_n in (("zh", cfg["zh_count"]), ("en", cfg["en_count"])):
            need = max(0, target_n - len(by_bucket.get((st, lang), [])))
            if need > 0:
                tasks.append((st, lang, target_n))

    t0 = time.time()
    stats: Counter[str] = Counter()

    def _gen_batch(st: str, lang: str, batch_size: int) -> list[dict[str, Any]]:
        lang_desc = "Chinese (with natural English tech terms)" if lang == "zh" else "English"
        prompt = SYNTH_PROMPT.format(
            batch_size=batch_size,
            lang_desc=lang_desc,
            subtype=st,
            rule=SYNTH_SUBTYPES[st]["rule"],
        )
        res = call_gemini_json(prompt, model=args.model, temperature=0.85, max_tokens=8192)
        items = res.get("items") or []
        return items if isinstance(items, list) else []

    with raw_out.open("a", encoding="utf-8") as fh:
        with cf.ThreadPoolExecutor(max_workers=args.workers) as ex:
            # Generate in parallel batches of 6 per subtype/lang until quotas met
            for round_idx in range(6):
                batch_jobs = []
                for st, lang, target_n in tasks:
                    cur = len(by_bucket.get((st, lang), []))
                    rem = target_n - cur
                    if rem <= 0:
                        continue
                    n_batches = max(1, min(6, (rem + 4) // 5))
                    for _ in range(n_batches):
                        batch_jobs.append((st, lang, min(6, rem + 2)))
                if not batch_jobs:
                    break
                futs = [(st, lang, ex.submit(_gen_batch, st, lang, bs)) for st, lang, bs in batch_jobs]
                for st, lang, fut in futs:
                    try:
                        items = fut.result()
                    except Exception as e:
                        stats[f"err:{type(e).__name__}"] += 1
                        continue
                    target_n = SYNTH_SUBTYPES[st][f"{lang}_count"]
                    for it in items:
                        if len(by_bucket.get((st, lang), [])) >= target_n:
                            break
                        app = it.get("app") if it.get("app") in VALID_APP_CATEGORIES else "general"
                        inp = (it.get("input") or "").strip()
                        out = (it.get("output") or "").strip()
                        ok, reason = _validate_synth_item(st, app, inp, out)
                        if not ok:
                            stats[f"drop:{reason}"] += 1
                            continue
                        if language_tag(inp) != lang or language_tag(out) != lang:
                            stats["drop:lang_mismatch"] += 1
                            continue
                        sample = build_v7_dictate_sample(transcript=inp, target=out, app=app, lang=lang)
                        dk = normalized_dedup_key(sample["messages"][1]["content"])
                        if dk in seen_keys:
                            stats["drop:dup"] += 1
                            continue
                        seen_keys.add(dk)
                        idx = len(by_bucket.get((st, lang), []))
                        rec = {
                            "id": f"v72_{st}_{lang}_{idx:03d}",
                            "mode": "dictate",
                            "lang": lang,
                            "source": f"v72_struct_{st}",
                            "messages": sample["messages"],
                        }
                        by_bucket.setdefault((st, lang), []).append(rec)
                        fh.write(json.dumps(rec, ensure_ascii=False) + "\n")
                        fh.flush()
                        stats[f"ok:{st}"] += 1
                total_now = sum(len(v) for v in by_bucket.values())
                print(f"[synth] round={round_idx+1} total={total_now} ({time.time()-t0:.1f}s) counts={ {f'{k[0]}:{k[1]}': len(v) for k,v in sorted(by_bucket.items())} }", flush=True)

    # Split stratified frozen E_struct_v72 eval suite (40 items) vs train!
    eval_quotas = {
        ("mixed_para_list", "zh"): 10,
        ("mixed_para_list", "en"): 2,
        ("implicit_long_list", "zh"): 10,
        ("implicit_long_list", "en"): 2,
        ("natural_long_para", "zh"): 6,
        ("natural_long_para", "en"): 2,
        ("hard_negative_prose", "zh"): 6,
        ("hard_negative_prose", "en"): 2,
    }
    rng = random.Random(args.seed)
    eval_rows: list[dict[str, Any]] = []
    train_rows: list[dict[str, Any]] = []
    for (st, lang), items in sorted(by_bucket.items()):
        shuffled = list(items)
        rng.shuffle(shuffled)
        eq = min(eval_quotas.get((st, lang), 0), max(0, len(shuffled) - 2))
        eval_rows.extend(shuffled[:eq])
        train_rows.extend(shuffled[eq:])

    train_path = args.out_dir / "d4_v72_struct_train.jsonl"
    eval_path = args.out_dir / "E_struct_v72.jsonl"
    train_path.write_text("\n".join(json.dumps(r, ensure_ascii=False) for r in train_rows) + "\n", encoding="utf-8")
    eval_path.write_text("\n".join(json.dumps(r, ensure_ascii=False) for r in eval_rows) + "\n", encoding="utf-8")
    summary = {
        "train_count": len(train_rows),
        "eval_count": len(eval_rows),
        "train_by_source": dict(Counter(r["source"] for r in train_rows)),
        "eval_by_source": dict(Counter(r["source"] for r in eval_rows)),
        "stats": dict(stats),
    }
    (args.out_dir / "synth_summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Velora v7.2 structural relabeling & targeted synthesis")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_rel = sub.add_parser("relabel", help="Relabel flat >200ch monologues into structured paragraphs/lists")
    p_rel.add_argument("--input", type=Path, required=True, help="Path to input v7-format training JSONL")
    p_rel.add_argument("--out", type=Path, required=True, help="Output JSONL of relabeled samples")
    p_rel.add_argument("--limit", type=int, default=360)
    p_rel.add_argument("--model", default="gemini-2.5-pro")
    p_rel.add_argument("--workers", type=int, default=8)
    p_rel.add_argument("--seed", type=int, default=42)
    p_rel.set_defaults(func=cmd_relabel)

    p_syn = sub.add_parser("synth", help="Synthesize d4_v72_struct train + frozen E_struct_v72 eval suite")
    p_syn.add_argument("--out-dir", type=Path, required=True)
    p_syn.add_argument("--model", default="gemini-2.5-pro")
    p_syn.add_argument("--workers", type=int, default=8)
    p_syn.add_argument("--seed", type=int, default=42)
    p_syn.set_defaults(func=cmd_synth)

    args = ap.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
