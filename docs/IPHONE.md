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
5. Optional [server setup](../server/README.md#identity) requires a public iPhone registration. In Settings → Cheerio Server, enter the HTTPS address and sign in. Verify account and team. Upload an individual meeting from its detail screen or separately opt in to future automatic uploads. In Meetings → Server, search and download text. A comparison copy preserves the local edit on conflict. Disconnecting clears the queue, credentials and downloaded voices. Deleting locally leaves server copies intact.
6. Team voices has a separate consent flow. Only a dedicated 5–60 second take can be shared. Teammates can download the recording for local recognition. Choose up to four voices under Who’s here, including any references. Withdrawal stops future downloads. Refresh removes stale copies on other devices when they reconnect.

## Data and recovery

- The app owns the protected, backup-excluded library and Keychain session. A [WidgetKit Live Activity](https://developer.apple.com/documentation/widgetkit/adding-interactivity-to-widgets-and-live-activities) receives an opaque token, revision, recording state and clock. It needs no shared library entitlement. The [Control Center control](https://developer.apple.com/documentation/widgetkit/creating-controls-to-perform-actions-across-the-system) opens the foreground consent flow.
- Each draft has a persistent UUID, a journal and a mono 16 kHz PCM16 WAV file (about 115 MB/hour). The bounded writer synchronizes the first write, then roughly every four seconds and at close. A new microphone route gets a fresh converter. The saved sample count excludes gaps. Recovery checks the format, repairs stale lengths and drops a partial last sample before offering Resume, Finish or Discard. A recovered draft always requires manual upload.
- A room microphone does not establish identity. Unlabeled segments read **Room**. Follow-ups require review. The ordinary server export excludes audio, device paths, route information and journal entries. Team voice data uses a separate endpoint.

## Internal TestFlight

The manual CI upload targets [Cheerio Meeting Notes](https://appstoreconnect.apple.com/apps/6851530891/testflight/ios). The Home Screen label is Cheerio. Use the iPhone branch and the `cheerio-testflight` GitHub environment. Restrict the environment's deployment branches to `codex/cheerio-iphone` before adding secrets. Review any workflow changes on that branch before pushing.

The export expects an Apple Distribution identity in `IOS_DISTRIBUTION_P12_BASE64` with `IOS_DISTRIBUTION_PASSWORD`, plus two base64 App Store Connect profiles under `IOS_APP_PROFILE_BASE64` and `IOS_ACTIVITY_PROFILE_BASE64`. Both must use that identity. Keep all four in the restricted environment. The separate App Store Connect key authenticates the upload and subsequent processing check.

```sh
gh workflow run ci.yml --repo ObviosCo/cheerio --ref codex/cheerio-iphone -f iphone=upload
```

The workflow uses its run number for both targets, checks the archive, signs during export and uploads for internal testing only. It does not manage testers. If the processing check times out, inspect TestFlight or dispatch `iphone=verify` with `build_number` set to the original run number before attempting another upload.

Recheck `ITSAppUsesNonExemptEncryption` when changing dependencies or networking. This version uses Apple system services for HTTPS, Keychain and file protection, and CryptoKit for hashing.

## Physical verification on an internal build

The CI workflow also checks the embedded extension, model and device family.
Manual `iphone=checks` runs exercise the account and team boundaries with disposable PostgreSQL.
When the runner has an iOS 27 Simulator, the UI test launches onboarding and
checks the library and settings without requesting microphone access.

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
