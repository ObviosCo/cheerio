# Cheerio Server

Run a private meeting library for one team. This optional Go service stores
finished Cheerio exports in PostgreSQL. Each account sees only its own meetings.
A second device can retrieve the same export, and a compatible assistant can
search or read it after a separate authorization. The server never needs
meeting recordings, a desktop process or a particular hosting platform.

**Just recording?** Leave Settings → Sync empty. Capture and local notes work
without a Cheerio account. If someone else operates the service, ask them for
the HTTPS address and use the [Mac guide](https://obviosco.github.io/cheerio/server.html#setup).
This guide is for the person responsible for storage, access and backups.
Mac sync starts at 26.12.1. Use 26.12.2 or later with the reference provider
for the setup link and explicit offline consent needed to obtain a refresh token.

## Choose a deployment

Use an external PostgreSQL 15+ database, a TLS reverse proxy and an OpenID
Connect provider that supports OAuth resource indicators and signed JWT
access tokens. The server supplies no accounts, login page, database or
browser UI. You can run it without a Mac or any other application service.
For a first deployment, use a test domain, an empty database, a test member
and a synthetic meeting. Verify both clients before inviting anyone.

### Docker Compose

For Linux amd64 and arm64, use the [public Cheerio Server image](https://github.com/ObviosCo/cheerio/pkgs/container/cheerio-server).
You can pull `ghcr.io/obviosco/cheerio-server:0.1.0` without a registry login.
The [example configuration](.env.example) pins `CHEERIO_IMAGE` to the digest
of that release so both architectures use the same published version.

For a new installation, start at the root of the current repository checkout.
For an existing installation, keep your configuration and follow the
[upgrade steps](#upgrades-backups-and-recovery).

```sh
cd server
test -e .env || cp -n .env.example .env
mkdir -p -m 700 secrets && chmod 700 secrets
```

**Pull the published image.** [Compose](compose.yaml) uses `pull_policy: never`.
Pull the exact reference Compose will use, then check that the last command
prints `cheerio-server 0.1.0`.

```sh
image="$(docker compose config --images cheerio)"
docker pull "$image"
docker run --rm --network none --read-only "$image" --version
```

**Build from source instead.** To skip the pull, stay in `server/` and
build from the [server/v0.1.0 tag](https://github.com/ObviosCo/cheerio/tree/server/v0.1.0/server).
If your checkout lacks the tag, run `git -C .. fetch origin tag server/v0.1.0`
first. Only the tagged server files go to Docker. Your checkout and local
configuration stay in place.

```sh
git -C .. archive --format=tar refs/tags/server/v0.1.0:server |
  docker build --build-arg VERSION=0.1.0-local -t cheerio-server:0.1.0-local - &&
  docker run --rm --network none --read-only cheerio-server:0.1.0-local --version
```

For this local build, set `CHEERIO_IMAGE=cheerio-server:0.1.0-local` in `.env`.

**Configure the service.** Set the public values in `.env`. Have your secret
manager write one connection string to `secrets/database_url`. Keep the
parent directory private. Give UID 65532 read access to the file inside the
container. For example, on rootful Linux use a host-owned directory with
mode 0700 and a file owned by 65532 with mode 0400. Adjust for user
namespaces or Docker Desktop.
[Compose file secrets](https://docs.docker.com/compose/how-tos/use-secrets/)
are mounted files. Check permissions on the host too. Never put the URL in
the image, Git, build arguments, shell history or service logs.

Once [identity](#identity) and [TLS](#postgresql-and-tls) are configured,
run these commands in `server/`.

```sh
docker compose config --quiet
docker compose up -d
docker compose ps
docker compose exec -T cheerio /cheerio-server healthcheck
```

The [example](compose.yaml) runs as 65532:65532 with a read-only root,
no Linux capabilities and no privilege escalation. Only the host's IPv4
loopback port is published. Run the TLS proxy on that host. A proxy in
another container needs a shared private network instead of a host loopback
address. Keep the plain HTTP listener off the public network. The image has
a CA bundle and no shell. It contains neither persistent state nor credentials.

### Native process

With Go 1.26, from `server/`, run
`go build -trimpath -o cheerio-server ./cmd/cheerio-server`. Supply the
environment below through your process manager, then run `./cheerio-server`
as an unprivileged service account. The executable does not read `.env`.
Send SIGTERM and allow at least 20 seconds for shutdown.

## Configuration

| Variable | Required or default | Meaning |
| --- | --- | --- |
| `PUBLIC_URL` | Required | External HTTPS origin, e.g. `https://meetings.example.org`. Include a nonstandard port. No path, query, credentials or fragment. |
| `OIDC_ISSUER` | Required | Exact HTTPS issuer, including any issuer path and significant trailing slash. |
| `TEAM_ID` | Required | Stable team identifier from your directory, matched exactly. |
| `TEAM_CLAIM` | `team` | Name of a trusted, top-level string claim. |
| `DATABASE_URL_FILE` | Choose one database setting | Path to a single-line connection string, up to 64 KiB. Compose uses `/run/secrets/database_url`. |
| `DATABASE_URL` | Alternative to file | Connection string supplied by the host's secret manager. Setting both fails startup. |
| `LISTEN_ADDR` | `127.0.0.1:8080` native, `0.0.0.0:8080` in image | Plain HTTP behind the proxy. Keep the image on the wildcard listener for port forwarding and the loopback health probe. |
| `OIDC_CLIENT_ID` | `cheerio-mac` | Public Mac client ID. |
| `OIDC_IPHONE_CLIENT_ID` | Empty | Optional, distinct public iPhone client ID, e.g. `cheerio-iphone`. |
| `SYNC_SCOPE` | `cheerio:sync` | Single API scope for the registered native clients. |
| `MCP_SCOPE` | `cheerio:mcp` | Separate single read-only assistant scope. Must differ from the sync scope. |
| `MCP_EDIT_SCOPE` | Empty | Optional extra scope, e.g. `cheerio:edit`, that lets an assistant edit its owner's meetings. A token needs it together with `MCP_SCOPE`. Leave it empty to keep every assistant read-only. |
| `CHEERIO_IMAGE` | Compose only, required | Prebuilt local tag or a pre-pulled verified digest. Compose never pulls implicitly. |
| `CHEERIO_PORT` | Compose only, `8080` | Host loopback port for the proxy. |

## PostgreSQL and TLS

1. Create an empty, dedicated database and an unprivileged login with schema
   creation and table ownership rights there. Restrict network access to the
   service and backup jobs. Encrypt the disks and backups.
2. For TCP use `sslmode=verify-full` and a hostname covered by the database
   certificate. A URL might look like
   `postgres://cheerio:REDACTED@db.example.org:5432/cheerio?sslmode=verify-full&sslrootcert=/trust/db-ca.pem`.
   Percent-encode credentials. The hostname must resolve from the container.
   The example CA path requires a read-only mount. A native private Unix
   socket is also supported. Insecure TCP fallbacks fail startup.
3. If needed, put the following in `compose.override.yaml`. Supply your own
   public CA certificates, never the database or issuer private key.
   `SSL_CERT_FILE` is optional for a privately issued provider certificate.
   Macs must trust the public proxy and provider through their own trust stores.

```yaml
services:
  cheerio:
    volumes:
      - ./db-ca.pem:/trust/db-ca.pem:ro
      - ./issuer-ca.pem:/trust/issuer-ca.pem:ro
    environment:
      SSL_CERT_FILE: /trust/issuer-ca.pem
```

Terminate HTTPS at the proxy. Forward the paths below without rewriting.
Preserve the original Host (including port), Authorization, WWW-Authenticate
and both X-Cheerio-Subject and X-Cheerio-Team request preconditions. Never
synthesize identity headers. Set an 8 MiB body limit, rate limits and
appropriate timeouts. Disable response caching and logging of queries,
credentials, headers and bodies at every hop. An upstream failure can put the
full request URI, including meeting search text, in the Nginx error log even
when the access log is off. Use a dedicated HTTPS virtual host for Cheerio.
This example drops request error details for that host. Keep process health
and aggregate status metrics, and use a redacting sink if you need error
diagnostics. Check for inherited or additional log destinations.

```nginx
access_log off;
error_log /dev/null;
proxy_cache off;
client_max_body_size 8m;
proxy_set_header Host $http_host;
proxy_read_timeout 95s;
location /cheerio/ { proxy_pass http://127.0.0.1:8080; }
location = /.well-known/oauth-protected-resource/cheerio/mcp {
    proxy_pass http://127.0.0.1:8080;
}
location = /readyz { return 404; }
```

In a disposable environment, stop the upstream, request
`/cheerio/api/meetings?q=synthetic-probe` and confirm the marker is absent
from access, error and downstream collector logs. Restart the upstream and
check readiness before inviting users.

## Identity

Use a provider with [resource indicators](https://www.rfc-editor.org/rfc/rfc8707.html)
and [JWT access tokens](https://www.rfc-editor.org/rfc/rfc9068.html).
The optional iPhone registration requires server 0.2.0 or later. The pinned
0.1.0 example supports Mac only. Check the running version before adding a phone.

Register two resources. The examples assume the public origin above.

| Client | Exact resource and sole audience | Requested scopes |
| --- | --- | --- |
| Public native `cheerio-mac` | `https://meetings.example.org/cheerio/api` | `openid profile email offline_access cheerio:sync` |
| Optional native `cheerio-iphone` | `https://meetings.example.org/cheerio/api` | `openid profile email offline_access cheerio:sync` |
| Separate assistant | `https://meetings.example.org/cheerio/mcp` | `cheerio:mcp`, plus `openid` if required by the provider |

1. Register the Mac with no client secret, authorization code, PKCE S256,
   refresh grant and the exact callback `co.obvios.cheerio:/oauth/callback`
   (single slash). For iPhone, add a second public native client using the
   same grants and the exact callback `co.obvios.cheerio.ios:/oauth/callback`.
   Set `OIDC_IPHONE_CLIENT_ID` to its ID. Check that `GET /cheerio/api/config`
   returns `iphoneClientId` alongside the existing Mac `clientId`. Leaving it
   unset preserves Mac-only discovery. Require user consent for offline access.
   Give only these native clients the sync grant. Register the assistant with
   its own approved callback and read-only grant. Return the same stable
   subject and verified team for a person across clients. Email addresses
   are unsuitable identifiers.
2. Restrict each client to its own resource and check current membership
   during login, grant and refresh. Require explicit consent for each client.
   Support the exact `resource` parameter at authorization, code exchange and
   refresh. The Mac sends a fresh state and S256 challenge, then the verifier
   when exchanging the code. For `offline_access`, the Mac sends
   `prompt=consent` starting in 26.12.2. Older clients may need to
   sign in again if the provider omits the refresh token.
3. Serve discovery and signing keys directly over HTTPS without redirects.
   Authorization and token endpoints must share the issuer's HTTPS origin.
   Use short-lived access tokens signed with RS256, ES256 or EdDSA. Include
   header `typ: at+jwt` and claims `iss`, one `aud`, `exp`, stable `sub`,
   `client_id`, a space-separated `scope` and the trusted string team claim.
   An optional `name` is displayed. ID tokens, opaque tokens, sender-bound
   tokens and tokens for a different resource cannot be used here.

### Tested provider example

The [configuration fragment](examples/oidc-provider.mjs) uses
[oidc-provider](https://github.com/panva/node-oidc-provider) 9.16.3. We
exercised both grants with a synthetic user, the Swift client and a separate
MCP client. Integrate `cheerio(publicOrigin, teamFor)` into your provider's
configuration. To add the example iPhone registration, use
`cheerio(publicOrigin, teamFor, { iphone: true })` with
`OIDC_IPHONE_CLIENT_ID=cheerio-iphone`. Merge the clients and resource indicators with your own
settings, grant the requested resource scopes during consent and advertise
the OIDC scopes above. Replace the demo assistant ID and loopback callback.
`teamFor(subject)` must consult a trusted directory and return the authorized
team ID or no value. Do not let users edit the claim. Keep production login,
consent, account lookup, persistence, cookie keys and signing keys under your
control. Disable development interactions. This fragment alone is not an
identity service.

## Verify and troubleshoot

- The process discovers the issuer, runs migrations and checks identity
  binding before serving. On the private listener, `GET /readyz` returns
  204 if PostgreSQL responds and 503 if the ping fails. No error details are
  returned. This probe does not verify the proxy, login or current issuer
  availability. Keep it private. If startup fails, check the secret mount,
  issuer discovery, database grants, CA paths and identity binding.
- From a Mac use `curl -fsS https://meetings.example.org/cheerio/api/config`
  and check the issuer, client, scopes and API resource. An unauthenticated
  `GET /cheerio/api/me` must give 401. Verify the public MCP metadata at
  `/.well-known/oauth-protected-resource/cheerio/mcp`. A public 200 from a
  login page in place of either JSON document indicates a proxy problem.
- Enter the origin in **Settings → Sync**, check the sign-in domain, approve
  access, then check the returned account and team. Choose one synthetic
  finished meeting under **This Mac**, confirm **Upload selected**, then
  check **Server history**. Automatic uploads and team voice sharing remain
  separate choices. Authorize the assistant separately at the MCP resource
  above and read the same meeting. Verify a second account cannot see it.
- For a 401 check issuer, audience, team, token type, client and scope.
  Reauthorize an expired session. On an account conflict check the original
  subject and team before reconnecting. Never log tokens or paste them into
  a third-party debugger. For a version conflict, download a separate copy
  before comparing changes.

## Upgrades, backups and recovery

1. Schedule encrypted [PostgreSQL backups](https://www.postgresql.org/docs/current/backup-dump.html)
   and restore drills. Include schema, data, migration ledger and identity
   binding. Set retention for private notes, voiceprints and withdrawn voice
   samples, including backups. A recording replaced by a voiceprint stays in
   older backups until they expire. So does a deleted meeting.
2. Before upgrading, record the current image digest, issuer, claim and team.
   Stop writes, take a fresh backup and restore it into an isolated empty
   database. For example, use a private libpq service file and protected
   password file with these commands on a trusted backup host.

```sh
umask 077
pg_dump -Fc --no-owner --dbname=service=cheerio --file=cheerio.dump
pg_restore --exit-on-error --no-owner --no-privileges --dbname=service=cheerio_restore cheerio.dump
```

3. Validate the new version against the isolated restore. At startup,
   embedded numbered SQL files run once under a PostgreSQL advisory lock
   in one transaction with `cheerio_schema_migrations`. Do not edit the
   ledger. The first start binds issuer, team claim and team ID. Changes
   require a separate database or a deliberate identity migration.
4. Build or pull the verified image, change `CHEERIO_IMAGE`, start one
   instance with `docker compose up -d` and check readiness, discovery,
   authenticated history and MCP before resuming writes. If the upgrade
   fails, stop the new service. Restore the backup into a fresh database
   and reconnect the previous image and configuration. Do not assume an
   older binary understands a newer schema. Reconcile any intervening writes.

**Maintainers.** The [image workflow](../.github/workflows/server-image.yml)
only tests pull requests. Publication requires a manual dispatch from main
with a version such as `0.1.0` and a matching `server/v0.1.0` tag on that
commit. It targets Linux amd64 and arm64, records a digest for deployment
and leaves desktop release tags alone. Verify the published digest and
package access before sharing a pull command.

## Behavior

- GET /cheerio/api/me returns the current subject, team and name. The server
  derives identity from verified credentials, never a submitted owner.
- PUT /cheerio/api/meetings/{uuid} takes an object with meeting (the Swift
  MeetingExport) and version (zero for creation). Only finished exports with
  kind `meeting` can be synced. Personal directives stay on the device.
  Use the returned version
  for updates. An identical retry succeeds. A conflicting edit returns 409.
  GET the same path to retrieve the current export. GET /cheerio/api/meetings
  accepts q, offset and limit (1–100). Meeting text is untrusted input.
- DELETE /cheerio/api/meetings/{uuid}?version=N erases the caller's meeting. A newer
  version returns 409, so an edit the deleting device hasn't seen survives.
  Repeating it succeeds. So does deleting a meeting the server never got, so an
  upload that arrives late can't bring it back. The server keeps the UUID, a new version and the time, and
  lists them at GET /cheerio/api/meetings/deleted with offset and limit. The
  account's other apps use that list to delete their copies. An older upload can't
  bring the meeting back. PUT with the version from that list restores it. The
  text stays in database backups until they expire. Assistants can't delete meetings.
- GET /cheerio/api/voices lists team enrollments. PUT /cheerio/api/voices/me
  with name, consent set to true and pcm (base64, mono 16 kHz signed 16-bit
  little-endian, 5–60 seconds) shares the actual voice reference. GET
  /cheerio/api/voices/{id} returns raw PCM to team members. DELETE
  /cheerio/api/voices/me withdraws it. Replacement invalidates the old ID.
  Withdrawal stops future downloads. It cannot erase a prior offline copy.
- GET /cheerio/api/voiceprints lists the team voices stored as voiceprints, each
  with its id, name, sharedAt, mine, model and vector (base64, 32 to 2048
  little-endian float32 values). A voiceprint is made on the device. It can be
  compared with others from the same model, but not played back. It still
  identifies a person, so treat it as personal data.
- PUT /cheerio/api/voiceprints/me with model, vector, consent set to true and
  personVersion shares the signed-in account's voiceprint. The account must
  already share its identity. To convert a voice it already shares, send model,
  vector and replaces, the ID of that voice. That keeps the ID, name and time of
  consent. It returns 409 if the voice was withdrawn or replaced in the meantime.
- Saving a voiceprint deletes that person's recording in the same step. The
  voice then leaves GET /cheerio/api/voices, so apps without voiceprints remove
  their downloaded copy and no longer recognize that person. They get 409 if
  they try to upload a recording over a voiceprint. Withdrawal uses the same
  DELETE routes for both. Recordings nobody has converted keep working.
- GET /cheerio/api/people lists the team members who share their own identity.
  PUT /cheerio/api/people/me with name and version (zero to start) names the
  signed-in account. No route changes another account's record. A stale version
  returns 409. That name also replaces the one typed with the account's voice.
  DELETE /cheerio/api/people/me removes the name and the account's voice. To
  share again, GET /cheerio/api/people/me and send the version it returns. A
  withdrawn record has an empty name. An old request cannot undo a withdrawal.
  Apps that share an identity should also send its version as personVersion in
  PUT /cheerio/api/voices/me, which then fails after a withdrawal. Withdrawing
  only the voice advances the version too. Without personVersion, voice sharing
  works as it did before.
- GET /cheerio/api/guests lists people without an account, such as clients.
  Any team member can PUT /cheerio/api/guests/{uuid} with name and version, or
  DELETE it. A removed guest cannot return under the same UUID.
- PUT /cheerio/api/guests/{uuid}/voice with version, pcm and guestAgreed set to
  true shares a guest's voice. The guest is not there to consent, so send
  guestAgreed only after the teammate confirms that the guest agreed. This can
  happen at any time after the call. Optionally include agreedInMeeting, the
  UUID of the meeting where they agreed. The database records who confirmed,
  when and that meeting. Any team member can DELETE the voice, which also
  deletes this record.
  Guest voices also appear in GET /cheerio/api/voices, so existing apps can
  download them and remove withdrawn copies on refresh.
- PUT /cheerio/api/guests/{uuid}/voiceprint with model, vector, version and
  guestAgreed set to true shares a guest's voiceprint, with the same optional
  agreedInMeeting and the same record of who confirmed. To convert the guest's
  recording, send only model, vector and replaces, the guest's voiceId. The
  original record of who confirmed, when and where stays unchanged.
- POST /cheerio/api/guests/{uuid}/claim with version says that a guest is the
  signed-in account, which must already share its identity. This deletes the
  voice shared for them and points the guest at their own record. The server
  never matches people by name.
- GET /cheerio/api/config includes `"people": true` on servers with these routes,
  `"voiceprints": true` on servers that store voiceprints, and `"deletions": true`
  on servers that keep track of deleted meetings. A host that embeds these packages
  and serves its own discovery document must add the same fields.
- MCP supports list_cheerio_meetings and get_cheerio_meeting. With
  `MCP_EDIT_SCOPE` set, a token that carries both scopes also gets
  update_cheerio_meeting. It changes the title, notes, summary, participants,
  action items and speaker names of the caller's own meeting. Transcript text,
  times and voice samples are never available for editing. Every edit names the
  version it is based on, so a stale one fails. Public metadata lists the read
  scope only. Configure the client or the service that issues its tokens to
  request the edit scope, and ask for separate consent.
- An edit through MCP creates a new version on the server. The apps bring it
  into meetings they already share and ask if the person changed the same part.
  App versions without that keep their own copy. Uploading it reports a
  conflict and keeps both.

## Embed or test

Use the api and store packages directly for a hosted integration. The host
must authenticate every REST and MCP request, enforce membership and CSRF
for browser writes, and supply a verified identity function. For MCP Apps
the host can add inline views with the optional view callback. Use one
migration runner per database. Hosts tracking MCP service failures can use
WithToolFailureWrapper to mark sanitized internal errors for middleware.
Validation and missing records remain caller errors. Call store.BindIdentity at startup with the
stable identity namespace before serving requests.

Run `go test -race ./...` and `go vet ./...`. Set TEST_DATABASE_URL only
to a disposable test database to exercise migrations, concurrent writes,
signed test credentials and a read through the MCP endpoint. The end-to-end
test writes a synthetic meeting. Tests need no real provider or recordings.

The repository's MIT license covers the server. The image carries the same
notice at `/usr/share/doc/cheerio-server/LICENSE` and dependency notices
under `/usr/share/doc/cheerio-server/third-party/`. Keep `server/LICENSE` in
sync with the root license so the standalone build context includes it.
