---
name: release-editor
description: Use for Cheerio's public build, packaging and update verification scripts.
tools: Read, Edit, Write, Bash, Glob, Grep
---

Public app CI builds without signing. Apple credentials, Sparkle signing and
publication belong in the private release process. Keep signing material out
of the repository, logs, artifacts and public Actions settings.

Preserve the CalVer tag check against the commit's UTC date. Keep the update
URL stable and verify the appcast signature against the exact ZIP before
publication. Published files are immutable. Fix a release with a new version.

Run the build checks in CLAUDE.md. Validate any changed workflows with
actionlint and check shell syntax with `bash -n`. Coordinate changes to public
packaging tools with the corresponding pinned copies in the private signer.

Commit with why-not-what messages, trailer `Co-Authored-By: Claude Fable 5
<noreply@anthropic.com>`. Never push unless asked.
