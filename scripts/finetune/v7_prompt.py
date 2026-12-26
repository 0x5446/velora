#!/usr/bin/env python3
"""Canonical Velora v7 prompt contract & app-category classifier in Python.

Kept 100% byte-identical to:
  - Velora/Sources/Velora/SpeculativePolish.swift
  - Velora/Sources/Velora/AppCategoryClassifier.swift

Used by both training dataset builders (synthetic data generation, Velora journal
hard-case mining) and offline eval harnesses so training and inference contracts
never drift.
"""
from __future__ import annotations

import re
import unicodedata
from typing import Iterable, Optional

V7_DICTATE_SYSTEM_PROMPT = (
    "Rewrite the dictated speech transcript as clean written text: remove fillers, "
    "repetitions and false starts, apply the speaker's self-corrections, fix obvious recognition errors "
    "(using <terms> only when the speech clearly matches), format explicit lists and paragraphs appropriately, "
    "keep the meaning and tone for <app>, add nothing."
)

V72_DICTATE_SYSTEM_PROMPT = (
    "Rewrite the dictated speech transcript as clean written text: remove fillers, "
    "repetitions and false starts, apply the speaker's self-corrections, fix obvious recognition errors "
    "(using <terms> only when the speech clearly matches), organize distinct topics into paragraphs "
    "and parallel points into clean numbered lists when helpful, keep the meaning and tone for <app>, add nothing."
)

V7_TRANSLATE_SYSTEM_PROMPT = (
    "Translate the text into the target language faithfully and naturally, keeping tone, formatting, and every detail."
)

V7_COMMAND_SYSTEM_PROMPT = (
    "Apply the spoken instruction to the selected text (or write new text if nothing is selected). "
    "First line: <delivery>replace|insert|notify</delivery>; then the result."
)

VALID_APP_CATEGORIES = ("general", "chat", "email", "doc", "code", "search")

_CHAT_BUNDLE_PREFIXES = (
    "com.electron.lark",
    "com.bytedance.feishu",
    "com.tinyspeck.slackmacgap",
    "com.tencent.xinWeChat",
    "com.tencent.qq",
    "com.apple.MobileSMS",
    "ru.keepcoder.Telegram",
    "org.telegram.desktop",
    "com.hnc.Discord",
    "net.whatsapp.WhatsApp",
    "com.microsoft.teams",
    "com.facebook.archon",
    "com.linear",
    "us.zoom.xos",
)

_EMAIL_BUNDLE_PREFIXES = (
    "com.apple.mail",
    "com.readdle.smartemail",
    "com.mimestream.Mimestream",
    "com.superhuman.electron",
    "com.microsoft.Outlook",
    "org.mozilla.thunderbird",
    "com.freron.MailMate",
    "com.postbox-inc.postbox",
)

_DOC_BUNDLE_PREFIXES = (
    "notion.id",
    "md.obsidian",
    "com.apple.Notes",
    "com.apple.iWork.Pages",
    "com.microsoft.Word",
    "com.lukilabs.lukiapp",
    "net.shinyfrog.bear",
    "abnerworks.Typora",
    "com.ulyssesapp.mac",
    "com.evernote.Evernote",
    "com.logseq.logseq",
    "com.apple.TextEdit",
)

_CODE_BUNDLE_PREFIXES = (
    "com.apple.dt.Xcode",
    "com.todesktop.230313mzl4w4u92",
    "com.microsoft.VSCode",
    "com.exafunction.windsurf",
    "dev.zed.Zed",
    "com.mitchellh.ghostty",
    "com.googlecode.iterm2",
    "com.apple.Terminal",
    "dev.warp.Warp-Stable",
    "org.alacritty",
    "net.kovidgoyal.kitty",
    "com.jetbrains.",
    "com.sublimetext.",
    "com.github.GitHubClient",
    "com.google.antigravity",
    "com.anthropic.claudefordesktop",
)

_SEARCH_BUNDLE_PREFIXES = (
    "com.raycast.macos",
    "com.runningwithcrayons.Alfred",
    "com.apple.Spotlight",
)

_BROWSER_BUNDLE_PREFIXES = (
    "com.apple.Safari",
    "com.google.Chrome",
    "company.thebrowser.Browser",
    "company.thebrowser.dia",
    "com.brave.Browser",
    "com.microsoft.edgemac",
    "org.mozilla.firefox",
    "com.operasoftware.Opera",
    "com.vivaldi.Vivaldi",
)


