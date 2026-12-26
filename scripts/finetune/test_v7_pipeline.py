#!/usr/bin/env python3
"""Unit tests for Velora v7 prompt parity and local journal analyzer."""
from __future__ import annotations

import json
import re
import sys
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import analyze_velora_journal as journal_mod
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
        self.assertEqual(v7_prompt.V72_DICTATE_SYSTEM_PROMPT, extract_swift_concat("v72DictateSystemPrompt"))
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
        self.assertIn("<terms>Typeless</terms>", chat_sample["messages"][1]["content"])
        self.assertEqual(chat_sample["messages"][2]["content"], "我们这周先用 Typeless 积累数据。")

    def test_journal_hygiene_dedup_cutoff_and_translate_review(self) -> None:
        records = [
            # Session s10 has BOTH ab_asr_choice inline edit AND post_insert_edit -> post_insert supersedes.
            {
                "kind": "ab_asr_choice",
                "session_id": "s10",
                "at": "2026-12-08T09:00:00Z",
                "app_bundle": "com.electron.lark",
                "winner": "xasr",
                "inserted_text": "明天麻烦帮我们看下 A10 服务器的情况。",
                "track_a": {"asr_text": "明天麻烦帮我们看下 a 十服务器的情况", "polished_text": "明天麻烦帮我们看下 A十 服务器的情况。"},
                "track_b": {"asr_text": "明天麻烦帮我们看下 A10 服务器的情况", "polished_text": "明天麻烦帮我们看下 A10 服务器的情况。"},
            },
            {
                "kind": "insertion",
                "session_id": "s10",
                "at": "2026-12-08T09:00:01Z",
                "mode": "input",
                "app_bundle": "com.electron.lark",
                "asr_text": "明天麻烦帮我们看下 a 十服务器的情况",
                "polished_text": "明天麻烦帮我们看下 A十 服务器的情况。",
                "final_text": "明天麻烦帮我们看下 a 十服务器的情况",
                "compose_fallback": True,
                "compose_warnings": ["excessive_rewrite"],
            },
            {
                "kind": "post_insert_edit",
                "session_id": "s10",
                "at": "2026-12-08T09:00:05Z",
                "inserted_text": "明天麻烦帮我们看下 a 十服务器的情况",
                "user_final_span": "明天麻烦帮我们看下 A10 服务器的情况。",
                "is_rewrite": False,
                "edit_blocks": [{"type": "asr_fix", "before": "a 十", "after": "A10"}],
            },
            # Pure tail-append edit must be filtered out.
            {
                "kind": "insertion",
                "session_id": "s11",
                "at": "2026-12-08T09:10:00Z",
                "mode": "input",
                "app_bundle": "com.electron.lark",
                "asr_text": "今天先到这里",
                "polished_text": "今天先到这里。",
            },
            {
                "kind": "post_insert_edit",
                "session_id": "s11",
                "at": "2026-12-08T09:10:05Z",
                "inserted_text": "今天先到这里。",
                "user_final_span": "今天先到这里。明天再聊",
                "is_rewrite": False,
                "edit_blocks": [{"type": "content", "before": "", "after": "明天再聊"}],
            },
            # Translate review edits: accepted target kept, rejected (inserted=source) skipped, cutoff respected.
            {
                "kind": "translate_review_edit",
                "at": "2026-12-08T09:20:00Z",
                "inserted": "target",
                "language_pair": "zh-en",
                "source_before": "请确认发布计划。",
                "source_after": "请确认发布计划。",
                "target_before": "Please confirm release plan.",
                "target_after": "Please confirm the release plan.",
            },
            {
                "kind": "translate_review_edit",
                "at": "2026-12-08T09:21:00Z",
                "inserted": "source",
                "language_pair": "en-zh",
                "source_before": "Check A10 status.",
                "source_after": "Check A10 status.",
                "target_before": "检查 A10 状态。",
                "target_after": "查看 A10 状态。",
            },
            # Event after cutoff must be excluded.
            {
                "kind": "translate_review_edit",
                "at": "2026-12-15T00:00:00Z",
                "inserted": "target",
                "language_pair": "zh-en",
                "source_before": "后半周的数据。",
                "source_after": "后半周的数据。",
                "target_before": "Later week data.",
                "target_after": "Data from later in the week.",
            },
        ]

        _, v7_samples = journal_mod.extract_hard_cases_and_v7(records, before_iso="2026-12-12T00:00:00Z")
        self.assertEqual(len(v7_samples), 2)
        s10_samples = [s for s in v7_samples if s["meta"].get("session_id") == "s10"]
        self.assertEqual(len(s10_samples), 1)
        self.assertEqual(s10_samples[0]["meta"]["source"], "velora_post_insert_edit")
        self.assertIn("<terms>A10</terms>", s10_samples[0]["messages"][1]["content"])
        tr_samples = [s for s in v7_samples if s["meta"].get("source") == "velora_translate_review_edit"]
        self.assertEqual(len(tr_samples), 1)
        self.assertEqual(tr_samples[0]["messages"][0]["content"], v7_prompt.V7_TRANSLATE_SYSTEM_PROMPT)
        self.assertIn("<mode>translate</mode><lang>zh</lang><target>en</target>", tr_samples[0]["messages"][1]["content"])
        self.assertEqual(tr_samples[0]["messages"][2]["content"], "Please confirm the release plan.")


if __name__ == "__main__":
    unittest.main()
