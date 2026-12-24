# Release notes

Add one file here in every pull request that changes something a Mac user would
notice. The next release collects the files added since the last one, picks a
version and publishes them on GitHub, in the app's update window and on the
[website](https://obviosco.github.io/cheerio/releases.html). A release stops if
nothing was added. Name the file after the change, such as `sync-sign-in-quit.md`:

```md
Connect a sync server without Cheerio quitting partway through sign-in.

## Fixed

- Cheerio could quit when your browser returned from signing in to a sync server.
  If that happened to you, update and sign in again under **Settings → Sync**.
```

- The opening sentence is optional. Add one if the change is what the release
  is for. Say the thing, not "various improvements".
- Use only the headings that apply: `Breaking`, `Added`, `Changed`, `Fixed`.
- Items start with `- `. Indent the lines that continue one. Bold, `code` and
  links to `https://` addresses work. Nothing else does.
- Name what broke, in the words a user would use. "The mic heard your speakers
  and the transcript said everything twice", not "resolved an audio routing issue".
- Sentence case. No exclamation marks. Never "we're excited to announce".
- Leave out refactoring, tests, the server and the iPhone app.
- Fix a note before its release by editing the file. Once released, edit the
  GitHub release and run the
  [Deploy site](https://github.com/ObviosCo/cheerio/actions/workflows/pages.yml) workflow.

[`known-issues.md`](known-issues.md) goes out with every release. Keep it current:
add an issue when you find one and remove it in the pull request that fixes it.

Released files do nothing, so delete them whenever the folder gets long.