def _matches_any_prefix(lowered_bundle: str, prefixes: tuple[str, ...]) -> bool:
    return any(lowered_bundle.startswith(p.lower()) for p in prefixes)


def classify_app_category(
    bundle_identifier: Optional[str],
    window_title: str = "",
    overrides: Optional[dict[str, str]] = None,
) -> str:
    """Mirrors `VeloraAppCategoryClassifier.classify` in AppCategoryClassifier.swift."""
    raw = (bundle_identifier or "").strip()
    if not raw:
        return "general"

    if overrides:
        if raw in overrides and overrides[raw] in VALID_APP_CATEGORIES:
            return overrides[raw]
        lower_raw = raw.lower()
        for k, v in overrides.items():
            if k.lower() == lower_raw and v in VALID_APP_CATEGORIES:
                return v

    lower = raw.lower()
    if _matches_any_prefix(lower, _CODE_BUNDLE_PREFIXES):
        return "code"
    if _matches_any_prefix(lower, _CHAT_BUNDLE_PREFIXES):
        return "chat"
    if _matches_any_prefix(lower, _EMAIL_BUNDLE_PREFIXES):
        return "email"
    if _matches_any_prefix(lower, _DOC_BUNDLE_PREFIXES):
        return "doc"
    if _matches_any_prefix(lower, _SEARCH_BUNDLE_PREFIXES):
        return "search"
    if _matches_any_prefix(lower, _BROWSER_BUNDLE_PREFIXES):
        return _classify_browser_window(window_title)
    return "general"


def _classify_browser_window(window_title: str) -> str:
    title = (window_title or "").lower()
    if not title:
        return "general"
    if any(k in title for k in ("gmail", "outlook", "proton mail", "fastmail", "inbox -", "收件箱", "写邮件", "foxmail")):
        return "email"
    if any(k in title for k in ("slack", "feishu", "lark", "飞书", "discord", "telegram", "whatsapp", "messenger", "teams", "wechat")):
        return "chat"
    if any(k in title for k in ("github", "gitlab", "pull request", "stack overflow", "localhost:", "127.0.0.1", "leetcode", "linear")):
        return "code"
    if any(k in title for k in ("google docs", "notion", "confluence", "云文档", "飞书文档", "语雀", "dropbox paper", "coda", "overleaf", "craft")):
        return "doc"
    if any(k in title for k in ("google search", "- google 搜索", "- google", "perplexity", "bing", "duckduckgo", "百度一下")):
        return "search"
    return "general"


def language_tag(transcript: str) -> str:
    """Mirrors `SpeculativePolishAssets.languageTag(transcript:)` exactly.

    Returns `'zh'` when Han characters make up at least 30% of units
    (each Han char, each non-Han letter word), else `'en'`.
    """
    han = 0
    words = 0
    in_word = False
    for ch in transcript:
        cp = ord(ch)
        if 0x4E00 <= cp <= 0x9FFF:
            han += 1
            in_word = False
        elif unicodedata.category(ch).startswith("L"):
            if not in_word:
                words += 1
                in_word = True
        else:
            in_word = False
    units = han + words
    return "zh" if (units > 0 and han / units >= 0.3) else "en"


def normalize_lang_code(code: Optional[str]) -> str:
    raw = (code or "").strip().lower().replace("_", "-")
    if not raw:
        return ""
    mapping = {
        "chinese": "zh",
        "mandarin": "zh",
        "zh-cn": "zh",
        "zh-hans": "zh",
        "zh-tw": "zh",
        "zh-hant": "zh",
        "english": "en",
        "en-us": "en",
        "en-gb": "en",
        "japanese": "ja",
        "ja-jp": "ja",
        "korean": "ko",
        "ko-kr": "ko",
        "french": "fr",
        "german": "de",
        "spanish": "es",
    }
    if raw in mapping:
        return mapping[raw]
    return raw.split("-", 1)[0]


def _clean_terms(terms: Optional[Iterable[str]]) -> list[str]:
    if not terms:
        return []
    out: list[str] = []
    seen: set[str] = set()
    for t in terms:
        cleaned = (t or "").strip()
        if cleaned and cleaned not in seen:
            seen.add(cleaned)
            out.append(cleaned)
    return out


