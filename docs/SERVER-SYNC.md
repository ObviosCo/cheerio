# Optional Cheerio server connection

**Version requirement.** [Cheerio for Mac](https://obviosco.github.io/cheerio/download.html)
26.12.1 introduced **Settings → Sync**. Use 26.12.2 or later for the setup link
and explicit consent for offline access. Version 26.11.1 has local callbacks
and a bundled MCP helper.

Recording and notes work without an account. Sync requires a separately deployed
[Cheerio Server](../server/README.md) and an account from its operator.
The desktop download includes no hosted service or default server address.

The [iPhone development build](IPHONE.md) uses Settings → Cheerio Server.
The operator must enable a separate [iPhone registration](../server/README.md#identity).
**Automatic sync** keeps meetings the same on every device signed in to one account.
It defaults to on for new connections, except on a Mac that connected with 26.12.4 or earlier.
You can switch it off before signing in or later. Existing connections retain their setting.
The cloud button on a meeting lets you upload it manually.
Use the same account and team on every device. Meetings on the server then arrive in each
library by themselves, as text. Audio stays on the recording device.

## Moving from 26.11.1

- Your existing library, local enrollments and retention settings stay in place.
  Local transcription, summaries and Markdown export work without signing in.
  The app does not scan old meetings for upload. Recovery of a stopped recording
  finishes locally even if its old processing plan asked for a command.
- No command runs on completion or from Settings or meeting detail. Preferences
  for prior triggers remain untouched. Older builds may still run them if you
  downgrade. Disable them in the old version before reverting if necessary.
- Remove the old `cheerio-mcp` stdio command from your assistant. Quit any running
  helper from the previous version. Ignore or remove the old discovery file at
  `~/Library/Application Support/Cheerio/mcp-server.json`. The new app leaves
  it alone and never edits another program’s configuration.
- Authorize `https://meetings.example.org/cheerio/mcp` separately in a compatible
  remote MCP client, substituting the operator’s host. Its own grant (default
  `cheerio:mcp`) can only call `list_cheerio_meetings` and `get_cheerio_meeting`
  for the signed-in account. It cannot read local data, write or access voices.
  An operator can enable a [separate edit scope](../server/README.md#configuration) that adds `update_cheerio_meeting`.
  Those edits change the server copy. The apps [bring them in](#changes-made-on-other-devices-or-the-server) while idle. App versions without that
  keep their own copy and show a conflict on upload.
  Review any assistant’s data policy. Custom processing is up to the deployment.
  There is no callback translation, job submission or customer publication.

## Connect

Use **Settings → Sync** on a Mac with a compatible Cheerio server.
The app accepts the HTTPS origin or its `/cheerio/` path. It has no default server.
No network call or sign-in is necessary for recording, processing or export. Confirm the server and account. **Automatic sync** uploads meetings you start from then on, and downloads the ones already on the server. **Upload earlier meetings** sends every finished meeting that is only on this device, once you confirm. Those stay queued until they arrive. You can also choose individual meetings and confirm **Upload selected**. Those sends are one-time. Reselect them after a failure.

## Deployment contract

Register a public OAuth client with the exact callback
`co.obvios.cheerio:/oauth/callback` and enable authorization code with PKCE S256.
The resource on authorization, token exchange and refresh is the absolute HTTPS
URL ending in `/cheerio/api`. The Mac app uses no client secret.
When discovery includes the `offline_access` scope, version 26.12.2 sends
`prompt=consent` during authorization. If the provider withheld a refresh
token from an earlier session, sign in again when prompted. The provider
decides whether to issue one and must recheck membership on refresh.

Serve public JSON metadata at `GET /cheerio/api/config` with `issuer`,
`authorizationEndpoint`, `tokenEndpoint`, `resource` and the registered public
`clientId`. Supply the provider’s exact space-separated `scope`, including the native grant
(default server scope `cheerio:sync`). The client uses discovery verbatim and needs
no ID token. The provider must issue an access token with a single API audience. Both OAuth endpoints must
share the issuer's HTTPS origin. The API resource must match the entered server. Use a trusted server and check the identity provider in the
browser before signing in.

The app uses an ephemeral system sign-in session. Only the matching callback
path and random state can complete the flow. REST requests use a dedicated
access token. HTTP redirects, shared credentials, cookies and disk caching are
disabled. Tokens and the connection identity live in the local macOS Keychain,
typically the login keychain, with item synchronization disabled. The item
inherits that keychain's access, backup and migration policies. A separate
session-bound ledger stores meeting IDs, versions, conflicts and the time
automatic uploads were enabled. If the Keychain is locked at launch, eligible
completions still queue locally under the saved setting. Reconnect restores
that queue only for its original session. Uploads wait for identity verification.
Disconnect clears the queue and stops sync
before removing local credentials. This does not revoke separate assistant grants or delete server data. If cleanup fails, finish disconnecting to
remove any remaining connection data. Sign in with the same account on another
Mac to see private server history.

## Data handling

The completion event enqueues an ID only for eligible meetings started after
automatic uploads were enabled. The recorder never awaits a network request. The app checks for an idle
session and rechecks the signed-in subject and team before each batch. An
already started transfer can finish while a new meeting is recording. A pending
automatic upload retries every two minutes while idle and on relaunch, using the latest
local export. A meeting rejected by server validation leaves the queue for
manual correction and selection while other pending meetings continue. If a data
request returns 401 after identity verification, pending uploads stay queued for
the next idle attempt. Manual actions still require a new click. A 401 on the
identity check permits a refresh.
A rotated token is saved against the original account before checking identity
again. If the Keychain write fails, the app retains the replacement in memory
and pauses data requests until it can save it. Quitting before the save may
require signing in again. If recording starts or the check fails, no data request starts until
identity verification succeeds while idle. A denied grant or changed identity pauses requests. Sign in again with the same server, issuer, client, account and team to resume the queue, or disconnect to clear it. The
server accepts identical retries. It refuses a different stale update. The app then
merges the newer version and retries once. If they overlap, it stops with a conflict.
Listing history never advances the local write version. Only an upload, an import or a
completed merge does.

### Changes made on other devices or the server

The app lists server versions at launch, about every two minutes while idle and on refresh.
Most checks read the 100 newest meetings. Launch, refresh and an hourly check read all of them.
With **Automatic sync** on, the app adds meetings this device doesn't have, unless you
deleted them here. It also updates the ones it has. With it off, a Mac still updates
meetings it already shares, because that sends nothing. On an iPhone the meeting menu has a manual check.
A meeting on both sides without a record of sharing it, such as after reconnecting, is
compared first. If the copies differ, the app asks.

The ledger keeps a short digest of each field from the last version both sides agreed on, never the text.
Comparing it with both copies shows who changed what:

- Changed only on the server: the app takes it.
- Changed only here: the app keeps it. With automatic sync on, it uploads the change.
- Changed on both sides, or a transcript changed on one side and its speaker names on
  the other: nothing is replaced. The meeting offers **Use server version**, **Keep this
  version** and a separate copy to compare.

Changes wait while an open editor holds a copy of the title, notes or a speaker name.
Audio, the calendar link and hidden duplicate lines are never touched. A server copy can turn an
action item into a follow-up but can't make one actionable. New items arrive as follow-ups.
A meeting synced by an earlier app version has no digest. The app records one
from the server if the version hasn't moved. If it has and the copies differ, the app asks.

### Edits made here

With automatic sync on, an edit to a shared meeting uploads when you close the meeting, or
within about two minutes while it stays open and Cheerio is idle. The app reads the server's copy first
and combines the two. A device can't know whose tasks a downloaded meeting holds, so
it leaves the server's record of that alone unless you change it.

### Deletions

Discovery includes `"deletions": true` on servers that keep track of deleted meetings. With such a
server and automatic sync on, deleting a shared meeting deletes it from the server and from
the account's other devices, including any audio there. The confirmation says so.
Otherwise a deletion stays on the device, and automatic sync won't download that meeting again.

- A deletion made offline waits in the queue. Turning automatic sync off keeps it local.
- The app names the last version it saw. If the server has a newer one, it keeps the
  meeting, and the meeting returns to this device with those changes.
- Another device removes its copy only if that copy has no unsent edits and no conflict. Otherwise
  the meeting offers **Keep it on all devices** and **Delete it here too**. A meeting
  that is open closes first.
- A meeting that is only missing from the server, such as after restoring a backup, is
  never deleted here. Audio retention never affects the server or other devices.

Use `GET /cheerio/api/me` to verify subject and team. The Mac sends the
verified identifiers as percent-encoded UTF-8 in `X-Cheerio-Subject` and
`X-Cheerio-Team` on every meeting and voice request. Forward both headers
through any proxy. The server checks them against the authenticated account
before accessing data. A mismatch returns 403 and pauses sync. PUT to
`/cheerio/api/meetings/{uuid}` with `meeting` and `version` (zero on create,
then the confirmed version). GET the same path to retrieve it. List the caller’s
history at `GET /cheerio/api/meetings` with offset and limit. DELETE the same path with
the confirmed `version` in the query. List deletions at `GET /cheerio/api/meetings/deleted`.

`MeetingExport` carries UUID, title, UTC times, names, labeled segments, notes,
summary and actions. The request is limited to 8 MiB. No calendar identifiers,
meeting audio, file paths, directive sessions or stored voice models are included. Imports insert a new SwiftData
meeting without audio. Only a later edit uploads. A comparison
copy gets a new UUID. Remote actions enter as follow-ups. Review the text before
acting on it or making it available to a connected assistant.

### People

**People** shares identities if discovery includes `"people": true`. The app checks
at each refresh, so an upgraded server needs no new sign-in. While connected and
idle it refreshes names at launch and about once an hour, even with automatic
uploads off. [The server's rules](../server/README.md#behavior) describe each route.

- **You.** Sharing your name creates your account's own record. Other devices on the
  account show both names and ask before using it. After that they follow the
  server. Every change sends the version on screen. If another device got there
  first, the app shows the current name and asks you to try again.
- **People without an account.** Any teammate can add, rename or remove them. A
  matching name is only a suggestion. The only automatic matches follow the exact
  recording you downloaded, or a guest who signed in and chose **This is me**.
- **Names on this device.** Transcripts store names, including which lines are
  yours. When the server renames a matched voice, the app keeps its earlier names,
  so past lines and rosters still belong to that person. If a shared name is already in use on the device,
  or could mean you, it gets a “(team)” suffix. Two shared people with
  one name each show part of their permanent ID. Past transcripts are not rewritten.

### Voices

The apps share voiceprints and never upload a recording. A voiceprint is 256 numbers made on
the device by the voice model named in `VoiceprintNaming.model`. It recognizes a person and
can't be played. Sharing one needs `"voiceprints": true` in discovery. With an older server
the apps still share names, and say that the server needs an update.

Your own voice comes from a new take, or from the voice recorder's saved recording
under Participants. The app never offers a sample cut from a meeting, or one saved
before it recorded where samples came from. You confirm consent before anything is sent.
The voiceprint uses at most the first 60 seconds. A new take becomes this device's
recording of you if it has none, because a later voice model needs it to make a new
voiceprint. On an iPhone you can delete it in **Settings**, signed in or not. Otherwise the take is deleted.

A guest's voice may come from a meeting excerpt. The person sharing must play
exactly what the voiceprint is made from, then confirm that the guest agreed and nobody
else is speaking. The server records who confirmed and when.

Voices from the team live under `TeamVoices/` as voiceprints and appear in the participant
roster. Only your own shared voice can be marked as you, on a device that has no
recording of you. Every refresh, including the background one, updates them and removes the
ones that are no longer shared. You and anyone still shared stay in Participants without
a voice, so earlier names keep working and you can add the new one. Refresh and disconnect
check for leftover files even if their participant rows are already gone. Offline copies may
remain until their owner refreshes, removes the voice or disconnects. Disconnecting also
clears matches. Names already in use stay.

**Recordings from earlier versions.** Those versions uploaded and downloaded 16 kHz recordings.
At each refresh, the app:

- replaces your own shared recording, and those of people without an account, with
  voiceprints. The server deletes each recording in the same step and keeps the original
  consent. Teammates' apps replace theirs.
- turns recordings it downloaded before into voiceprints and deletes them.
- keeps only a voiceprint if you choose a teammate whose recording hasn't been replaced yet.

Earlier versions can't use a voiceprint. They drop that person's voice until they update.
Voiceprints from different models are never compared, so someone whose voiceprint
came from another model stays unnamed until both devices run a matching version.

## Verification on a development installation

1. Run the Swift package tests, including `ServerSyncTests`, then build with
   the repository's documented Xcode setup. Use synthetic accounts and data.
2. With no server configured, record and finish a meeting. Sign in and check
   that the server is empty. Enable uploads and finish another meeting offline.
   Restore connectivity and retry. Check one server copy and no audio.
3. Choose **Upload earlier meetings**. Sign in on another test Mac. Both meetings must arrive by
   themselves. Check the transcript, labels, notes and follow-ups.
4. Change the notes on one Mac and close the meeting. Within a few minutes the other must show them.
   Then change the title on one and the notes on the other while both are offline. Both edits must
   reach both Macs. Finally change the same notes on both. One of them must show a conflict on
   the meeting and replace nothing. Try each choice. Verify a different server account cannot read it.
   Delete a meeting on one Mac. It must leave the other, even while open there. Then edit a meeting
   offline on one Mac and delete it on the other. The edited copy must stay and offer both choices.
5. On one Mac record a test voice. Discard it before consent and check the roster
   is unchanged. Repeat with consent, choose it from the other account and check
   local recognition. Check that `TeamVoices/` holds a `.voiceprint` file and no audio.
   Stop sharing, refresh the other Mac and verify removal. Then share a recording from
   an earlier version, open this one and check that the server lists it as a voiceprint.
6. Share a name on one Mac. On the second, check that it asks before using the name.
   Rename it on both without refreshing. The second attempt must show the first
   change. Check that lines under the earlier name still count as yours.
7. Add a guest with a voice, choose it from the other account and check
   recognition. Rename the guest and refresh the other Mac.
8. Disconnect both Macs, confirm the upload queue is clear, then record offline.
