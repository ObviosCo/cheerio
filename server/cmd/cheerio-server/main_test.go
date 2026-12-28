package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/rsa"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/ObviosCo/cheerio/server/store"
	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/go-jose/go-jose/v4"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Use a disposable local OIDC issuer and real JWT verification. No hosted
// provider, network credentials, customer accounts or recordings are needed.
func TestServer(t *testing.T) {
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	issuer := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		host := "https://" + r.Host
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/.well-known/openid-configuration":
			_ = json.NewEncoder(w).Encode(map[string]string{"issuer": host, "authorization_endpoint": host + "/authorize", "token_endpoint": host + "/token", "jwks_uri": host + "/keys"})
		case "/keys":
			_ = json.NewEncoder(w).Encode(jose.JSONWebKeySet{Keys: []jose.JSONWebKey{{Key: &key.PublicKey}}})
		default:
			http.NotFound(w, r)
		}
	}))
	defer issuer.Close()
	c := config{"https://meetings.example.org", issuer.URL, "mac-test", "test-team", "organization", "sync:write", "meetings:read", "phone-test", "meetings:edit"}
	ctx := oidc.ClientContext(t.Context(), issuer.Client())
	provider, err := oidc.NewProvider(ctx, c.issuer)
	if err != nil {
		t.Fatal(err)
	}
	var repo *store.Postgres
	if url := os.Getenv("TEST_DATABASE_URL"); url != "" {
		admin, err := pgxpool.New(t.Context(), url)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(admin.Close)
		name := fmt.Sprintf("cheerio_oidc_test_%d", time.Now().UnixNano())
		schema := pgx.Identifier{name}.Sanitize()
		if _, err := admin.Exec(t.Context(), "CREATE SCHEMA "+schema); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			if _, err := admin.Exec(context.Background(), "DROP SCHEMA "+schema+" CASCADE"); err != nil {
				t.Error(err)
			}
		})
		cfg, err := pgxpool.ParseConfig(url)
		if err != nil {
			t.Fatal(err)
		}
		cfg.ConnConfig.RuntimeParams["search_path"] = name
		pool, err := pgxpool.NewWithConfig(t.Context(), cfg)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(pool.Close)

		if err := store.Migrate(ctx, pool); err != nil {
			t.Fatal(err)
		}
		for range 2 {
			if err := store.BindIdentity(ctx, pool, c.issuer, c.teamClaim, c.team); err != nil {
				t.Fatal(err)
			}
		}
		for _, values := range [][3]string{{"https://other.test", c.teamClaim, c.team}, {c.issuer, "tenant", c.team}, {c.issuer, c.teamClaim, "other"}} {
			if store.BindIdentity(ctx, pool, values[0], values[1], values[2]) == nil {
				t.Error("accepted a change of identity namespace")
			}
		}
		repo = store.NewPostgres(pool)
	}
	handler, err := routes(c, provider, repo)
	if err != nil {
		t.Fatal(err)
	}
	sign := func(user, team, client, path, scope, typ string) string {
		signer, err := jose.NewSigner(jose.SigningKey{Algorithm: jose.RS256, Key: key}, new(jose.SignerOptions).WithType(jose.ContentType(typ)))
		if err != nil {
			t.Fatal(err)
		}
		b, _ := json.Marshal(map[string]any{"iss": issuer.URL, "aud": c.origin + base + path, "sub": user, "organization": team, "client_id": client, "scope": scope, "exp": time.Now().Add(time.Minute).Unix()})
		obj, err := signer.Sign(b)
		if err != nil {
			t.Fatal(err)
		}
		tok, err := obj.CompactSerialize()
		if err != nil {
			t.Fatal(err)
		}
		return tok
	}
	native := sign("owner", c.team, c.client, "api", c.syncScope, "at+jwt")
	phone := sign("owner", c.team, c.iphoneClient, "api", c.syncScope, "at+jwt")
	call := func(method, path, token, body string, want int) string {
		t.Helper()
		req := httptest.NewRequestWithContext(ctx, method, c.origin+path, strings.NewReader(body))
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		if strings.HasPrefix(path, base+"api/") && (token == phone || token == native) {
			req.Header.Set("X-Cheerio-Subject", "owner")
			req.Header.Set("X-Cheerio-Team", c.team)
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "application/json, text/event-stream")
		req.Header.Set("MCP-Protocol-Version", "2025-11-25")
		rec := httptest.NewRecorder()
		handler.ServeHTTP(rec, req)
		if rec.Code != want {
			t.Fatalf("%s %s got %d want %d", method, path, rec.Code, want)
		}
		return rec.Body.String()
	}
	if !strings.Contains(call("GET", base+"api/config", "", "", 200), "mac-test") || !strings.Contains(call("GET", metadataPath, "", "", 200), "meetings:read") {
		t.Fatal("metadata")
	}
	reader := sign("owner", c.team, "assistant", "mcp", c.readScope, "at+jwt")
	for _, raw := range []string{"", reader, sign("owner", "wrong", c.client, "api", c.syncScope, "at+jwt"), sign("owner", c.team, "other", "api", c.syncScope, "at+jwt"), sign("owner", c.team, c.client, "api", c.syncScope, "JWT"), sign("owner", c.team, c.client, "api", c.readScope, "at+jwt")} {
		call("GET", base+"api/me", raw, "", 401)
	}
	call("GET", base+"api/me", native, "", 200)
	if !strings.Contains(call("GET", base+"api/config", "", "", 200), `"iphoneClientId":"phone-test"`) {
		t.Fatal("missing phone registration")
	}
	if call("GET", base+"api/me", phone, "", 200) != call("GET", base+"api/me", native, "", 200) {
		t.Fatal("different identity across clients")
	}
	t.Run("MacOnly", func(t *testing.T) {
		legacy := c
		legacy.iphoneClient = ""
		h, err := routes(legacy, provider, repo)
		if err != nil {
			t.Fatal(err)
		}
		doc := httptest.NewRecorder()
		h.ServeHTTP(doc, httptest.NewRequest(http.MethodGet, c.origin+base+"api/config", nil))
		if doc.Code != 200 || strings.Contains(doc.Body.String(), "iphoneClientId") || !strings.Contains(doc.Body.String(), "mac-test") {
			t.Fatal("unexpected Mac-only configuration")
		}
		for token, want := range map[string]int{native: 200, phone: 401} {
			req := httptest.NewRequest(http.MethodGet, c.origin+base+"api/me", nil)
			req.Header.Set("Authorization", "Bearer "+token)
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, req)
			if rec.Code != want {
				t.Errorf("unexpected Mac-only status %d, want %d", rec.Code, want)
			}
		}
	})
	t.Run("BearerScheme", func(t *testing.T) {
		for _, prefix := range []string{"bearer ", "BEARER ", "Bearer   "} {
			req := httptest.NewRequestWithContext(ctx, "GET", c.origin+base+"api/me", nil)
			req.Header.Set("Authorization", prefix+native)
			rec := httptest.NewRecorder()
			handler.ServeHTTP(rec, req)
			if rec.Code != http.StatusOK {
				t.Errorf("scheme %q: got HTTP %d", prefix, rec.Code)
			}
		}
	})
	call("GET", base+"api/voices", reader, "", 401)
	call("POST", base+"mcp", native, "", 401)
	tools := call("POST", base+"mcp", reader, `{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}`, 200)
	if !strings.Contains(tools, "list_cheerio_meetings") || !strings.Contains(tools, "get_cheerio_meeting") || strings.Contains(tools, "voices") {
		t.Fatalf("unexpected MCP tools: %s", tools)
	}
	editor := sign("owner", c.team, "assistant", "mcp", c.readScope+" "+c.editScope, "at+jwt")
	list := `{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}`
	if strings.Contains(tools, "update_cheerio_meeting") || !strings.Contains(call("POST", base+"mcp", editor, list, 200), "update_cheerio_meeting") {
		t.Fatal("editing must follow its own scope")
	}
	call("POST", base+"mcp", sign("owner", c.team, "assistant", "mcp", c.editScope, "at+jwt"), list, 401)
	t.Run("PublicHostOnLoopback", func(t *testing.T) {
		srv := httptest.NewServer(handler)
		defer srv.Close()
		for host, want := range map[string]int{"meetings.example.org": 200, "other.example.org": 403} {
			req, err := http.NewRequestWithContext(ctx, "POST", srv.URL+base+"mcp",
				strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}`))
			if err != nil {
				t.Fatal(err)
			}
			req.Host = host
			req.Header.Set("Authorization", "Bearer "+reader)
			req.Header.Set("Content-Type", "application/json")
			req.Header.Set("Accept", "application/json, text/event-stream")
			req.Header.Set("MCP-Protocol-Version", "2025-11-25")
			res, err := srv.Client().Do(req)
			if err != nil {
				t.Fatal(err)
			}
			body, err := io.ReadAll(res.Body)
			res.Body.Close()
			if err != nil || res.StatusCode != want || (want == 200 && !strings.Contains(string(body), "list_cheerio_meetings")) {
				t.Fatalf("host %s: got %d, want %d and expected MCP response", host, res.StatusCode, want)
			}
		}
	})
	if repo == nil {
		return
	}
	t.Run("Postgres", func(t *testing.T) {
		id := "17F0DBCE-1500-4839-90C3-DF505326A239"
		path := base + "api/meetings/" + id
		data := `{"version":0,"meeting":{"uuid":"` + id + `","title":"Synthetic session","startedAt":"2026-01-01T00:00:00Z","endedAt":"2026-01-01T00:29:00Z","kind":"meeting","segments":[],"actionItems":[],"roughNotes":"Only for the owner"}}`
		saved := call("PUT", path, phone, data, 200)
		if call("GET", path, native, "", 200) != saved || call("PUT", path, phone, data, 200) != saved {
			t.Fatal("phone retry or Mac readback changed the export")
		}
		if !strings.Contains(call("GET", base+"api/meetings?q=Synthetic&offset=0&limit=30", native, "", 200), "Synthetic session") {
			t.Fatal("Mac search missed the phone export")
		}
		call("PUT", path, native, strings.Replace(data, "Synthetic session", "Stale edit", 1), 409)
		call("GET", path, sign("another", c.team, c.client, "api", c.syncScope, "at+jwt"), "", 404)
		msg := `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_cheerio_meeting","arguments":{"uuid":"` + id + `"}}}`
		if !strings.Contains(call("POST", base+"mcp", reader, msg, 200), "Only for the owner") {
			t.Fatal("missing export")
		}
		if strings.Contains(call("POST", base+"mcp", sign("another", c.team, "assistant", "mcp", c.readScope, "at+jwt"), msg, 200), "Only for the owner") {
			t.Fatal("disclosed export")
		}
		edit := `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"update_cheerio_meeting","arguments":{"uuid":"` + id + `","version":1,"roughNotes":"Edited notes"}}}`
		if strings.Contains(call("POST", base+"mcp", reader, edit, 200), `"version":2`) || call("GET", path, native, "", 200) != saved {
			t.Fatal("edited with a read-only grant")
		}
		other := sign("another", c.team, "assistant", "mcp", c.readScope+" "+c.editScope, "at+jwt")
		if !strings.Contains(call("POST", base+"mcp", other, edit, 200), "not found") {
			t.Fatal("edited another person's meeting")
		}
		if got := call("POST", base+"mcp", editor, edit, 200); !strings.Contains(got, `"version":2`) {
			t.Fatalf("edit failed: %s", got)
		}
		if got := call("GET", path, native, "", 200); !strings.Contains(got, "Edited notes") || !strings.Contains(got, "Synthetic session") {
			t.Fatal("Mac cannot read the edit")
		}
		if !strings.Contains(call("GET", base+"api/meetings?q=Edited", native, "", 200), "Synthetic session") {
			t.Fatal("search missed the edit")
		}
		// A device still on version 1 must not overwrite the edit.
		call("PUT", path, native, strings.Replace(strings.Replace(data, `"version":0`, `"version":1`, 1), "Synthetic session", "From the Mac", 1), 409)
	})
	t.Run("SharedIdentity", func(t *testing.T) {
		path := base + "api/people"
		if !strings.Contains(call("GET", base+"api/config", "", "", 200), `"people":true`) {
			t.Fatal("server does not advertise identity sharing")
		}
		call("PUT", path+"/me", reader, `{"name":"Sample","version":0}`, 401)
		saved := call("PUT", path+"/me", phone, `{"name":"Sample","version":0}`, 200)
		if call("PUT", path+"/me", native, `{"name":"Sample","version":0}`, 200) != saved {
			t.Fatal("phone and Mac disagree about the same account")
		}
		call("PUT", path+"/me", native, `{"name":"Other","version":0}`, 409)
		peer := sign("another", c.team, c.client, "api", c.syncScope, "at+jwt")
		if got := call("GET", path, peer, "", 200); !strings.Contains(got, `"name":"Sample"`) || !strings.Contains(got, `"mine":false`) {
			t.Fatal("teammate cannot see the shared identity")
		}
		call("DELETE", path+"/me", native, "", 204)
		if strings.Contains(call("GET", path, peer, "", 200), "Sample") {
			t.Fatal("withdrawn identity is still listed")
		}
	})
	t.Run("Voiceprint", func(t *testing.T) {
		if !strings.Contains(call("GET", base+"api/config", "", "", 200), `"voiceprints":true`) {
			t.Fatal("server does not advertise voiceprints")
		}
		if !strings.Contains(call("GET", base+"api/config", "", "", 200), `"deletions":true`) {
			t.Fatal("server does not advertise meeting deletion")
		}
		peer := sign("another", c.team, c.client, "api", c.syncScope, "at+jwt")
		recording := `{"name":"Sample","consent":true,"pcm":"` + base64.StdEncoding.EncodeToString(make([]byte, 5*store.PCMBytesPerSecond)) + `"}`
		var voice store.Voice
		if err := json.Unmarshal([]byte(call("PUT", base+"api/voices/me", phone, recording, 200)), &voice); err != nil {
			t.Fatal(err)
		}
		vector := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0, 0, 0, 63}, 256))
		call("PUT", base+"api/voiceprints/me", reader, `{}`, 401)
		call("PUT", base+"api/voiceprints/me", native, `{"model":"model-1","vector":"`+vector+`","replaces":"`+voice.ID+`"}`, 200)
		if got := call("GET", base+"api/voiceprints", peer, "", 200); !strings.Contains(got, vector) || !strings.Contains(got, voice.ID) {
			t.Fatal("teammate cannot use the voiceprint")
		}
		if strings.Contains(call("GET", base+"api/voices", peer, "", 200), voice.ID) {
			t.Fatal("converted recording is still listed")
		}
		call("GET", base+"api/voices/"+voice.ID, peer, "", 404)
		call("PUT", base+"api/voices/me", phone, recording, 409)
		call("DELETE", base+"api/voices/me", phone, "", 204)
		if strings.Contains(call("GET", base+"api/voiceprints", peer, "", 200), vector) {
			t.Fatal("withdrawn voiceprint is still listed")
		}
	})
	t.Run("PhoneTeamVoice", func(t *testing.T) {
		pcm := make([]byte, 5*store.PCMBytesPerSecond)
		body := `{"name":"Sample","consent":true,"pcm":"` + base64.StdEncoding.EncodeToString(pcm) + `"}`
		path := base + "api/voices/"
		call("PUT", path+"me", phone, strings.Replace(body, "true", "false", 1), 400)
		var voice store.Voice
		if err := json.Unmarshal([]byte(call("PUT", path+"me", phone, body, 200)), &voice); err != nil || voice.ID == "" {
			t.Fatal("invalid voice confirmation")
		}
		peer := sign("another", c.team, c.client, "api", c.syncScope, "at+jwt")
		if got := call("GET", path+voice.ID, peer, "", 200); got != string(pcm) {
			t.Fatal("teammate downloaded different audio")
		}
		call("GET", path+voice.ID, sign("another", "other", c.iphoneClient, "api", c.syncScope, "at+jwt"), "", 401)
		call("DELETE", path+"me", phone, "", 204)
		call("GET", path+voice.ID, peer, "", 404)
	})
}

