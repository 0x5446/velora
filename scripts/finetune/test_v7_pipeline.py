#!/usr/bin/env python3
"""Unit tests for Velora v7 prompt parity, journal analyzer, and Typeless distillation exporter."""
from __future__ import annotations

import json
import re
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import analyze_velora_journal as journal_mod
import export_typeless_corpus as typeless_mod
import v7_prompt


class TestV7PromptSwiftParity(unittest.TestCase):
    """Cross-checks Python v7 prompt constants against Swift source of truth."""

    def test_system_prompts_match_swift_source_byte_for_byte(self) -> None:
        swift_text = (REPO_ROOT / "Velora/Sources/Velora/SpeculativePolish.swift").read_text(encoding="utf-8")

        def extract_swift_concat(var_name: str) -> str:
            pattern = rf"public static let {var_name}\s*=\s*(.*?)(?:\n\n|\n    ///)"
            match = re.search(pattern, swift_text, flags=re.S)
            self.assertIsNotNone(match, f"Could not locate {var_name} in SpeculativePolish.swift")
            parts = re.findall(r'"((?:[^"\\]|\\.)*)"', match.group(1))
            self.assertTrue(parts)
            return "".join(parts)

        self.assertEqual(v7_prompt.V7_DICTATE_SYSTEM_PROMPT, extract_swift_concat("v7DictateSystemPrompt"))
        self.assertEqual(v7_prompt.V7_TRANSLATE_SYSTEM_PROMPT, extract_swift_concat("v7TranslateSystemPrompt"))
        self.assertEqual(v7_prompt.V7_COMMAND_SYSTEM_PROMPT, extract_swift_concat("v7CommandSystemPrompt"))

    def test_v7_user_messages_match_contract(self) -> None:
        msg_no_terms = v7_prompt.v7_dictate_user_message("嗯那个明天开会", app="chat")
        self.assertEqual(
            msg_no_terms,
            "<mode>dictate</mode><lang>zh</lang><app>chat</app>\n<transcript>嗯那个明天开会</transcript>",
        )

        msg_with_terms = v7_prompt.v7_dictate_user_message(
            "打开 Xcode 的 build settings",
            app="code",
            terms=["Velora", "Xcode", "Velora"],
        )
        self.assertEqual(
            msg_with_terms,
            "<mode>dictate</mode><lang>zh</lang><app>code</app>\n"
            "<terms>Velora, Xcode</terms>\n"
            "<transcript>打开 Xcode 的 build settings</transcript>",
        )

        tr_with_terms = v7_prompt.v7_translate_user_message(
            "请确认 Velora 2.0 的发布计划。",
            source_language="zh",
            target_language="en",
            terms=["Velora"],
        )
        self.assertEqual(
            tr_with_terms,
            "<mode>translate</mode><lang>zh</lang><target>en</target>\n"
            "<terms>Velora</terms>\n"
            "<text>请确认 Velora 2.0 的发布计划。</text>",
        )

        tr_no_terms = v7_prompt.v7_translate_user_message(
            "Ship it today.",
            source_language="auto",
            target_language="zh",
        )
        self.assertEqual(
            tr_no_terms,
            "<mode>translate</mode><lang>en</lang><target>zh</target>\n<text>Ship it today.</text>",
        )

    def test_app_category_classifier_matches_swift_rules(self) -> None:
        self.assertEqual(v7_prompt.classify_app_category("com.electron.lark"), "chat")
        self.assertEqual(v7_prompt.classify_app_category("com.apple.mail"), "email")
        self.assertEqual(v7_prompt.classify_app_category("notion.id"), "doc")
        self.assertEqual(v7_prompt.classify_app_category("com.googlecode.iterm2"), "code")
        self.assertEqual(v7_prompt.classify_app_category("com.raycast.macos"), "search")
        self.assertEqual(v7_prompt.classify_app_category("com.google.Chrome", "velora/pulls - GitHub"), "code")
        self.assertEqual(v7_prompt.classify_app_category("com.apple.Safari", "Inbox - Gmail"), "email")
        self.assertEqual(v7_prompt.classify_app_category("com.electron.lark", overrides={"com.electron.lark": "email"}), "email")


