# Cheerio for iPhone

The native development target is for in-person meetings on Apple Intelligence-capable iPhones running iOS 27 or later. It records one microphone. Phone calls, FaceTime, VoIP and system audio are outside the recording path. Recording, review and export work without an account. Speech assets and Apple Intelligence readiness are checked separately.

## Build

Use Xcode 27 with the iOS platform installed, an Apple Silicon Mac and XcodeGen. From the repository root, run the following for the same unsigned device build used by CI.

```sh
./Scripts/bootstrap.sh
xcodebuild build -project Cheerio.xcodeproj -scheme CheerioPhone \
  -configuration Debug -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
```

For a device build, open the generated project, select the CheerioPhone scheme and choose a signing team for both the app (`co.obvios.cheerio.ios`) and its embedded extension (`co.obvios.cheerio.ios.activity`). Select the development iPhone and run. Signing and distribution are separate from the Mac release workflow. The deployment target and device family restrict the build to iPhone on iOS 27+. Check Apple Intelligence eligibility separately when selecting testers.

## Try it

1. Allow the microphone and optionally install speech for your language. Installed speech supports offline transcription. You can skip this step and retry from a meeting while its audio is retained.
2. Ask everyone to agree to recording, transcription and any sharing. Tap **Everyone agrees · Record**. Check the actual input and level. **Starting** changes to **Recording** after the first synchronized write. Add rough notes, mark a moment or open Transcript for a live preview.
3. Lock the phone. The Live Activity shows state and elapsed time. Pause and Stop are authenticated actions. Resume in the app after a pause or interruption. Open Cheerio directly if Live Activities are disabled. The Control Center control and the Open recorder shortcut for the Action button bring up the app for consent.
4. Stop to save. Keep Cheerio open for transcription, speaker labeling and notes. The work can resume after reopening and waits during Low Power Mode or high thermal pressure. Tap a timestamp to play audio, tap a speaker to correct a line or matching lines, or share Markdown from the meeting menu. The default audio retention is three days. Shortening retention affects existing meetings.
5. Optional [server setup](../server/README.md#identity) requires a public iPhone registration. In **Settings → Cheerio Server**, enter the HTTPS address. **Automatic sync** starts on for new connections. You can switch it off before signing in or later in settings. Confirm the server and account after sign-in. Meetings from your other devices then arrive in the library by themselves. In **Meetings → Server**, search all of them, or download one yourself if automatic sync is off. A comparison copy preserves the local edit on conflict.
6. **People** shares your name with your team, if the server supports it. Your voice has a separate consent flow and needs a dedicated 5–60 second take. Your team gets a voiceprint, and the take stays on the iPhone until you delete it in **Settings**. **Recognize me here** uses the voiceprint you shared from another device. You can also add clients by name. Sharing a client’s voice needs a Mac. Teammates can use shared voiceprints for local recognition. Choose up to four voices under Who’s here, including theirs. When you stop sharing yours, other devices remove it at their next refresh.

## Data and recovery

- Automatic sync uploads text when a new meeting finishes its first transcription, and again after you edit it. Older meetings and recovered recordings stay on the iPhone until you choose **Upload earlier meetings** in the server settings. Tap the cloud button on a meeting to upload just that meeting. The **Server settings** item in the meeting menu opens the same sync switch.
- With automatic sync on, new meetings, edits and deletions from your other devices also reach the iPhone, when the app opens and about every two minutes while it's open and idle. With it off, use **Check for server changes** in the meeting menu. An edit made just before you leave the app may wait until you open it again. If both sides changed the same part, the meeting asks which version to keep.
- Turning sync off cancels pending uploads. The app keeps the saved setting across launches, upgrades and sign-in renewals. Disconnecting clears the queue, credentials and your team’s voiceprints. With automatic sync on, deleting a shared meeting also deletes it from the server and your other devices, if the server supports that. The confirmation says which. Otherwise the server copy stays.
- The app owns the protected, backup-excluded library and Keychain session. A [WidgetKit Live Activity](https://developer.apple.com/documentation/widgetkit/adding-interactivity-to-widgets-and-live-activities) receives an opaque token, revision, recording state and clock. It needs no shared library entitlement. The [Control Center control](https://developer.apple.com/documentation/widgetkit/creating-controls-to-perform-actions-across-the-system) opens the foreground consent flow.
- Each draft has a persistent UUID, a journal and a mono 16 kHz PCM16 WAV file (about 115 MB/hour). The bounded writer synchronizes the first write, then roughly every four seconds and at close. A new microphone route gets a fresh converter. The saved sample count excludes gaps. Recovery checks the format, repairs stale lengths and drops a partial last sample before offering Resume, Finish or Discard. A recovered draft always requires manual upload.
- A room microphone does not establish identity. Unlabeled segments read **Room**. Follow-ups require review. The ordinary server export excludes audio, device paths, route information and journal entries. Team voice data uses a separate endpoint.

## Distribution

Public CI runs unsigned builds and checks the app and Live Activity. Official
uploads use a separate, private release workflow. A maintainer reviews the
source commit and approves signing before uploading a build to App Store
Connect. Internal TestFlight builds remain restricted to internal testers.

The [privacy policy](../site/privacy.html) is linked in Settings and on the App Store. Update it in the same pull request as any change to what the app stores or sends.

Recheck `ITSAppUsesNonExemptEncryption` when changing dependencies or networking. This version uses Apple system services for HTTPS, Keychain and file protection, and CryptoKit for hashing.

## Physical verification on an internal build

The CI workflow also checks the embedded extension, model and device family.
Manual CI runs exercise the account and team boundaries with disposable PostgreSQL.
When the runner has an iOS 27 Simulator, UI tests check onboarding, navigation,
the sync switch and manual upload confirmation without requesting microphone access.
The `iphone-sync` artifact contains screenshots from a synthetic account and meeting.

Use disposable accounts and synthetic fixtures. Record the device, OS, locale, asset readiness and power settings for each run. An unsigned build alone cannot establish these results.

| Exercise | Verify |
| --- | --- |
| Lock for 30 minutes, stop from the Live Activity, then upload to a test server | Compare saved duration with the timer. Open the private text copy on Mac and confirm the audio stayed on the phone. |
| Record locked for two hours in airplane mode | Measure battery, thermal state, disk growth and playback gaps. Force termination in a separate run and measure lost samples against the five-second target. |
| Deny permission, disconnect input, take a call, run low on space, disable Live Activities | Verify clear state, no automatic microphone restart, recoverable notes, correct retention and explicit discard. |
| Try one to five speakers, unavailable speech and unavailable Apple Intelligence | Check the four-person limit, neutral labels, manual corrections and retries. |
| Use light and dark appearance, VoiceOver, large type, reduced motion, StandBy and both Island and non-Island phones | Check locked authentication, duplicate commands, no private details and no stale running timer after stop. |
| Switch accounts, work offline, update from both devices, withdraw a voice | Check queue isolation, preserved conflicts, retry, consent, team separation and cleanup on refresh or disconnect. |

Tracked in [#81](https://github.com/ObviosCo/cheerio/issues/81).