func TestShutdownCancelsOutstandingRequest(t *testing.T) {
	entered, finished := make(chan struct{}), make(chan struct{})
	release := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		close(entered)
		select {
		case <-r.Context().Done():
			close(finished)
		case <-release:
		}
	}))
	defer srv.Close()
	defer close(release)
	go func() {
		resp, err := srv.Client().Get(srv.URL)
		if err == nil {
			resp.Body.Close()
		}
	}()
	select {
	case <-entered:
	case <-time.After(3 * time.Second):
		t.Fatal("request did not start")
	}
	deadline, cancel := context.WithTimeout(t.Context(), time.Millisecond)
	defer cancel()
	if err := shutdownHTTP(deadline, srv.Config); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected grace period to expire: %v", err)
	}
	select {
	case <-finished:
	case <-time.After(3 * time.Second):
		t.Fatal("request context remained active")
	}
}

func TestInvalidOptions(t *testing.T) {
	c := config{"https://demo.test", "https://issuer.test", "client", "team", "team", "sync", "read", "", ""}
	for _, id := range []string{c.client, "bad id", "bad\n", "hidden\x00", "phone🎤"} {
		bad := c
		bad.iphoneClient = id
		if bad.valid() {
			t.Errorf("accepted invalid iPhone registration %q", id)
		}
	}
	if !c.valid() {
		t.Fatal("valid config rejected")
	}
	for _, bad := range []string{"http://demo.test", "https://demo.test?x=1", "https://user@demo.test", "https://demo.test/path"} {
		b := c
		b.origin = bad
		if b.valid() {
			t.Errorf("accepted %s", bad)
		}
	}
	for _, scope := range []string{c.syncScope, c.readScope, "two words"} {
		bad := c
		bad.editScope = scope
		if bad.valid() {
			t.Errorf("accepted edit scope %q", scope)
		}
	}
	c.readScope = c.syncScope
	if c.valid() {
		t.Error("accepted shared read/write scope")
	}
}

func TestDatabaseTransport(t *testing.T) {
	for uri, valid := range map[string]bool{
		"postgres:///db?host=/tmp&sslmode=disable":                true,
		"postgres://db.example.org/db?sslmode=verify-full":        true,
		"postgres://db.example.org/db?sslmode=prefer":             false,
		"postgres://db.example.org/db?sslmode=disable":            false,
		"postgres:///db?host=/tmp,db.example.org&sslmode=disable": false,
	} {
		if _, err := poolConfig(uri); (err == nil) != valid {
			t.Errorf("unexpected result for %s: %v", uri, err)
		}
	}
}

func TestRejectInsecureKeyLocation(t *testing.T) {
	issuer := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		host := "https://" + r.Host
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]string{"issuer": host, "authorization_endpoint": host + "/authorize", "token_endpoint": host + "/token", "jwks_uri": "http://issuer.test/keys"})
	}))
	defer issuer.Close()
	provider, err := oidc.NewProvider(oidc.ClientContext(t.Context(), issuer.Client()), issuer.URL)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := routes(config{issuer: issuer.URL}, provider, nil); err == nil {
		t.Error("accepted insecure signing key endpoint")
	}
}