class TestAnalyzeVeloraJournal(unittest.TestCase):
    def test_ab_stratified_latency_and_hard_case_mining(self) -> None:
        records = [
            {
                "kind": "ab_asr_choice",
                "session_id": "s1",
                "at": "2026-12-08T08:00:00Z",
                "lang": "zh",
                "app_bundle": "com.googlecode.iterm2",
                "first_finished_side": "xasr",
                "winner": "xasr",
                "inserted_text": "上屏后检查一下 Velora。",
                "track_a": {
                    "engine": "xasr",
                    "asr_ms": 60,
                    "polish_ms": 200,
                    "total_ms": 260,
                    "asr_text": "商品后检查一下 Velora",
                    "polished_text": "商品后检查一下 Velora。",
                },
                "track_b": {
                    "engine": "qwen3_chunked",
                    "asr_ms": 180,
                    "polish_ms": 220,
                    "total_ms": 400,
                    "asr_text": "上屏后检查一下 Velora",
                    "polished_text": "上屏后检查一下 Velora。",
                },
            },
            {
                "kind": "ab_asr_choice",
                "session_id": "s2",
                "at": "2026-12-08T08:05:00Z",
                "lang": "zh",
                "app_bundle": "com.tinyspeck.slackmacgap",
                "first_finished_side": "qwen3_chunked",
                "winner": "qwen3_chunked",
                "inserted_text": "这个数据相当漂亮。",
                "track_a": {"engine": "xasr", "asr_ms": 90, "polish_ms": 300, "total_ms": 390, "asr_text": "这个数据相当漂亮", "polished_text": "这个数据相当漂亮。"},
                "track_b": {"engine": "qwen3_chunked", "asr_ms": 150, "polish_ms": 210, "total_ms": 360, "asr_text": "这个数据相当漂亮", "polished_text": "这个数据相当漂亮。"},
            },
            {
                "kind": "insertion",
                "session_id": "s3",
                "at": "2026-12-08T08:10:00Z",
                "mode": "input",
                "app_bundle": "com.electron.lark",
                "asr_text": "我们这周先用 typescript 积累数据",
                "polished_text": "我们这周先用 TypeScript 积累数据。",
                "compose_warnings": [],
                "compose_fallback": False,
            },
            {
                "kind": "post_insert_edit",
                "session_id": "s3",
                "at": "2026-12-08T08:10:05Z",
                "user_final_span": "我们这周先用 Typeless 积累数据。",
                "is_rewrite": False,
                "edit_blocks": [{"type": "asr_fix", "before": "TypeScript", "after": "Typeless"}],
            },
        ]

        ab = journal_mod.analyze_ab_records(records)
        self.assertEqual(ab["total_ab_samples"], 2)
        self.assertEqual(ab["inline_edited_before_insert"], 1)
        self.assertEqual(ab["wins"], {"xasr": 1, "qwen3_chunked": 1})
        self.assertEqual(ab["pure_first_side_latency_ms"]["xasr"]["total_ms"]["p50"], 260.0)
        self.assertEqual(ab["pure_first_side_latency_ms"]["qwen3_chunked"]["total_ms"]["p50"], 360.0)

        hard_cases, v7_samples = journal_mod.extract_hard_cases_and_v7(records)
        self.assertEqual(len(hard_cases), 2)
        self.assertEqual(len(v7_samples), 2)
        sources = {s["meta"]["source"] for s in v7_samples}
        self.assertEqual(sources, {"velora_post_insert_edit", "velora_ab_inline_edit"})
        chat_sample = [s for s in v7_samples if s["meta"]["session_id"] == "s3"][0]
        self.assertIn("<app>chat</app>", chat_sample["messages"][1]["content"])
        self.assertEqual(chat_sample["messages"][2]["content"], "我们这周先用 Typeless 积累数据。")


