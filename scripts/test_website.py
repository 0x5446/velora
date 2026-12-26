#!/usr/bin/env python3
"""Contract tests for the Velora 2.0 public website, READMEs, and launch kit."""

from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SITE_DIR = ROOT / "site"
PUBLIC_DIR = SITE_DIR / "public"
LAUNCH_DIR = ROOT / "docs" / "launch"

BREW_CMD = "brew install --cask 0x5446/velora/velora"
NON_DOM_I18N_KEYS = {"page_title", "copied", "copy_failed"}
PRO_NON_DOM_I18N_KEYS = {
    "page_title",
    "msg_submitting",
    "msg_saved",
    "msg_updated",
    "msg_ent_saved",
    "msg_invalid_email",
    "msg_select_interest",
    "msg_rate_limited",
    "msg_network_err",
}


def strip_jsonc_comments(raw: str) -> str:
    """Remove // line comments outside JSON string literals."""
    out_lines: list[str] = []
    for line in raw.splitlines():
        in_str = False
        escaped = False
        cut = len(line)
        for i, ch in enumerate(line):
            if escaped:
                escaped = False
                continue
            if ch == "\\" and in_str:
                escaped = True
                continue
            if ch == '"':
                in_str = not in_str
                continue
            if not in_str and ch == "/" and i + 1 < len(line) and line[i + 1] == "/":
                cut = i
                break
        out_lines.append(line[:cut])
    return "\n".join(out_lines)


def parse_redirects(path: Path) -> set[str]:
    sources: set[str] = set()
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if parts:
            sources.add(parts[0])
    return sources


