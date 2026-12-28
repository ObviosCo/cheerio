<img src="Cheerio/Resources/Assets.xcassets/AppIcon.appiconset/icon_128.png" width="96" alt="The Cheerio app icon: a copper ring on deep navy">

# Cheerio

[Self-host the optional Cheerio Server](server/README.md) for cross-device meeting history, private assistant access and opt-in team voiceprints.

[![CI](https://github.com/ObviosCo/cheerio/actions/workflows/ci.yml/badge.svg)](https://github.com/ObviosCo/cheerio/actions/workflows/ci.yml)

Free, open-source meeting transcripts and notes for macOS. Recording works offline.

The [native iPhone app](docs/IPHONE.md) is in development for in-person
meetings. The Mac release and its updater are independent of the iPhone build.

Cheerio records both sides of a meeting straight off your Mac's audio hardware, transcribes it
on-device, tells the participants apart by name, and merges the transcript with the rough notes
you typed during the call into structured enhanced notes. No bot joins your call, and no
third-party service sits between the recording and the output — the transcript and notes stay
in your library, ready to hand to whatever comes next.

> **Upgrading from 26.11.1?** In [26.12.1](https://github.com/ObviosCo/cheerio/releases/tag/v26.12.1),
> optional server sync replaces local callbacks and the bundled MCP helper.
> Recording and notes still work without an account.
> See [setup and migration](docs/SERVER-SYNC.md) before upgrading.

## Why

Granola-style meeting notes are excellent and require shipping your meetings to someone else's
servers on a subscription. As of macOS 26, Apple ships nearly everything needed to do it
locally: `SpeechAnalyzer`/`SpeechTranscriber` for transcription, the Foundation Models framework
for summarization, and Core Audio process taps for system audio. Cheerio is that, assembled —
plus two small on-device models Apple doesn't provide, for telling speakers apart. That gets you a
Granola alternative with no service to depend on and nothing to subscribe to.

Your Mac can keep the whole library local. For access from another device,
choose which finished meetings to send to a server you trust. A separately
authorized assistant can then look up those meetings while your Mac is offline.

## What it does

- **Capture without bots.** Two independent streams: your microphone through `AVAudioEngine`,
  and everyone else through a Core Audio process tap on system output. Works with Zoom, Meet,
  Teams, or anything else that makes sound. Because it captures audio rather than joining a
  call, nothing needs a meeting bot or a per-app integration, and no app-specific API has to
  support it first.
- **Whatever your audio hardware reports.** Input devices are not all a tidy one channel at
  48 kHz: a virtual or aggregate device — a conferencing driver, a Bluetooth telephony path —
  can present a single microphone as three channels at 24 kHz. Every channel is mixed down to
  the mono the transcriber wants at the rate it wants, derived per buffer from the format the
  device actually delivered, and re-derived if you switch devices mid-recording. The retained
  audio keeps the device's own format, because that file is the evidence.
- **Transcribe on-device.** Each stream gets its own `SpeechTranscriber`, which is where the
  `Me` / `Them` split comes from. Live volatile results drive the in-meeting transcript, which
  follows new lines as they arrive and lets you scroll back without losing your place; final
  results are persisted with timestamps, shown sparsely — once per elapsed minute — so a long
  meeting stays a quiet transcript, not a column of numbers, and there's a place to jump into it
  from.
- **Tell people apart by name.** The channel split can't distinguish three people in one room,
  and `SpeechTranscriber` exposes no speaker information at all. So a Sortformer diarization
  pass runs over the recorded audio after the meeting, then each separated voice is compared
  with the voices you enrolled. Enroll a voice once and it comes back named instead of
  "Speaker 2". A voice that isn't a clear match stays unnamed. Pick who was in a given meeting from a per-meeting roster; fix
  any label by hand, and your correction outranks the model. Once a model-matched name looks
  right, confirm it in one action instead of retyping it line by line — a re-identification pass
  leaves confirmed lines alone, the same as hand-named ones. Rename, confirm, and save a voice
  sample all live behind a per-speaker menu now, so the panel's foreground is talk time (a
  duration and a share of the meeting, per speaker) and a colour-coded timeline of who spoke
  when, not the correction controls themselves. A name nobody has vouched for says so in the
  transcript: a "Speaker 2" or a plain "Me" carries a question mark after it, and a name the
  model matched carries a ring on its chip. Both marks survive greyscale, so which line is
  worth correcting never depends on telling two greys apart.
- **Rough notes are first-class.** A scratchpad sits above the live transcript during the
  meeting. What you bothered to type is the strongest signal about what mattered. When a
  recording stops it isn't processed on the spot: the meeting waits in a short review window
  (two minutes of idle time by default — every edit restarts it; configurable in Settings ›
  General, and directives skip it) where notes you didn't get to type live still make it into
  the enhancement pass, and where you can still set the meeting kind.
  Confirm to process immediately, or walk away and it processes itself. Notes stay editable
  from the meeting's detail view afterward too, for the follow-up thought that occurs to you
  once the call ends — but editing *there* doesn't re-run the enhancement pass below, which is
  stated outright rather than left to be discovered. Write in Markdown and it renders once the
  meeting's been processed — headings, lists, bold, links — with an Edit toggle to get back to
  plain text. Markdown task markers show their checked state. Edit the text to change them.
- **Enhance locally.** Afterwards the on-device Foundation Model merges your rough notes with
  the transcript into a summary, key points, decisions, and action items — attributed to
  whoever committed to them where the transcript supports it, and never promoted past the
  evidence: anything unattributed or disputed lands as a follow-up rather than something an
  agent might act on. Long meetings are handled map-reduce style to fit the model's ~4k-token context
  window.
- **You can see when it's working.** Identifying speakers and writing up a meeting take a
  while, so the app says which of the two it's doing wherever you'd look for the answer: the
  meeting's row in the library, the meeting's own page next to the controls it disables while
  it works, and the menu-bar icon and its menu. That covers every pass that used to run with
  nothing on screen to show for it — the one that starts when the review window ends, the one
  that picks up a meeting a quit interrupted the next time you launch, and a re-identify pass
  you started by hand. The indicator is driven by the pipeline itself, so it goes when the work
  does, whether that work finished or failed.
- **Directives stay local.** Choose Give Direction in the menu bar or main window.
  A recording marked as a directive is excluded from uploads.
- **Optional remote access.** [Server sync](#optional-cheerio-server-sync) moves
  finished meeting text to your account. Local Markdown export remains available.
- **Calendar-aware, optionally.** EventKit supplies the current event to title a recording and
  link it back. Denying calendar access costs you only the convenience.
- **Nothing to configure before your first recording.** First launch walks through the microphone,
  system-audio, and calendar permissions and enrolling your voice. Cheerio needs the microphone
  to start recording. For calls, check that Cheerio is on in **System Settings → Privacy &
  Security → Screen & System Audio Recording**. Cheerio can’t verify this access for you.
  Recordings title themselves — from the
  calendar event, or generated from the transcript when there wasn't one — and any title is
  yours to change by hand.
- **Library, search, and export.** Browse past meetings grouped by day — Today, Yesterday,
  then the weekday or the date — search across titles, notes, transcripts, and speaker names,
  rename or delete a meeting from the list or the meeting itself, and export any meeting as
  Markdown. Choose **Transcript** by the date to jump to the conversation. When your search
  matches spoken words, **Transcript match** jumps to the first matching line and highlights
  the phrase throughout the transcript. **Back to notes** returns to the top. Choose a name
  in the transcript to correct one line or use **Speakers** to rename someone throughout
  the meeting. If Cheerio quit during recording, the recovered meeting shows
  **Recording interrupted** in place of a duration. **Meeting actions** (•••) in
  the toolbar holds Convert and Delete.
  Renaming, exporting, and editing a meeting's notes wait while that meeting is
  being processed — the indicator above says which stage it's in — so nothing ships half of a
  pipeline's output or edits a meeting out from under the pass rewriting it.
- **Nothing selected still shows something useful.** With no meeting open, the main window
  shows this week's upcoming calendar events (when access is granted), how many meetings and
  minutes you've recorded this week, how many follow-ups are still open, the two start actions,
  and a rotating tip. If no voice is enrolled yet, a prompt to fix that leads the way — it comes
  back every launch, in the empty state or as a banner above whatever meeting you do have open,
  until at least one voice is enrolled.
- **It comes to you when it matters.** A notification offers to record when a calendar meeting
  with other people starts (never twice for the same occurrence, never while already
  recording), and another one tells you when a finished meeting's notes are ready. Both
  switches live in the Notifications section of Settings → General.
- **It stops when the call does.** Leave a Google Meet, Zoom, Teams or other call and Cheerio
  says the call ended, then stops recording a minute later. **Keep Recording** calls that off,
  and so does rejoining. It goes by whether a call app is using the microphone, so an in-person
  recording never stops by itself, and a call you left can take longer to notice if the same
  browser is still playing sound. Turn it off in Settings → General.
- **Audio retention you control.** Raw audio is written to disk per channel so a transcription
  failure isn't fatal, then purged on your schedule — discard immediately, 24 hours, 3 days,
  7 days, 30 days, or keep forever. The default is 3 days.
- **Play a meeting back.** While the audio is still on disk, the meeting detail view offers a
  merged play/pause and scrubber over both channels — the affordance is simply absent, not
  disabled, once retention has purged it. The transcript is seekable too: hover any line and a
  play control with that line's time appears at its edge — one click starts playback from that
  moment (VoiceOver gets the same jump as a per-line action). Same rule as the scrubber: no
  retained audio, no control.
- **Transcribe it again, one channel at a time.** A transcript that came out empty or one-sided
  used to be permanent even though the audio survived. While the recording is still on disk,
  the meeting detail view runs transcription over it again — per channel, so recovering your
  side of a call doesn't throw away the side that worked. Lines you renamed or confirmed are
  kept exactly as they are, speaker identification runs over the fresh lines afterward, and the
  meeting can't be double-processed while it's running. Cheerio also says when a channel needs
  it: a channel that recorded real audio and produced no transcript is flagged on the meeting,
  with how long its audio has left, because with the default retention you have three days.

Full scope and non-goals: [`docs/SPEC.md`](docs/SPEC.md).

## Optional Cheerio server sync

Cheerio works without an account. Sync requires 26.12.1 or later. Use 26.12.4
or later so Cheerio stays open after you sign in, and for the [setup guide](https://obviosco.github.io/cheerio/server.html#setup)
in Settings and explicit consent when a provider requests offline access.
**Settings → Sync** connects one Mac to a compatible
Cheerio server. Enter its HTTPS address and choose **Sign in**. Confirm the account
and server shown in Settings. **Automatic sync** starts on for a new
connection. Turn it off before you sign in, or later, to choose meetings yourself.
For a shared Mac and iPhone library, the [server operator](server/README.md#identity)
can register the iPhone separately on server 0.2.0 or later. Both devices
must use the same account and team.

- **This Mac** → **Automatic sync** keeps your meetings the same on every device signed in
  to your account. It uploads meetings you start after connecting or turning it on, sends
  your later edits, and brings in what your other devices add or change. A text export includes the title, times, names, transcript,
  notes, summary and action items. A separately authorized assistant can read it.
  Meeting audio, calendar IDs and directives stay on the Mac.
- Deleting a meeting deletes it from the server and your other devices too, including any
  audio there. The confirmation says so. This needs a server that keeps track of deletions. If
  another device has edits it hasn't sent, it keeps its copy and asks you.
- **Upload earlier meetings** sends every finished meeting that is only on this Mac. To choose
  them yourself, check individual rows, choose **Upload selected** and confirm. This works with
  automatic sync off. If a manual send fails, choose it again. Automatic uploads queue while
  offline and retry while idle. Turning automatic sync off clears pending uploads and leaves
  existing server copies in place.
- With automatic sync off, **Server history** → **Download** adds a meeting to this Mac's library. You can also
  choose **Save separate copy** to compare another device's changes without replacing
  your work. Imported action items are follow-ups for human review.
- Edits made on the server, by an assistant or another device, reach meetings you've
  already synced within a few minutes while Cheerio is idle. Your own unsent edits stay. If both sides changed
  the same part, the meeting shows both choices and replaces nothing until you pick one.
- **People** is independent of meeting uploads and needs a server that supports shared
  identities. **Share my name** tells your team who you are. Your other devices then ask
  whether that’s you and use the same name. Only your account can change it. Cheerio
  doesn’t rewrite past transcripts, and lines under your earlier name stay yours.
- Sharing your voice is a separate choice. Record 5–60 seconds of **your own** voice,
  ideally about 30, or use the recording you made for Participants. Confirm consent and
  choose **Share my voiceprint**. Your team gets your name and a voiceprint: numbers that
  recognize you and can't be played. The recording never leaves your Mac. This needs a
  server that stores voiceprints. Recordings shared from earlier versions are replaced
  with voiceprints the next time your app refreshes People.
- Add clients and other people without an account by name, or choose **Share…** beside a
  voice saved on this Mac. To share their voiceprint too, listen to the sample, then confirm that
  they agreed and that nobody else is speaking. Everyone on your team can change or remove
  these people. If one of them signs in later, they can choose **This is me** to take over.
- Choose **Use on this Mac** beside a voice to add it to Participants, then select it
  under **Who was here**. Use **Refresh** to remove voices that are no longer
  shared, or **Participants** to remove one yourself. **Stop sharing my voiceprint** or
  **Stop sharing me** deletes yours from the server. Other devices remove their copy when
  they next refresh.
- **Disconnect** removes the local credentials, queue and your team's voiceprints.
  Meetings remain on each side. Stop sharing your voiceprint first if you don't want your
  team to have it. Disconnect before switching accounts or servers.

To connect an assistant, use the HTTPS address shown under **Assistant access** in
an MCP client that supports remote OAuth. It gets read-only search and lookup of
your synced meetings, and can edit notes and titles only if whoever runs the server
allows it. Remove the former `cheerio-mcp` command from your client.
The Mac leaves callback settings in place and never runs them. Server sync does
not run commands, publish meetings to customers or schedule processing jobs.

See [server setup and verification](docs/SERVER-SYNC.md) for the deployment contract.

## No service required

Local models are the mechanism, not the point. There's no third-party service Cheerio depends
on and nothing to pay for month to month — you run it, and you control it.

- **Nothing needs the network while a meeting is recorded or processed.** That is the
  invariant, and it holds with the machine in airplane mode: capture, transcription, speaker
  attribution and note generation all run on-device. The diarization model is bundled.
- **Update checks are separate from server sync.** Sparkle fetches the
  update feed at `https://github.com/ObviosCo/cheerio/releases/latest/download/appcast.xml` on a
  daily schedule, and the zip if you accept an update — two requests, not one, both to GitHub
  Releases. Neither a
  scheduled nor a manual check will *start* while a recording is running (see
  [`Cheerio/Updates/AppUpdater.swift`](Cheerio/Updates/AppUpdater.swift)); an update already
  downloading when you hit record is left to finish rather than aborted mid-transfer. You can
  switch the checks off entirely in **Settings → Updates**; nothing else changes if you do.
- **No profile, no analytics — the requests carry nothing optional.** Sparkle's system profile — OS
  version, CPU, model, language appended to the feed request — is off, and the updater
  delegate refuses to add any feed parameters at all. What GitHub sees is what any HTTPS
  download shows a server: connection metadata and a User-Agent naming the app and Sparkle
  versions. No telemetry, analytics or crash reporting.
- **Both models run on-device.** Speech and summarization use Apple's local models; diarization
  runs the bundled Sortformer model on the Neural Engine. The diarization model is downloaded
  at *build* time by a script, never at runtime.
- The [privacy policy](https://obviosco.github.io/cheerio/privacy.html) says what the Mac and iPhone
  apps store, what they can send and how to delete it. On iPhone it is also linked in **Settings**.
- macOS itself may also fetch the speech model
  for your locale on first run.
- Meeting processing always runs locally. Optional sync starts while idle. As with updates,
  a transfer already underway can finish during a new recording.

## Download

Public CI builds the app without signing credentials. A separate, private
workflow builds a reviewed commit and requires approval before signing.
Pushing a tag alone cannot publish an official app.

Prebuilt binaries are attached to [GitHub Releases](https://github.com/ObviosCo/cheerio/releases):
download `Cheerio-<version>.dmg`, open it, and drag Cheerio to `/Applications`. Install it there
rather than running it from `~/Downloads` — macOS runs an app from Downloads under app
translocation, a read-only mount from which Cheerio can't update itself. Builds are signed with
a Developer ID certificate and notarized by Apple, so Gatekeeper opens them without warnings or
right-click ceremony. Requires macOS 27 or later on Apple Silicon (26.8.17 was the last release for
macOS 26).

If you do launch it straight from the DMG or a translocated path, Cheerio notices and offers to
move itself to `/Applications` on the spot — or, if a copy is already installed there, points you
at that one instead of letting two copies collide. On a standard (non-admin) account that can't
write to `/Applications`, it falls back to `~/Applications` instead, which Cheerio treats as
equally stable. A dev build run from a build directory is unaffected; the check only fires for a
launch location Sparkle couldn't have updated anyway.

The `.zip` on the same release is the identical app; it's what the updater downloads, and
Sparkle prefers that format. Either one works if you install it to `/Applications`.

Later versions install themselves, so a second download is never needed. The app checks its own
update feed once a day, offers what it finds, and can be set to download and install without
asking — see **Settings → Updates**, and [No service required](#no-service-required) for exactly
what that costs in network terms.

To build from source instead:

## Requirements

- macOS 27 or later, Apple Silicon
- Xcode 27 or later
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) — `brew install xcodegen`

The `.xcodeproj` is generated, not committed; `project.yml` is the source of truth.

## Building

```sh
git clone https://github.com/ObviosCo/cheerio.git && cd cheerio
```

```sh
./Scripts/bootstrap.sh
```

```sh
open Cheerio.xcodeproj
```

Then build and run the `Cheerio` scheme.

`bootstrap.sh` checks that XcodeGen is installed and that a full Xcode is selected, downloads
the ~108 MB of speaker models (not committed to the repo), and generates the Xcode
project — in that order, which matters: `project.yml` references the model as a folder
reference, so `xcodegen generate` fails on a fresh clone if the model isn't there yet. Every
step is idempotent, so re-running it is cheap.

Re-run it after adding or removing source files, or the build won't see them.

To build from the command line:

```sh
xcodebuild -project Cheerio.xcodeproj -scheme Cheerio -configuration Debug build
```

### The package on its own

`CheerioKit` is a SwiftPM package and builds without Xcode's project machinery:

```sh
cd CheerioKit && swift test
```

`swift build` needs a full Xcode selected via `xcode-select` — the Command Line Tools alone ship
the SDK but not the SwiftData and FoundationModels macro plugins, and the build fails on missing
macros.

### Before you run it

- **Building your own fork or a distributable of your own?** Change one constant,
  leave another alone — they look similar and do opposite jobs. Change
  `PRODUCT_BUNDLE_IDENTIFIER` in `project.yml`, what the built app actually is (now
  the project's real identifier, `co.obvios.cheerio.mac`, not a placeholder; note it
  overrides `options.bundleIdPrefix`, so changing the prefix alone leaves you
  building under Obvios's), *and* `AudioStorage.appBundleIdentifier` in
  `CheerioKit/Sources/CheerioKit/Audio/AudioStorage.swift` — the one CheerioKit
  actually trusts as "the app's identifier," which doesn't follow `project.yml`
  automatically. Change both by hand so your fork uses its own store.

  Do **not** change `AudioStorage.officialBundleIdentifier`, the other constant
  right next to it. It's a fixed `"co.obvios.cheerio.mac"` that exists only to gate
  the `app.cheerio.mac`-to-official migration and the DMG launch-location handoff's
  legacy-install match — both meaningless for a fork, which never shipped under the
  old identifier and has no legacy data of its own to find. It's deliberately not
  the same constant as `appBundleIdentifier`: if it were, a fork that correctly
  changed `appBundleIdentifier` per the paragraph above would end up matching its
  *own* new identifier against this check too, turning both of those behaviors back
  on by accident. Leaving it untouched is what keeps them off.

  An ordinary local Debug build needs none of this: Xcode signs it ad hoc under
  whatever identifier is there, and nothing reads any of these three constants until
  you actually record something.
- **Grant microphone access on first record.** Prompted once; if you deny it, macOS won't ask
  again and you'll need System Settings → Privacy & Security.
- **First launch downloads a speech model.** macOS fetches the `SpeechTranscriber` assets for
  your locale once, per locale, when a recording starts.
- **Enroll your voice in Settings.** Diarization returns names only for voices it has heard
  before. Record **at least 30 seconds** — a longer sample describes your voice better. "Mic
  check" arms a live level meter before you commit to a take, and saving a sample confirms it by
  name instead of quietly resetting the form.
- **On a video call, headphones still give the cleanest capture.** With speakers, the far
  end lands in the retained audio and the live transcript too — but either way the processed
  transcript dedupes the mic's copy of the far end; see the known issue below. There's no
  mode to set; every recording captures both channels the same way.

## Current status

Verified against this commit on macOS 27 / Xcode 27:

| Check | Result |
|---|---|
| `CheerioKit` tests | all pass (`cd CheerioKit && swift test`) |
| `Cheerio` app build | succeeds (3 warnings) |
| End-to-end capture | verified 2026-07-28 — both channels transcribe, notes generate, both CAFs write |
| Speaker differentiation, in person | verified 2026-07-31 — 9/9 segments labelled correctly across 1–2s alternating turns |
| Speaker names from voiceprints | measured on public meeting recordings; **not yet tried** in a real meeting or on an iPhone |
| Live video call | **not yet verified** |
| Speaker bleed (call on speakers) | deduped at the transcript level in post-processing; every drop/keep decision fixture-verified in `BleedDetectorTests` |

Known issues, roughly in priority order:

- **The mic hears your speakers — the transcript no longer says everything twice.** With
  meeting audio playing out loud, the far end still lands in *both* channels, but
  post-processing now detects the mic's near-duplicate of each system-tap line (fuzzy text
  match, gated by overlapping time and timing direction) and excludes it from the transcript,
  the summary, the speakers panel, and everything handed to agents. What keeps the bleed: the
  retained audio (this is a text-level fix, not echo cancellation — that was tried and removed
  in [#167](https://github.com/ObviosCo/cheerio/issues/167) after it silenced a real meeting's
  mic channel, [#159](https://github.com/ObviosCo/cheerio/issues/159)) and the live transcript,
  which shows the duplicates until the recording stops and processing runs. Matching is
  deliberately conservative — genuine cross-talk always survives, so the rare leftover
  duplicate line is the accepted cost.
- **The live transcript shows `Me` / `Them`, not names.** Diarization is a post-pass over the
  recorded files, so names appear only once the recording stops. In an in-person meeting
  everyone is on the mic, so every live line reads "Me" — this looks like a differentiation
  failure and isn't.
- **At most four speakers per channel.** A hard limit of the Sortformer model. Beyond four,
  voices get merged into existing slots; the app tells you who it left out rather than
  truncating silently.
- **In-room vs. remote isn't modelled.** Nothing records which side of the call a participant
  was on, so each one is looked for on both channels.
- **Calendar is mostly read-only.** Recordings get their title and event ID from the current
  event, and a notification offers to record when a meeting starts — but "attach notes back to
  the event" isn't built.
- **Repair only works while the audio is there.** Re-transcription recovers a bad or one-sided
  transcript from the retained recording, so the window to fix one is however long retention
  keeps it — three days by default. Once the audio is purged the transcript is what you have,
  and no re-pass can help. Re-transcribing also doesn't regenerate the summary or the action
  items above it; those were written from the transcript as it stood.

**No Mac App Store.** App Sandbox has to stay off: a sandboxed process tap is created with
`noErr` at every step and then reads pure digital silence, with no permission prompt and no
error anywhere. Measured on identical code: `peak=0.0` sandboxed against `-1.8 dBFS`
unsandboxed. Hardened runtime stays on.

## Project layout

```
cheerio/
├── project.yml       # XcodeGen config → generates Cheerio.xcodeproj
├── Scripts/          # bootstrap.sh — fresh checkout → buildable; render-appicon.swift — app icon
│   └── screenshots/  # Seeds demo meetings and photographs the app; makes site/img
├── CheerioKit/       # SwiftPM package: portable core (macOS + future iOS)
│   └── Sources/CheerioKit/
│       ├── Models/           # SwiftData: Meeting, TranscriptSegment, EnrolledSpeaker
│       ├── Audio/            # CAF recording, retention, excerpts, storage
│       ├── Transcription/    # SpeechAnalyzer/SpeechTranscriber wrapper
│       ├── Diarization/      # Sortformer speaker attribution
│       ├── Summarization/    # Foundation Models wrapper, @Generable output
│       ├── Sync/             # Authorization, queue and imports
│       ├── Onboarding/       # First-run state, portable
│       └── Calendar/         # EventKit wrapper
├── Cheerio/          # macOS app target
│   ├── Audio/        # Mic capture, Core Audio process tap, capture session
│   ├── Design/       # Colour, type, spacing, motion + speaker/recording/processing/status components
│   ├── Resources/    # Models/ — fetched, never committed
│   ├── Updates/      # Sparkle update checks
│   ├── Sync/         # Optional server sign-in, uploads and team references
│   └── Views/        # SwiftUI, incl. Onboarding/ (first-run walkthrough)
├── CheerioScreenshotTests/  # UI tests that photograph the app; CI posts the result to the PR
└── CheerioAccessibilityTests/ # UI audits
```

The rule: anything that could run on iOS lives in `CheerioKit`. System-audio capture is
macOS-only Core Audio, so it stays in the app target.

Design notes and the gotchas worth knowing before you touch the audio path:
[`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

What the app still needs from a designer — an icon, an identity and voice, a review of the
UI, and a website: [`docs/DESIGN-HANDOFF.md`](docs/DESIGN-HANDOFF.md).

## Roadmap

Near-term: an in-room vs. remote toggle per participant, and regenerating a meeting's summary
after its transcript has been repaired (re-transcription itself shipped — #14 — but it leaves
the notes above it as they were).

Both capture channels stay on for every recording, directives included. An earlier
plan had recording modes skip the system tap for solo and in-person recording, on the
assumption that nothing worth capturing comes out of the machine — but input and output can
be different devices, and someone recording alone through AirPods still has system audio
worth keeping. Modes themselves are gone now too ([#167](https://github.com/ObviosCo/cheerio/issues/167)):
every recording captures the same way, with nothing to pick before you start.

Later: an iOS app for in-person meetings, pluggable summarization models via the `LanguageModel`
protocol, semantic search, Obsidian folder auto-export and a first-party CLI.

## Contributing

Issues and pull requests are welcome. Capture and processing must work fully offline.
Confine network access to updates and optional server sync. Keep telemetry out of the app,
portable logic in `CheerioKit`, work off realtime audio callbacks and strict concurrency on.

CI runs `swift format lint --strict` (config in [`.swift-format`](.swift-format)), the package
tests, and an app build on every PR. Two heavier jobs run **on request** instead
(`workflow_dispatch`), because between them they cost about eighteen minutes a PR: the
accessibility audit — every covered screen, light and dark, contrast first, where a finding is
a red check like failing lint — and screenshot previews, which comment the app's screens on a
PR. Dispatch the audit before merging anything that moves a colour, a token or a layout.
Previews are the one exception: they still run automatically when the harness itself changes
(`CheerioScreenshotTests/**`, `Scripts/screenshots/**`), so it can't quietly break and turn up
broken on a release day. Format locally before pushing:

```sh
swift format --in-place --recursive Cheerio CheerioPhone CheerioScreenshotTests CheerioAccessibilityTests CheerioKit/Sources CheerioKit/Tests
```

## License

Cheerio itself is MIT — see [LICENSE](LICENSE). So is **Sparkle**, the updater; its notice
still has to travel with a build, and does.

Two things it depends on are neither MIT nor permissive in the same way:

- **FluidAudio** (Apache-2.0), the Swift wrapper around Sortformer.
- **Sortformer v2.1**, the diarization model — © NVIDIA, licensed
  [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), with the Core ML conversion by
  [FluidInference](https://huggingface.co/FluidInference/diar-streaming-sortformer-coreml)
  under the same license. Redistributing it — including inside a built app — is fine as long
  as the attribution in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) travels with it,
  which the build does for you by bundling that file into the app. The model is kept out of
  the repo because they're ~108 MB, not because the license requires it.