class TestExportTypelessCorpus(unittest.TestCase):
    def _create_mock_typeless_db(self, db_path: Path, audio_dir: Path) -> None:
        conn = sqlite3.connect(db_path)
        conn.execute(
            """
            CREATE TABLE history_v2 (
                id TEXT PRIMARY KEY,
                user_id TEXT,
                status TEXT,
                mode TEXT,
                refined_text TEXT,
                duration REAL,
                created_at TEXT,
                updated_at TEXT,
                audio_local_path TEXT,
                app_version TEXT,
                mode_meta BLOB
            )
            """
        )
        audio_dir.mkdir(parents=True, exist_ok=True)
        rows = [
            ("id-1", "secret-uid", "completed", "voice_transcript", "今天先对齐发布计划。", 2.8, "2026-12-01T10:00:00Z", {"ai_result": {"refined_text": "今天先对齐发布计划。"}}),
            ("id-2", "secret-uid", "dismissed", "voice_transcript", "这条不要导出", 1.2, "2026-12-01T10:05:00Z", {}),
            ("id-3", "secret-uid", "completed", "voice_translation", "Let's align on the release plan today.", 3.1, "2026-12-02T10:00:00Z", {"output_language": "en", "ai_result": {}}),
            ("id-4", "secret-uid", "completed", "voice_transcript", "我们需要蒸馏上一代的润色能力。", 4.0, "2026-12-03T10:00:00Z", {}),
            ("id-5", "secret-uid", "completed", "voice_transcript", "下周直接跑训练和评测。", 3.0, "2026-12-04T10:00:00Z", {}),
            ("id-6", "secret-uid", "completed", "voice_transcript", "把延迟压在 400 毫秒以内。", 2.5, "2026-12-05T10:00:00Z", {}),
            ("id-7", "secret-uid", "completed", "voice_transcript", "注意保护中英混说的专有名词。", 3.2, "2026-12-06T10:00:00Z", {}),
        ]
        for rid, uid, status, mode, text, dur, created, meta in rows:
            ogg = audio_dir / f"{rid}.ogg"
            ogg.write_bytes(b"OggS-mock")
            conn.execute(
                "INSERT INTO history_v2 VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (rid, uid, status, mode, text, dur, created, created, str(ogg), "mac_2.15.0", json.dumps(meta).encode("utf-8")),
            )
        conn.commit()
        conn.close()

    def test_readonly_export_and_chronological_v7_build(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            db_path = root / "typeless.db"
            self._create_mock_typeless_db(db_path, root / "Recordings")

            exported = typeless_mod.read_typeless_db(db_path)
            self.assertEqual(len(exported), 6)
            self.assertTrue(all(r["id"] != "id-2" for r in exported))
            # Never leak user_id into exported records.
            self.assertTrue(all("user_id" not in r for r in exported))
            tr_row = [r for r in exported if r["id"] == "id-3"][0]
            self.assertEqual(tr_row["mode"], "translate")
            self.assertEqual(tr_row["output_language"], "en")

            # Build paired local ASR transcripts (2 engines for id-1 to verify zero group leakage).
            asr_by_id = {
                "id-1": [
                    {"id": "id-1", "asr_engine": "xasr", "asr_text": "嗯今天先对齐发布计划", "app": "chat"},
                    {"id": "id-1", "asr_engine": "qwen3_1.7b", "asr_text": "今天先对齐发布计划啊", "app": "chat"},
                ],
                "id-3": [{"id": "id-3", "asr_engine": "qwen3_1.7b", "asr_text": "今天我们先对齐一下发布计划"}],
                "id-4": [{"id": "id-4", "asr_engine": "xasr", "asr_text": "我们需要蒸馏上一代的润色能力"}],
                "id-5": [{"id": "id-5", "asr_engine": "xasr", "asr_text": "下周直接跑训练和评测"}],
                "id-6": [{"id": "id-6", "asr_engine": "xasr", "asr_text": "把延迟压在四百毫秒以内"}],
                "id-7": [{"id": "id-7", "asr_engine": "xasr", "asr_text": "注意保护中英混说的专有名词"}],
            }

            train, valid, eval_set, summary = typeless_mod.build_v7_distillation_splits(
                exported, asr_by_id, valid_ratio=0.15, eval_ratio=0.20
            )
            self.assertEqual(summary["utterance_groups"], 6)
            self.assertGreaterEqual(len(train), 4)
            self.assertEqual(len(valid), 1)
            self.assertEqual(len(eval_set), 1)
            # Chronologically newest utterance (`id-7`) is held out in eval.
            self.assertEqual(eval_set[0]["meta"]["id"], "id-7")
            # Both engine views of `id-1` stay together in train (no leakage).
            train_ids = [s["meta"]["id"] for s in train]
            self.assertEqual(train_ids.count("id-1"), 2)
            # Translation sample uses v7 translate system prompt & tags.
            tr_samples = [s for s in train + valid + eval_set if s["meta"]["id"] == "id-3"]
            self.assertEqual(len(tr_samples), 1)
            self.assertEqual(tr_samples[0]["messages"][0]["content"], v7_prompt.V7_TRANSLATE_SYSTEM_PROMPT)
            self.assertIn("<mode>translate</mode><lang>zh</lang><target>en</target>", tr_samples[0]["messages"][1]["content"])


if __name__ == "__main__":
    unittest.main()