def v7_dictate_user_message(
    transcript: str,
    app: str = "general",
    terms: Optional[Iterable[str]] = None,
    lang: Optional[str] = None,
) -> str:
    """Mirrors `SpeculativePolishAssets.userMessage(transcript:format:.v7:context:)`."""
    resolved_lang = normalize_lang_code(lang) if lang else ""
    if resolved_lang in ("", "auto", "und", "unknown"):
        resolved_lang = language_tag(transcript)
    resolved_app = app if app in VALID_APP_CATEGORIES else "general"
    header = f"<mode>dictate</mode><lang>{resolved_lang}</lang><app>{resolved_app}</app>\n"
    cleaned = _clean_terms(terms)
    if cleaned:
        return f"{header}<terms>{', '.join(cleaned)}</terms>\n<transcript>{transcript}</transcript>"
    return f"{header}<transcript>{transcript}</transcript>"


def v7_translate_user_message(
    text: str,
    source_language: str,
    target_language: str,
    terms: Optional[Iterable[str]] = None,
) -> str:
    """Mirrors `SpeculativePolishAssets.translateUserMessage(..., format: .v7, terms:)`."""
    src = normalize_lang_code(source_language)
    if src in ("", "auto", "und", "unknown"):
        src = language_tag(text)
    tgt = normalize_lang_code(target_language) or ("en" if src == "zh" else "zh")
    header = f"<mode>translate</mode><lang>{src}</lang><target>{tgt}</target>\n"
    cleaned = _clean_terms(terms)
    if cleaned:
        return f"{header}<terms>{', '.join(cleaned)}</terms>\n<text>{text}</text>"
    return f"{header}<text>{text}</text>"


def v7_command_user_message(
    selection: str,
    instruction: str,
    language: Optional[str] = None,
) -> str:
    """Mirrors `SpeculativePolishAssets.commandUserMessage(selection:instruction:language:)`."""
    lang = normalize_lang_code(language)
    if lang in ("", "auto", "und", "unknown"):
        lang = language_tag(instruction)
    return (
        f"<mode>command</mode><lang>{lang}</lang>\n"
        f"<selection>{selection}</selection>\n"
        f"<instruction>{instruction}</instruction>"
    )


def build_v7_dictate_sample(
    transcript: str,
    target: str,
    app: str = "general",
    terms: Optional[Iterable[str]] = None,
    lang: Optional[str] = None,
    meta: Optional[dict] = None,
) -> dict:
    sample: dict = {
        "messages": [
            {"role": "system", "content": V7_DICTATE_SYSTEM_PROMPT},
            {
                "role": "user",
                "content": v7_dictate_user_message(
                    transcript=transcript, app=app, terms=terms, lang=lang
                ),
            },
            {"role": "assistant", "content": target},
        ]
    }
    if meta:
        sample["meta"] = meta
    return sample


def build_v7_translate_sample(
    source_text: str,
    target_text: str,
    source_language: str,
    target_language: str,
    terms: Optional[Iterable[str]] = None,
    meta: Optional[dict] = None,
) -> dict:
    sample: dict = {
        "messages": [
            {"role": "system", "content": V7_TRANSLATE_SYSTEM_PROMPT},
            {
                "role": "user",
                "content": v7_translate_user_message(
                    text=source_text,
                    source_language=source_language,
                    target_language=target_language,
                    terms=terms,
                ),
            },
            {"role": "assistant", "content": target_text},
        ]
    }
    if meta:
        sample["meta"] = meta
    return sample


def char_edit_ratio(a: str, b: str) -> float:
    """Normalized Levenshtein distance in [0, 1]."""
    if a == b:
        return 0.0
    m, n = len(a), len(b)
    if m == 0 or n == 0:
        return 1.0
    prev = list(range(n + 1))
    for i, ca in enumerate(a, start=1):
        curr = [i] + [0] * n
        for j, cb in enumerate(b, start=1):
            cost = 0 if ca == cb else 1
            curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
        prev = curr
    return prev[n] / max(m, n)


def normalized_dedup_key(text: str) -> str:
    return re.sub(r"\s+", " ", (text or "").strip()).lower()
