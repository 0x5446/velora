#!/usr/bin/env python3
"""Contract tests for Velora macOS EN/ZH String Catalogs."""

from __future__ import annotations

import json
import pathlib
import re
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
MAC_APP_DIR = REPO_ROOT / "Apps" / "VeloraMac"
LOCALIZABLE_PATH = MAC_APP_DIR / "Localizable.xcstrings"
INFOPLIST_PATH = MAC_APP_DIR / "InfoPlist.xcstrings"

# Matches printf format specifiers (ignoring escaped '%%').
FORMAT_SPEC_RE = re.compile(r"(?<!%)%(?:ll|l|h|hh)?[@dDuUxXoOfeEgGcCsSp]")
# Matches MacL10n.tr("key" ...) calls in Swift source files.
TR_CALL_RE = re.compile(r'MacL10n\.tr\(\s*"([^"]+)"')


def _extract_specifiers(text: str) -> list[str]:
    cleaned = text.replace("%%", "")
    return FORMAT_SPEC_RE.findall(cleaned)


class LocalizationContractTests(unittest.TestCase):
    def _load_catalog(self, path: pathlib.Path) -> dict:
        self.assertTrue(path.is_file(), f"Missing string catalog: {path}")
        data = json.loads(path.read_text(encoding="utf-8"))
        self.assertEqual(data.get("sourceLanguage"), "en")
        self.assertEqual(data.get("version"), "1.0")
        self.assertIsInstance(data.get("strings"), dict)
        return data["strings"]

    def test_localizable_catalog_completeness_and_specifiers(self) -> None:
        strings = self._load_catalog(LOCALIZABLE_PATH)
        self.assertGreaterEqual(len(strings), 100)
        for key, entry in strings.items():
            locs = entry.get("localizations", {})
            self.assertIn("en", locs, f"Missing 'en' localization for {key}")
            self.assertIn("zh-Hans", locs, f"Missing 'zh-Hans' localization for {key}")
            en_val = locs["en"]["stringUnit"]["value"]
            zh_val = locs["zh-Hans"]["stringUnit"]["value"]
            self.assertTrue(en_val.strip(), f"Empty 'en' value for {key}")
            self.assertTrue(zh_val.strip(), f"Empty 'zh-Hans' value for {key}")
            self.assertEqual(
                _extract_specifiers(en_val),
                _extract_specifiers(zh_val),
                f"Format specifier mismatch between en and zh-Hans for key '{key}': en={en_val!r} zh={zh_val!r}",
            )

    def test_all_swift_l10n_keys_exist_in_catalog(self) -> None:
        strings = self._load_catalog(LOCALIZABLE_PATH)
        used_keys: set[str] = set()
        for swift_file in sorted(MAC_APP_DIR.glob("*.swift")):
            text = swift_file.read_text(encoding="utf-8")
            for match in TR_CALL_RE.finditer(text):
                used_keys.add(match.group(1))
        missing = sorted(used_keys - set(strings.keys()))
        self.assertEqual(missing, [], f"Keys used in Swift but missing from Localizable.xcstrings: {missing}")

    def test_infoplist_catalog_completeness(self) -> None:
        strings = self._load_catalog(INFOPLIST_PATH)
        for required_key in ("NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription"):
            self.assertIn(required_key, strings)
            locs = strings[required_key]["localizations"]
            self.assertTrue(locs["en"]["stringUnit"]["value"].strip())
            self.assertTrue(locs["zh-Hans"]["stringUnit"]["value"].strip())


if __name__ == "__main__":
    unittest.main()
