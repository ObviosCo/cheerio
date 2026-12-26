# Cheerio — Claude Code handoff

Open-source, single-user macOS app that turns meetings into AI-actionable transcripts. Local
models are how it does that without a subscription or a third-party service: SpeechAnalyzer/
SpeechTranscriber for transcription, Foundation Models for summaries, Core Audio process taps
for system audio. Read `docs/SPEC.md` (scope) and `docs/ARCHITECTURE.md` (design + gotchas)
before changing anything.

The Mac keeps recording and processing local. Optional authenticated sync and separate remote MCP authorization are documented in `docs/SERVER-SYNC.md`.

## Optional server

The independent Go module in server/ has its own [setup and verification](server/README.md).
Keep public code independent of any private deployment. Preserve the Swift
MeetingExport wire format. Never bundle provider credentials or sample data.

## State of the repo

Builds and runs; the package test suite passes (`cd CheerioKit && swift test` — the count moves with every PR, so this file doesn't track it). Acoustic echo cancellation and `RecordingMode` are **removed** (#167): AEC silenced a real meeting's mic channel (#159) and its benefit was never verified, so there is one recording behavior and the mic runs without voice processing. The double-transcription problem AEC was meant to fix is addressed at the transcript level instead — cross-channel bleed dedup (#168), which is what now gates closing #5.

Two build warnings remain, both `Binding<Optional<Wrapped>>` captured in a `@Sendable` closure in `Views/Binding+Presented.swift`. `CheerioKit`'s `MicrophoneCapture` is shared by both apps and uses `installAudioTap`, which replaced the deprecated `installTap`. It is on the Mac capture path, so changing it needs a real-meeting check, not just a green build.

Speaker differentiation *is* verified for in-person meetings: on 2026-07-31, with Jackson and Carter both enrolled, a 51s two-person recording labelled 9/9 segments correctly — including 1–2s alternating turns — against narrated ground truth. `them.caf` measured −90 dBFS (silent) for that meeting, so all of it came from Sortformer, none from the channel split.

- `CheerioKit/` — SwiftPM package: SwiftData models, `TranscriptionEngine` (actor per audio channel), `SummarizationEngine` (map-reduce over ~4k-token on-device context), `CalendarService`, `MeetingAudioRecorder` + retention policy, `SpeakerAttributionService` (diarization). Swift Testing target covers buffer copying, CAF writing, retention math, search, and overlap-based speaker labelling.
- Two third-party dependencies, both pinned exactly (the convention, not an accident):
  - **FluidAudio** (Apache-2.0), in `CheerioKit`. Wraps Sortformer on Core ML/ANE for speaker diarization, because `SpeechTranscriber` has no speaker surface at all. Sortformer resolves **at most 4 speakers**.
  - **Sparkle 2** (MIT), on the app target only — declared in `project.yml`, not `Package.swift`, so both SwiftPM cache keys in CI hash `project.yml` too. Automatic updates; see `Cheerio/Updates/AppUpdater.swift` and the network bullet below.
- `Cheerio/` — macOS app target: `MicrophoneCapture` (AVAudioEngine), `SystemAudioTap` (CATap → aggregate device → IOProc), `CaptureSession` (@Observable orchestrator), `AppUpdater` (Sparkle), SwiftUI views incl. Settings.
- `CheerioPhone/` — iPhone app target (scheme `CheerioPhone`), its Live Activity extension and UI tests. It compiles some files from `Cheerio/` directly, so a change under `Cheerio/Sync/` or `Cheerio/Audio/` can break it. See `docs/IPHONE.md`.
- `Cheerio/Sync/` — browser authorization, local Keychain, authenticated requests and Settings. The desktop has no command runner or MCP helper.
- `CheerioScreenshotTests/` — a UI-testing bundle (scheme `CheerioScreenshots`) that photographs the app's screens against a seeded demo store. Run by `.github/workflows/screenshots.yml`, which captures and uploads an artifact and publishes nothing. **It is on request, not on every PR** (`workflow_dispatch`, plus one narrow automatic trigger for changes to the harness itself, so it can't rot unnoticed): a run costs ~6 minutes and its only product is the preview comment — it cannot make site imagery, because a runner's display is 1x and the site wants `-1x`/`-2x` pairs. Dispatch it against a PR's branch and the publish half finds that PR and comments on it; `.github/workflows/screenshots-publish.yml` (`workflow_run`) is what puts the captures on the orphan `screenshots` branch and into one sticky PR comment. **That split is a trust boundary — see the permissions constraint below before merging them back.** Deliberately outside the `Cheerio` scheme, so an ordinary test run never starts driving a GUI. `Scripts/screenshots/README.md` has both capture paths and what each is for. Site imagery (`site/img`) is regenerated once per release by the release checklist from a local Retina run — CI captures never could serve it (1x runner). Visual evidence on a PR is a dispatched capture preview, when someone asks for one.
- `CheerioAccessibilityTests/` — the pass/fail sibling of the screenshot bundle (scheme `CheerioAccessibility`, issue #142): `performAccessibilityAudit` over the same seeded stores and `ScreenshotMode` launch arguments, light and dark, contrast first. Run by `.github/workflows/accessibility.yml` on the capture (`contents: read`) side of the trust boundary; a finding is a red check, like failing lint. **Dispatch-only** — a full audit is ~12 minutes, which made it CI's most expensive job when it ran per-PR; dispatch it before merging anything that moves a colour, token or layout, and before cutting a release. Between dispatches a contrast regression can land unnoticed, which is the accepted cost. Deliberately a separate target and workflow so a red audit can never stop screenshots from being captured or published. Exemptions need a written justification and a tracking issue, same bar as declining a review comment.
- `Evaluation/` — a separate SwiftPM package, in neither app, that compares local models for transcription, speakers and summaries. **Changing a model the app uses goes through [docs/MODEL-SELECTION.md](docs/MODEL-SELECTION.md)**, and so do voiceprint matching settings. It pins FluidAudio itself, so bump it together with `CheerioKit`. `.github/workflows/model-evaluation.yml` lints and tests it. Real meetings and reports never enter this repository.
- No `.xcodeproj` committed — generated via XcodeGen from `project.yml`. **Re-run `xcodegen generate` after adding files**, or the build won't see them.

## Build

```sh
brew install xcodegen     # if needed
./Scripts/bootstrap.sh    # checks tooling, fetches the model, generates the project
open Cheerio.xcodeproj    # scheme: Cheerio
```

Requires macOS 27+, Xcode 27+. Package tests: `cd CheerioKit && swift test`.

The full verification loop any change must pass before pushing — this list is the
canonical one; the agent definitions in `.claude/agents/` carry mirrors of it for
self-containment, so change both together:

```sh
./Scripts/bootstrap.sh    # only needed if Cheerio/Resources/Models or the .xcodeproj is missing
swift format --in-place --recursive Cheerio CheerioPhone CheerioScreenshotTests CheerioAccessibilityTests CheerioKit/Sources CheerioKit/Tests
swift format lint --recursive --strict Cheerio CheerioPhone CheerioScreenshotTests CheerioAccessibilityTests CheerioKit/Sources CheerioKit/Tests
swift test --package-path CheerioKit
xcodegen generate         # mandatory after adding/removing files
xcodebuild build -project Cheerio.xcodeproj -scheme Cheerio -configuration Debug -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO -quiet
```

`bootstrap.sh` wraps `fetch-models.sh` + `xcodegen generate` because the order is
load-bearing: `project.yml` references the `.mlmodelc` as a folder reference, so
generating before the model exists fails with a spec-validation error that names a
file you've never heard of. The pre-build phase can't save you there — you can't get
a build phase without a project. Both steps are idempotent; re-run after adding or
removing files. The model is **CC BY 4.0** (© NVIDIA; Core ML conversion by
FluidInference), not MIT — redistribution is fine with the attribution in
`THIRD-PARTY-NOTICES.md`, which is bundled into the app. It's kept out of the repo
because it's ~93 MB, not because the license requires it.

## Tasks

**Tasks live in GitHub issues, not in this file.** `gh issue list` is the current
list; don't add a to-do section back here.

The two worth knowing before you touch the audio path: **#5** (the mic hears your
speakers, so calls transcribe twice — being fixed at the transcript level by
cross-channel bleed dedup, #168; the AEC attempt was removed in #167 after it
silenced a real meeting's mic) and **#9** (the live transcript can only show
Me/Them, which looks like a bug and isn't).

## Agents

`.claude/agents/` has five checked-in subagent definitions for this repo's recurring work:
`orchestrator` (runs a whole body of work end to end — directive transcript → issues →
delegated PRs → reviewed merges → release — delegating to the other four and reviewing
everything before it ships), `swift-implementer` (scoped feature/fix on a branch),
`review-responder` (Copilot review triage), `release-editor`
(public build and packaging scripts in `Scripts/`), and `issue-groomer` (closing issues
addressed by merged PRs). The Build section's verification
loop is the single canonical copy; the agent definitions restate it for self-containment, so
update them alongside Build whenever the commands change.

## Conventions & constraints

- **App Sandbox must stay off.** A sandboxed build creates the tap with `noErr` at every step and then reads pure digital silence, with no TCC prompt — it looks like a transcription bug but it's a capture-permission failure. Measured: `peak=0.0` sandboxed vs `-1.8 dBFS` unsandboxed, same code. This rules out Mac App Store distribution. `SystemAudioTap`'s `SilenceWatch` logs the verdict at `.notice`/`.error` on stop (`.info` never reaches `log show`).
- **Both capture channels always run.** Input and output can be different devices, so a solo recording through AirPods still has system audio worth keeping. There are no recording modes and no voice processing on the mic (#167) — one capture behavior, unconditionally.
- **Local capture and processing.** Keep recording and processing independent of all network calls. Sparkle checks for updates while idle. The optional server connection starts sync while idle and sends only explicitly authorized data. See [Server sync](docs/SERVER-SYNC.md).
- **A `pull_request` workflow never gets a write token.** `screenshots.yml` runs unreviewed branch code (its narrowed `pull_request` trigger, or a dispatch) — `bootstrap.sh`, the seeder, the test bundle, everything under `Scripts/screenshots/`, and the workflow file itself — so it has `contents: read` and nothing else, and hands its captures on as an artifact. `screenshots-publish.yml` holds the write token, and it can because `workflow_run` runs the *base branch's* scripts in the base repo's context. `ci/verify-handoff.sh` is the seam: the artifact is validated as hostile input, and the PR number and head SHA come from the `workflow_run` payload rather than from anything the artifact claims. Don't move a publishing step back across that line, and don't add permissions to the capture side.
- Anything portable to iOS lives in `CheerioKit`; Core Audio tap code stays in the app target.
- Realtime audio callbacks do no work — hand buffers off immediately (AsyncStream/Task).
- Two transcription engines (mic/system) for the Me/Them split — that's deliberate; don't merge streams. Diarization sits *on top* of them, per-channel, to tell people apart within one channel.
- Swift 6, strict concurrency complete. SwiftData for storage. MIT licensed.
- Formatting is enforced in CI: `swift format lint --strict` with the repo's `.swift-format`
  config. Run `swift format --in-place --recursive Cheerio CheerioPhone CheerioScreenshotTests CheerioAccessibilityTests CheerioKit/Sources CheerioKit/Tests`
  before pushing. Public app CI runs unsigned. Tags identify versions.
  A maintainer separately dispatches and approves the private signing workflow
  for the reviewed commit. Keep all Apple and Sparkle signing material out of
  this repository and its Actions settings. The published appcast remains at
  `https://github.com/ObviosCo/cheerio/releases/latest/download/appcast.xml`.
  The release process must verify the signing key against existing installs and
  verify the appcast signature against the exact ZIP before publication.
- **A PR that changes something a Mac user would notice adds a file to `release-notes/`**
  (format and voice in [its README](release-notes/README.md)). The release collects the files
  added since the last one, picks the version, creates the tag and publishes the notes on GitHub,
  in Sparkle's window and on the website. Nobody writes them at release time, and a release with
  none stops. `known-issues.md` goes out every time, so keep it current.
- **Releases don't need a website commit.** `pages.yml` runs `Scripts/update-site.py`, which fills
  in the latest version, links, size, date and notes from GitHub Releases as the site deploys.
  Run `python3 Scripts/test-update-site.py` after touching release notes, the download card, the
  homepage buttons or `releases.html`. CI runs it too.
- **Every release ships the app twice**: a DMG (what people download) and a zip (what Sparkle
  downloads, and the appcast's enclosure — don't switch it to the DMG). The DMG exists because
  Safari auto-extracts a zip, people run `Cheerio.app` from `~/Downloads`, and macOS translocates
  it to a read-only mount where Sparkle can never update it. Built by `Scripts/make-dmg.sh` with
  `dmgbuild` (pinned with hashes in `Scripts/dmg-requirements.txt`), laid out per
  `Scripts/dmg-settings.py`, over art from `Scripts/render-dmg-background.swift` — generated, not
  committed. `Scripts/verify-dmg.py` mounts the result and fails the build if the layout doesn't
  match the settings, because writing a `.DS_Store` fails silently. The DMG is signed, notarized
  and stapled **separately** from the app: neither container is nested in the other, so one
  submission can't cover both.
- The app icon PNGs in `Cheerio/Resources/Assets.xcassets` are generated by `Scripts/render-appicon.swift` — edit the script and re-run it, never the PNGs. The art is full-bleed square on purpose; macOS 26 applies the squircle mask itself.
- Bundle identifier is `co.obvios.cheerio.mac` — resolved from the `app.cheerio.mac`
  placeholder (see the tracking epic, #22). Existing installs carry that data
  forward automatically: `BundleIdentifierMigration` moves the whole Application
  Support container on first launch under the new identifier, and
  `UserDefaultsMigration` copies every preference (onboarding, retention, recording
  mode, the notification ledger, Sparkle's own settings) into the new domain. Both
  are one-time, idempotent, and never overwrite something already at the
  destination — see `docs/ARCHITECTURE.md`'s Storage section for the full mechanics,
  including what happens if the directory move itself fails.
- New user-facing features decide whether the first-run walkthrough (`Cheerio/Views/Onboarding/`) needs to teach them — most won't, but a new permission or something as easy to miss as voice enrollment used to be, does.
- **The README describes the shipped app.** A PR that changes user-facing behavior updates the README's claims in the same PR — features added, limitations removed, status changed. Stale README claims are review-blocking, same as failing lint.

## Reference

- AVAudioEngine **cannot** read a tap-backed aggregate device — raw IOProc only (see ARCHITECTURE.md).
- Working tap examples: github.com/makeusabrew/audiotee and the CATap gist by directmusic.
- WWDC26 `LanguageModel` protocol makes summarization models pluggable — v2, keep `SummarizationEngine`'s model injectable when touching it.
