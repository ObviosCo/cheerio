#!/usr/bin/env python3
"""Check the release notes in this repository and the website's release step."""
from html.parser import HTMLParser
import importlib.util
from pathlib import Path
import re
import shutil
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("update_site", ROOT / "Scripts/update-site.py")
update_site = importlib.util.module_from_spec(spec)
spec.loader.exec_module(update_site)


def release(version, body="", **changes):
    return dict({
        "tag_name": f"v{version}", "draft": False, "prerelease": False, "body": body,
        "published_at": "2099-02-03T23:30:00Z",
        "assets": [{"name": f"Cheerio-{version}.dmg", "size": 101_400_000}],
    }, **changes)


class Balanced(HTMLParser):
    def __init__(self, text):
        super().__init__()
        self.open = []
        self.feed(text)
        assert not self.open, self.open

    def handle_starttag(self, tag, attrs):
        if tag not in ("meta", "link", "img", "br", "hr", "input", "source"):
            self.open.append(tag)

    def handle_endtag(self, tag):
        assert self.open and self.open.pop() == tag, (tag, self.getpos())


class Tests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.site = Path(temp.name) / "site"
        self.site.mkdir()
        for name in ["index.html", "download.html", "releases.html"]:
            shutil.copy(ROOT / "site" / name, self.site)

    def page(self, name):
        return (self.site / name).read_text(encoding="utf-8")

    def test_notes_in_this_repository(self):
        # The same rules the private release applies, caught before merging.
        for path in sorted((ROOT / "release-notes").glob("*.md")):
            if path.name == "README.md":
                continue
            lines = re.sub(r"<!--.*?-->", "", path.read_text(encoding="utf-8"), flags=re.S).splitlines()
            headings = [line for line in lines if re.match(r"#|\s+#+\s", line)]
            known = path.name == "known-issues.md"
            for heading in headings:
                self.assertIn(heading, [f"## {h}" for h in update_site.HEADINGS], path.name)
                self.assertEqual(known, heading == "## Known issues", f"{path.name}: {heading}")
            if not known:
                self.assertTrue(update_site.parse("\n".join(lines))[1], f"{path.name} lists no changes")
            started = item = False
            for line in lines:
                if line.startswith("#"):
                    started, item = True, False
                elif not line.strip():
                    item = False
                elif started:
                    self.assertTrue(line.startswith("- ") or (item and line.startswith("  ")), f"{path.name}: {line}")
                    item = True

    def test_new_release(self):
        body = ("Say & do.\r\n\r\n## Fixed\r\n\r\n- **One** <script>alert(1)</script>\r\n  [two](https://example.org/?a=1&b=2)\r\n"
                "\r\n## Added\r\n\r\n- Three\r\n\r\n## Install\r\n\r\n- Not a change\r\n")
        update_site.update(self.site, [
            release("99.2.9", body), release("99.2.10", "## Changed\n\n- Newest, see\n  #123.\n"), release("99.2.11", draft=True),
            release("99.2.12", assets=[]), release("26.8.10"), {**release("1.0.0"), "tag_name": "server/v99.9.9"},
        ])
        for name in ["index.html", "download.html"]:
            text = self.page(name)
            Balanced(text)
            self.assertEqual(set(re.findall(r"releases/download/v([\d.]+)/", text)), {"99.2.10"})
        download = self.page("download.html")
        self.assertIn('Released <time datetime="2099-02-03">3 February 2099</time>', download)
        self.assertIn("101&nbsp;MB</p>", download)
        self.assertIn("releases.html#v99-2-10", download)
        self.assertEqual(set(re.findall(r"Cheerio (\d+\.\d+\.\d+)", download)), {"99.2.10"})
        self.assertIn("Version 99.2.10</span>", self.page("index.html"))

        notes = self.page("releases.html")
        Balanced(notes)
        original = (ROOT / "site/releases.html").read_text(encoding="utf-8")
        entries = update_site.ENTRY.findall(notes)
        self.assertEqual(entries[:2], [("99", "2", "10"), ("99", "2", "9")])
        self.assertEqual(entries[2:], update_site.ENTRY.findall(original))
        self.assertIn("compare/v99.2.9...v99.2.10", notes)
        self.assertIn('<p class="release-summary">Say &amp; do.</p>', notes)
        self.assertIn('<li><strong>One</strong> &lt;script&gt;alert(1)&lt;/script&gt; '
                      '<a href="https://example.org/?a=1&amp;b=2">two</a></li>', notes)
        self.assertLess(notes.index("<li>Three</li>"), notes.index("<strong>One</strong>"))
        self.assertNotIn("Not a change", notes)
        self.assertIn("<li>Newest, see #123.</li>", notes)

    def test_code_spans_stay_literal(self):
        self.assertEqual(update_site.inline("**a** `**b** [c](https://example.org) <d>` `e`"),
                         "<strong>a</strong> <code>**b** [c](https://example.org) &lt;d&gt;</code> <code>e</code>")
        self.assertEqual(update_site.inline("[`x`](https://example.org) **bold `y`**"),
                         '<a href="https://example.org"><code>x</code></a> <strong>bold <code>y</code></strong>')

    def test_nothing_new(self):
        # A release already written into the page keeps its hand-written entry.
        before = self.page("releases.html")
        newest = ".".join(update_site.ENTRY.search(before).groups())
        update_site.update(self.site, [release(newest, "## Fixed\n\n- Again\n")])
        self.assertEqual(self.page("releases.html"), before)

    def test_unexpected_page_stops_the_deploy(self):
        (self.site / "index.html").write_text("<p>Redesigned</p>")
        before = self.page("releases.html")
        with self.assertRaises(SystemExit):
            update_site.update(self.site, [release("99.2.9", "## Fixed\n\n- One\n")])
        self.assertEqual(self.page("releases.html"), before)

    def test_partly_changed_page_stops_the_deploy(self):
        for name, old, new in [("index.html", "https://github.com/ObviosCo/cheerio/releases/download/", "/get/"),
                               ("download.html", '<h2 class="sub-title">Cheerio ', '<h2 class="sub-title">Cheerio for Mac ')]:
            original = self.page(name)
            self.assertIn(old, original)
            (self.site / name).write_text(original.replace(old, new, 1), encoding="utf-8")
            with self.assertRaises(SystemExit):
                update_site.update(self.site, [release("99.2.9", "## Fixed\n\n- One\n")])
            (self.site / name).write_text(original, encoding="utf-8")


if __name__ == "__main__":
    unittest.main()
