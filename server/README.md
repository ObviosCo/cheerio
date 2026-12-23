# Cheerio Server

Run a private meeting library for one team. This optional Go service stores
finished Cheerio exports in PostgreSQL. Each account sees only its own meetings.
A second device can retrieve the same export, and a compatible assistant can
search or read it after a separate authorization. The server never needs
meeting recordings, a desktop process or a particular hosting platform.

## Run it

Use Go 1.26, PostgreSQL 15 or newer, a TLS reverse proxy and an OpenID Connect
issuer. Give the service a dedicated empty database with table creation rights.
Supply DATABASE_URL through your secret manager. Use a private Unix socket
or TCP with sslmode=verify-full and the trusted server CA. The service applies its own
numbered migrations under a transaction lock when it starts.

```sh
cd server
go build -o /tmp/cheerio-server ./cmd/cheerio-server
export PUBLIC_URL=https://meetings.example.org
export OIDC_ISSUER=https://login.example.org
export TEAM_ID=example-team
/tmp/cheerio-server
```

The default listener is 127.0.0.1:8080. Set LISTEN_ADDR to change it.
Forward /cheerio/ and /.well-known/oauth-protected-resource/cheerio/mcp
unchanged. Preserve the public Host header for MCP, including the port if
specified in PUBLIC_URL. The server checks it even on loopback.
Allow request bodies up to 8 MiB. Disable query-string, body
and Authorization header logging and private response caching at the proxy.
Use encrypted disks and backups, restrict database access and set a retention
policy for private meeting data and withdrawn samples. Protect the public
listener with TLS and rate limits. The first startup binds the database to the issuer, team claim and team ID.
Changing any of them requires a new database or an explicit data migration.

## Identity

Register two distinct resources at your provider.

| Client | Resource under PUBLIC_URL | Scope | Access |
|---|---|---|---|
| Mac | /cheerio/api | cheerio:sync | Own meeting sync and team voice references |
| Assistant | /cheerio/mcp | cheerio:mcp | Read and search own meetings |

The Mac is a public OAuth client. Register cheerio-mac with the exact callback
`co.obvios.cheerio:/oauth/callback`, authorization code with PKCE S256, and
refresh tokens. Grant openid, profile, email, offline_access and the sync
scope. Only this client should be granted sync access. Configure your
assistant separately for the read-only resource. Require user consent for
each connection. The provider must restrict each grant to team members,
including on refresh, and support the resource parameter. It controls
assistant client registration. OAuth authorization and token endpoints must
share the issuer's HTTPS origin. Discovery and signing keys must be served
directly over HTTPS without redirects. Use the same stable subject for each person
across the two clients.

Issue short-lived signed JWT access tokens with typ at+jwt, one exact
audience, issuer, expiry, subject, client_id, a space-separated scope and a
trusted string team claim. The optional name is for display. Use RS256,
ES256 or EdDSA signing keys advertised by the provider. Configure TEAM_CLAIM
(default team), OIDC_CLIENT_ID (default cheerio-mac), SYNC_SCOPE and MCP_SCOPE
to match your provider. A provider that only issues opaque tokens needs an
adapter. There is no built-in sign-in bypass.

The server runs independently. Mac sync requires a compatible desktop build.
This module does not add sync settings to existing Mac installations. A sync
client starts with GET /cheerio/api/config at PUBLIC_URL. Connect
an assistant to PUBLIC_URL/cheerio/mcp with its own authorization. The
standalone service is an API and MCP endpoint. Hosts can supply their own
browser UI using the same API.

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
- GET /cheerio/api/voices lists team enrollments. PUT /cheerio/api/voices/me
  with name, consent set to true and pcm (base64, mono 16 kHz signed 16-bit
  little-endian, 5–60 seconds) shares the actual voice reference. GET
  /cheerio/api/voices/{id} returns raw PCM to team members. DELETE
  /cheerio/api/voices/me withdraws it. Replacement invalidates the old ID.
  Withdrawal stops future downloads. It cannot erase a prior offline copy.
- MCP supports list_cheerio_meetings and get_cheerio_meeting only. No voice
  samples or write operations are available.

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

The repository's MIT license covers the server.