class VeloraWebsiteAndLaunchTests(unittest.TestCase):
    def test_wrangler_jsonc_valid_and_points_to_velora_domain(self) -> None:
        wrangler_path = SITE_DIR / "wrangler.jsonc"
        self.assertTrue(wrangler_path.is_file(), "site/wrangler.jsonc missing")
        cfg = json.loads(strip_jsonc_comments(wrangler_path.read_text(encoding="utf-8")))
        self.assertEqual(cfg["name"], "velora-site")
        self.assertEqual(cfg["main"], "./worker.js")
        self.assertEqual(cfg["assets"]["directory"], "./public")
        self.assertEqual(cfg["assets"]["binding"], "ASSETS")
        self.assertEqual(cfg["assets"]["not_found_handling"], "404-page")
        self.assertIn("/api/*", cfg["assets"].get("run_worker_first", []))
        migrations = cfg.get("migrations", [])
        self.assertTrue(
            any("WaitlistStore" in m.get("new_sqlite_classes", []) for m in migrations),
            "WaitlistStore SQLite Durable Object migration missing",
        )
        routes = cfg.get("routes", [])
        self.assertTrue(
            any(r.get("pattern") == "velora.novabox.ai" and r.get("custom_domain") is True for r in routes),
            "velora.novabox.ai custom domain route missing",
        )

    def test_security_headers_and_strict_csp(self) -> None:
        headers_path = PUBLIC_DIR / "_headers"
        self.assertTrue(headers_path.is_file(), "site/public/_headers missing")
        text = headers_path.read_text(encoding="utf-8")
        self.assertIn("connect-src 'none'", text)
        self.assertIn("/pro\n  ! Content-Security-Policy\n", text)
        self.assertIn("/pro/*\n  ! Content-Security-Policy\n", text)
        self.assertIn("connect-src 'self'", text)
        self.assertIn("script-src 'self'", text)
        self.assertIn("style-src 'self'", text)
        self.assertIn("font-src 'self'", text)
        self.assertNotIn("unsafe-inline", text)
        self.assertIn("Referrer-Policy: no-referrer", text)
        self.assertIn("X-Content-Type-Options: nosniff", text)
        self.assertIn("X-Frame-Options: DENY", text)

        for html_file in sorted(PUBLIC_DIR.rglob("*.html")):
            html = html_file.read_text(encoding="utf-8")
            self.assertIsNone(
                re.search(r'\sstyle="', html),
                f"Inline style attribute violates strict CSP in {html_file.relative_to(ROOT)}",
            )
            for tag in re.findall(r"<script\b[^>]*>", html, re.I):
                is_external = bool(re.search(r'\bsrc="/', tag))
                is_json_data = bool(re.search(r'\btype="application/json"', tag))
                self.assertTrue(
                    is_external or is_json_data,
                    f"Inline executable <script> violates strict CSP in {html_file.relative_to(ROOT)}: {tag}",
                )

    def test_required_pages_and_local_links_exist(self) -> None:
        required_files = [
            PUBLIC_DIR / "index.html",
            PUBLIC_DIR / "privacy.html",
            PUBLIC_DIR / "404.html",
            PUBLIC_DIR / "_redirects",
            PUBLIC_DIR / "_headers",
            PUBLIC_DIR / "favicon.png",
            PUBLIC_DIR / "assets" / "site.css",
            PUBLIC_DIR / "assets" / "site.js",
            PUBLIC_DIR / "assets" / "pro.js",
            PUBLIC_DIR / "assets" / "icon.png",
            PUBLIC_DIR / "assets" / "hud-listening.png",
            PUBLIC_DIR / "assets" / "review-panel.png",
            PUBLIC_DIR / "blog" / "speculative-mlx" / "index.html",
            PUBLIC_DIR / "pro" / "index.html",
            SITE_DIR / "worker.js",
        ]
        for path in required_files:
            self.assertTrue(path.is_file(), f"Missing required site file: {path}")

        redirects = parse_redirects(PUBLIC_DIR / "_redirects")
        for expected_redirect in ("/download", "/appcast.xml", "/github"):
            self.assertIn(expected_redirect, redirects)

        html_files = sorted(PUBLIC_DIR.rglob("*.html"))
        self.assertGreaterEqual(len(html_files), 4)
        for html_file in html_files:
            html = html_file.read_text(encoding="utf-8")
            for attr, target in re.findall(r'\b(href|src)="(/[^"]*)"', html):
                path_part = target.split("#", 1)[0].split("?", 1)[0]
                if not path_part or path_part == "/" or path_part in redirects:
                    continue
                if path_part == "/blog/speculative-mlx":
                    self.fail(f"Use trailing slash /blog/speculative-mlx/ in {html_file.relative_to(ROOT)}")
                if path_part == "/pro":
                    self.fail(f"Use trailing slash /pro/ in {html_file.relative_to(ROOT)}")
                rel = path_part.strip("/")
                candidates = [
                    PUBLIC_DIR / rel,
                    PUBLIC_DIR / f"{rel}.html",
                    PUBLIC_DIR / rel / "index.html",
                ]
                self.assertTrue(
                    any(c.is_file() for c in candidates),
                    f"Broken local {attr}={target!r} in {html_file.relative_to(ROOT)}",
                )

    def test_zero_third_party_tracking_or_font_leaks(self) -> None:
        forbidden = (
            "googletagmanager",
            "google-analytics",
            "posthog",
            "plausible.io",
            "fonts.googleapis.com",
            "fonts.gstatic.com",
            "segment.com",
        )
        assets = (
            list(PUBLIC_DIR.rglob("*.html"))
            + list(PUBLIC_DIR.rglob("*.css"))
            + list(PUBLIC_DIR.rglob("*.js"))
            + [SITE_DIR / "worker.js"]
        )
        for asset in assets:
            text = asset.read_text(encoding="utf-8").lower()
            for token in forbidden:
                self.assertNotIn(token, text, f"Unexpected third-party tracker/font {token!r} in {asset}")

    def test_index_i18n_json_strict_parity_and_no_dead_keys(self) -> None:
        html = (PUBLIC_DIR / "index.html").read_text(encoding="utf-8")
        used_keys = set(re.findall(r'data-i18n="([a-zA-Z0-9_]+)"', html))
        self.assertGreater(len(used_keys), 45)

        m = re.search(r'<script id="i18n-data" type="application/json">(.*?)</script>', html, re.S)
        self.assertIsNotNone(m, "Missing <script id='i18n-data' type='application/json'>")
        data = json.loads(m.group(1))
        en_keys = set(data["en"].keys())
        zh_keys = set(data["zh"].keys())
        expected_keys = used_keys | NON_DOM_I18N_KEYS

        self.assertEqual(en_keys, zh_keys, f"EN/ZH key mismatch: diff={en_keys ^ zh_keys}")
        self.assertEqual(en_keys, expected_keys, f"DOM vs i18n mismatch: diff={en_keys ^ expected_keys}")

        # Ensure data-i18n elements do not wrap child tags that textContent would wipe
        for match in re.finditer(r'<([a-z0-9]+)\b[^>]*data-i18n="[^"]+"[^>]*>(.*?)</\1>', html, re.S | re.I):
            inner = match.group(2)
            self.assertNotIn("<", inner, f"Nested HTML tag inside data-i18n element would be wiped: {match.group(0)}")

    def test_pro_page_i18n_json_strict_parity_and_no_dead_keys(self) -> None:
        html = (PUBLIC_DIR / "pro" / "index.html").read_text(encoding="utf-8")
        used_keys = set(re.findall(r'data-i18n="([a-zA-Z0-9_]+)"', html))
        used_placeholders = set(re.findall(r'data-i18n-placeholder="([a-zA-Z0-9_]+)"', html))
        self.assertGreater(len(used_keys), 35)
        self.assertEqual(used_placeholders, {"ph_pro_note", "ph_ent_note"})

        m = re.search(r'<script id="pro-i18n-data" type="application/json">(.*?)</script>', html, re.S)
        self.assertIsNotNone(m, "Missing <script id='pro-i18n-data' type='application/json'>")
        data = json.loads(m.group(1))
        en_keys = set(data["en"].keys())
        zh_keys = set(data["zh"].keys())
        expected_keys = used_keys | used_placeholders | PRO_NON_DOM_I18N_KEYS

        self.assertEqual(en_keys, zh_keys, f"Pro EN/ZH key mismatch: diff={en_keys ^ zh_keys}")
        self.assertEqual(en_keys, expected_keys, f"Pro DOM vs i18n mismatch: diff={en_keys ^ expected_keys}")

        for match in re.finditer(r'<([a-z0-9]+)\b[^>]*data-i18n="[^"]+"[^>]*>(.*?)</\1>', html, re.S | re.I):
            inner = match.group(2)
            self.assertNotIn("<", inner, f"Nested HTML tag inside pro data-i18n element: {match.group(0)}")

    def test_launch_docs_readme_and_site_consistency(self) -> None:
        launch_files = [
            LAUNCH_DIR / "TECH_BLOG_SPECULATIVE_MLX.md",
        ]
        for path in launch_files:
            self.assertTrue(path.is_file(), f"Missing launch doc: {path}")

        must_have_brew = [
            ROOT / "README.md",
            ROOT / "README.zh-CN.md",
            PUBLIC_DIR / "index.html",
            PUBLIC_DIR / "blog" / "speculative-mlx" / "index.html",
            *launch_files,
        ]
        for path in must_have_brew:
            text = path.read_text(encoding="utf-8")
            self.assertIn(BREW_CMD, text, f"Day-1 brew command missing from {path.relative_to(ROOT)}")
            self.assertNotIn("noahbox.ai", text.lower(), f"Domain typo noahbox.ai in {path.relative_to(ROOT)}")

        for readme in (ROOT / "README.md", ROOT / "README.zh-CN.md"):
            text = readme.read_text(encoding="utf-8")
            self.assertIn("Apache-2.0", text)
            self.assertNotIn("license-MIT", text)
            self.assertNotIn("pocs/", text)
            self.assertIn("https://velora.novabox.ai", text)
            # Check all local markdown & img src links in README resolve on disk
            for target in re.findall(r'\]\(([^)]+)\)|src="([^"]+)"', text):
                href = target[0] or target[1]
                if not href or href.startswith(("http://", "https://", "#", "mailto:")):
                    continue
                path_only = href.split("#", 1)[0]
                if not path_only:
                    continue
                self.assertTrue(
                    (ROOT / path_only).exists(),
                    f"Broken local link {href!r} in {readme.name}",
                )


if __name__ == "__main__":
    unittest.main()
