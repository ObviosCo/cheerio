#!/usr/bin/env python3
"""Point the website at the latest Mac release.

Usage: update-site.py RELEASES_JSON [SITE]

Run by .github/workflows/pages.yml on its own copy of site/ just before it
deploys, so a release reaches the website without a commit. RELEASES_JSON holds
the pages of GitHub's list of releases, from gh api --paginate --slurp. The pages in the repository stay valid HTML that
names an older version, so they can still be opened locally.

- download.html and index.html get the latest version, links, date and size.
- releases.html gets an entry for every release newer than the newest one
  written into it by hand. The release's own notes are the source.

Release text is escaped. A page that no longer has the expected text fails the
deploy, which leaves the previous site up.
"""
import html
import json
from pathlib import Path
import re
import sys
from datetime import datetime

WEB = "https://github.com/ObviosCo/cheerio"
HEADINGS = ["Breaking", "Added", "Changed", "Fixed", "Known issues"]
VERSION = r"\d{2}\.\d{1,2}\.\d+"
ENTRY = re.compile(r'<article class="release" id="v(\d{2})-(\d{1,2})-(\d+)">')


def number(version):
    return tuple(map(int, version.split(".")))


def parse(body):
    """Read (summary, {heading: [items]}) from the start of a release's notes.

    Stops at the first other heading, which is where the install instructions
    and GitHub's list of pull requests begin.
    """
    summary, sections, heading, open_item = [], {}, None, False
    for raw in re.sub(r"<!--.*?-->", "", body, flags=re.S).splitlines():
        line = raw.strip()
        if raw.startswith("#") or re.match(r"#+\s", line):
            heading = line.removeprefix("## ")
            if heading not in HEADINGS:
                break
            open_item = False
        elif not line:
            open_item = False
        elif heading is None:
            summary.append(line)
        elif raw.startswith("- "):
            sections.setdefault(heading, []).append(line[2:].strip())
            open_item = True
        elif open_item:
            sections[heading][-1] += " " + line
    return " ".join(summary) if sections else "", {h: sections[h] for h in HEADINGS if h in sections}


def inline(text):
    # Set code spans aside first, so what they quote stays literal.
    spans = []

    def hold(match):
        spans.append(f"<code>{match[1]}</code>")
        return f"\0{len(spans) - 1}\0"

    text = re.sub(r"`([^`]+)`", hold, html.escape(text.replace("\0", "")))
    text = re.sub(r"\[([^\]]+)\]\((https://[^\s)]+)\)", r'<a href="\2">\1</a>', text)
    text = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", text)
    return re.sub("\0(\\d+)\0", lambda match: spans[int(match[1])], text)


def mac_releases(releases):
    """Published Mac releases, newest first. Server releases share the list."""
    found = []
    for release in releases:
        version = release["tag_name"].removeprefix("v")
        sizes = {asset["name"]: asset["size"] for asset in release["assets"]}
        if release["draft"] or release["prerelease"] or not re.fullmatch(VERSION, version):
            continue
        if f"Cheerio-{version}.dmg" not in sizes:
            continue
        day = datetime.fromisoformat(release["published_at"].replace("Z", "+00:00"))
        found.append({
            "version": version, "body": release["body"] or "", "size": sizes[f"Cheerio-{version}.dmg"],
            "time": f'<time datetime="{day:%Y-%m-%d}">{day.day} {day:%B %Y}</time>',
        })
    return sorted(found, key=lambda release: number(release["version"]), reverse=True)


def entry(release, previous):
    version, anchor = release["version"], "v" + release["version"].replace(".", "-")
    summary, sections = parse(release["body"])
    if not sections:
        return ""
    compare = ""
    if previous:
        compare = f"""
            <span aria-hidden="true">·</span>
            <a href="{WEB}/compare/v{previous}...v{version}">Changes since {previous}</a>"""
    out = f"""<article class="release" id="{anchor}">
      <div class="stack stack--4">
        <header class="stack stack--2">
          <h2 class="release-version"><a href="#{anchor}">{version}</a></h2>
          <p class="release-meta">
            {release["time"]}
            <span aria-hidden="true">·</span>
            <a href="{WEB}/releases/tag/v{version}">Download</a>{compare}
          </p>
        </header>
"""
    if summary:
        out += f'        <p class="release-summary">{inline(summary)}</p>\n'
    for heading, items in sections.items():
        rows = "\n".join(f"            <li>{inline(item)}</li>" for item in items)
        out += f"""        <section class="stack stack--2">
          <h3>{heading}</h3>
          <ul>
{rows}
          </ul>
        </section>
"""
    return out + "      </div>\n    </article>\n\n    "


def update(site, releases):
    releases = mac_releases(releases)
    if not releases:
        sys.exit("No published Mac release found")
    latest = releases[0]
    version = latest["version"]
    size = f"{latest['size'] / 1e6:.0f}&nbsp;MB"
    links = (rf"releases/download/v{VERSION}/Cheerio-{VERSION}\.(dmg|zip)",
             rf"releases/download/v{version}/Cheerio-{version}.\1")
    # Each edit says how many places it must change, so a redesign can't leave one behind.
    edits = {
        "index.html": [
            (2, *links),
            (1, rf'(<span id="download-version">Version ){VERSION}<', rf"\g<1>{version}<"),
        ],
        "download.html": [
            (2, *links),
            (2, rf"\bCheerio {VERSION}", f"Cheerio {version}"),
            (1, r"Released <time [^>]*>[^<]*</time>", f"Released {latest['time']}"),
            (1, r"\b\d+&nbsp;MB</p>", f"{size}</p>"),
            (1, r"releases\.html#v\d+-\d+-\d+", f"releases.html#v{version.replace('.', '-')}"),
        ],
    }
    pages = {}
    for name, changes in edits.items():
        text = (site / name).read_text(encoding="utf-8")
        for expected, pattern, replacement in changes:
            text, count = re.subn(pattern, replacement, text)
            if count != expected:
                sys.exit(f"{name}: expected {expected} matches for {pattern}, found {count}")
        pages[name] = text

    text = (site / "releases.html").read_text(encoding="utf-8")
    newest = ENTRY.search(text)
    if not newest:
        sys.exit("releases.html: no entry to add releases above")
    entries = ""
    for index, release in enumerate(releases):
        if number(release["version"]) <= tuple(map(int, newest.groups())):
            break
        previous = releases[index + 1]["version"] if index + 1 < len(releases) else ""
        entries += entry(release, previous)
    pages["releases.html"] = text[:newest.start()] + entries + text[newest.start():]

    for name, text in pages.items():
        (site / name).write_text(text, encoding="utf-8")
    print(f"The website offers Cheerio {version}")


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    default = Path(__file__).resolve().parent.parent / "site"
    pages = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    update(Path(sys.argv[2]) if len(sys.argv) == 3 else default, [release for page in pages for release in page])
