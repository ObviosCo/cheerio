// Command cheerio-server runs the Cheerio sync API and MCP server
// behind a TLS reverse proxy. It does not issue tokens or manage users.
package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"time"

	"github.com/ObviosCo/cheerio/server/api"
	"github.com/ObviosCo/cheerio/server/store"
	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/go-jose/go-jose/v4"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

const (
	base         = "/cheerio/"
	metadataPath = "/.well-known/oauth-protected-resource/cheerio/mcp"
)

type config struct {
	origin, issuer, client, team, teamClaim, syncScope, readScope, iphoneClient, editScope string
}

func env(name, fallback string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return fallback
}

func secureURL(raw string) bool {
	u, err := url.Parse(raw)
	return err == nil && u.Scheme == "https" && u.Hostname() != "" && u.User == nil && !u.ForceQuery && u.RawQuery == "" && u.Fragment == "" && !strings.Contains(raw, "#")
}

func (c config) valid() bool {
	if c.iphoneClient != "" {
		if c.iphoneClient == c.client {
			return false
		}
		// The phone accepts only nonempty visible ASCII client IDs.
		for _, ch := range c.iphoneClient {
			if ch < '!' || ch > '~' || ch == '"' || ch == '\\' {
				return false
			}
		}
	}
	if c.editScope != "" && (c.editScope == c.syncScope || c.editScope == c.readScope || strings.ContainsAny(c.editScope, " \r\n\t\"\\")) {
		return false
	}
	u, err := url.Parse(c.origin)
	if err != nil || !secureURL(c.origin) || u.Path != "" || !secureURL(c.issuer) || c.syncScope == c.readScope || strings.TrimSpace(c.team) == "" || c.teamClaim == "" {
		return false
	}
	for _, v := range []string{c.client, c.syncScope, c.readScope} {
		if v == "" || strings.ContainsAny(v, " \r\n\t\"\\") {
			return false
		}
	}
	return true
}

type caller struct {
	actor store.Actor
	name  string
	edit  bool // may change meetings through MCP
}
type identityKey struct{}

func identity(ctx context.Context) (store.Actor, string, error) {
	user, ok := ctx.Value(identityKey{}).(caller)
	if !ok {
		return store.Actor{}, "", errors.New("sign in required")
	}
	return user.actor, user.name, nil
}

type grant struct {
	config
	audience, scope string
	verifier        *oidc.IDTokenVerifier
}

func (g grant) authenticate(ctx context.Context, raw string) (caller, bool) {
	token, err := g.verifier.Verify(ctx, raw)
	if err != nil || len(token.Audience) != 1 || token.Audience[0] != g.audience || token.Subject == "" {
		return caller{}, false
	}
	// The library verifies the signature, issuer, expiry and resource. An ID
	// token must never substitute for an RFC 9068 bearer access token.
	jws, err := jose.ParseSignedCompact(raw, []jose.SignatureAlgorithm{jose.RS256, jose.ES256, jose.EdDSA})
	if err != nil || len(jws.Signatures) != 1 || jws.Signatures[0].Protected.ExtraHeaders[jose.HeaderType] != "at+jwt" {
		return caller{}, false
	}
	var claims map[string]any
	if token.Claims(&claims) != nil || claims[g.teamClaim] != g.team || claims["cnf"] != nil {
		return caller{}, false
	}
	client, _ := claims["client_id"].(string)
	scope, _ := claims["scope"].(string)
	if client == "" || (g.scope == g.syncScope && client != g.client && client != g.iphoneClient) || !slices.Contains(strings.Fields(scope), g.scope) {
		return caller{}, false
	}
	name, _ := claims["name"].(string)
	// Editing is an extra permission on top of the read scope checked above.
	edit := g.scope == g.readScope && g.editScope != "" && slices.Contains(strings.Fields(scope), g.editScope)
	return caller{actor: store.Actor{Team: g.team, Subject: token.Subject}, name: name, edit: edit}, true
}

func (g grant) protect(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		scheme, raw, ok := strings.Cut(r.Header.Get("Authorization"), " ")
		raw = strings.TrimLeft(raw, " ")
		if ok && strings.EqualFold(scheme, "Bearer") && raw != "" && len(r.Header.Values("Authorization")) == 1 {
			if user, valid := g.authenticate(r.Context(), raw); valid {
				next.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), identityKey{}, user)))
				return
			}
		}
		challenge := "Bearer"
		if g.scope == g.readScope {
			challenge += " resource_metadata=\"" + g.origin + metadataPath + "\""
		}
		w.Header().Set("WWW-Authenticate", challenge)
		http.Error(w, "sign in required", http.StatusUnauthorized)
	})
}

func document(value any) http.HandlerFunc {
	return func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(value)
	}
}

func routes(c config, provider *oidc.Provider, repo api.Repository) (http.Handler, error) {
	var discovery struct {
		JWKS string `json:"jwks_uri"`
	}
	if err := provider.Claims(&discovery); err != nil || !secureURL(discovery.JWKS) {
		return nil, errors.New("the issuer must publish an HTTPS key set")
	}
	endpoint := provider.Endpoint()
	issuer, _ := url.Parse(c.issuer)
	for _, v := range []string{endpoint.AuthURL, endpoint.TokenURL} {
		u, err := url.Parse(v)
		if err != nil || !secureURL(v) || !strings.EqualFold(u.Host, issuer.Host) {
			return nil, errors.New("OAuth endpoints must match the HTTPS issuer origin")
		}
	}
	newGrant := func(path, scope string) grant {
		resource := c.origin + base + path
		return grant{c, resource, scope, provider.Verifier(&oidc.Config{ClientID: resource, SupportedSigningAlgs: []string{"RS256", "ES256", "EdDSA"}})}
	}
	native, assistant := newGrant("api", c.syncScope), newGrant("mcp", c.readScope)
	mux := http.NewServeMux()
	nativeConfig := map[string]any{
		"issuer": c.issuer, "clientId": c.client, "resource": native.audience, "scope": "openid profile email offline_access " + native.scope,
		"authorizationEndpoint": endpoint.AuthURL, "tokenEndpoint": endpoint.TokenURL,
		// Apps offer identity sharing only to servers that advertise it.
		"people": true,
		// Apps that see this share voiceprints and stop uploading recordings.
		"voiceprints": true,
		// Apps delete a meeting everywhere only if the server keeps track of it.
		"deletions": true,
	}
	if c.iphoneClient != "" {
		nativeConfig["iphoneClientId"] = c.iphoneClient
	}
	mux.HandleFunc("GET "+base+"api/config", document(nativeConfig))
	mux.HandleFunc("GET "+metadataPath, document(map[string]any{
		"resource": assistant.audience, "authorization_servers": []string{c.issuer},
		"scopes_supported": []string{assistant.scope}, "bearer_methods_supported": []string{"header"},
	}))
	app := api.New(repo, identity, slog.Default())
	app.Routes(mux, base, native.protect)
	server := mcp.NewServer(&mcp.Implementation{Name: "cheerio", Version: "1"}, &mcp.ServerOptions{Instructions: api.Instructions})
	app.MCPTools(server, nil)
	editor := mcp.NewServer(&mcp.Implementation{Name: "cheerio", Version: "1"}, &mcp.ServerOptions{Instructions: api.EditInstructions})
	app.MCPTools(editor, nil)
	app.MCPEditTools(editor, nil)
	// The TLS proxy preserves the public authority even when the service
	// listens on loopback. Check that exact authority on every MCP request
	// instead of the SDK's loopback-only Host check.
	public, err := url.Parse(c.origin)
	if err != nil || public.Host == "" {
		return nil, errors.New("invalid public origin")
	}
	handler := mcp.NewStreamableHTTPHandler(func(r *http.Request) *mcp.Server {
		if user, _ := r.Context().Value(identityKey{}).(caller); user.edit {
			return editor
		}
		return server
	}, &mcp.StreamableHTTPOptions{
		Stateless: true, JSONResponse: true, DisableLocalhostProtection: true,
	})
	protected := assistant.protect(http.MaxBytesHandler(handler, 1<<20))
	mux.HandleFunc(base+"mcp", func(w http.ResponseWriter, r *http.Request) {
		if !strings.EqualFold(r.Host, public.Host) {
			http.Error(w, "unexpected host", http.StatusForbidden)
			return
		}
		protected.ServeHTTP(w, r)
	})
	return mux, nil
}

// pgx may try alternative hosts or retry without TLS. Validate every route
// before opening the pool. A local Unix socket needs no network transport.
func poolConfig(raw string) (*pgxpool.Config, error) {
	cfg, err := pgxpool.ParseConfig(raw)
	if err != nil {
		return nil, errors.New("invalid database configuration")
	}
	secure := func(host string, c *tls.Config) bool {
		return filepath.IsAbs(host) || (c != nil && !c.InsecureSkipVerify && c.ServerName != "")
	}
	conn := cfg.ConnConfig
	if !secure(conn.Host, conn.TLSConfig) {
		return nil, errors.New("use a local socket or sslmode=verify-full")
	}
	for _, alt := range conn.Fallbacks {
		if !secure(alt.Host, alt.TLSConfig) {
			return nil, errors.New("insecure database fallback")
		}
	}
	return cfg, nil
}

func run(ctx context.Context) error {
	c := config{strings.TrimSuffix(os.Getenv("PUBLIC_URL"), "/"), os.Getenv("OIDC_ISSUER"), env("OIDC_CLIENT_ID", "cheerio-mac"),
		os.Getenv("TEAM_ID"), env("TEAM_CLAIM", "team"), env("SYNC_SCOPE", "cheerio:sync"), env("MCP_SCOPE", "cheerio:mcp"), os.Getenv("OIDC_IPHONE_CLIENT_ID"), os.Getenv("MCP_EDIT_SCOPE")}
	if !c.valid() {
		return errors.New("check PUBLIC_URL, OIDC_ISSUER, TEAM_ID and client scopes")
	}
	raw, err := databaseURL()
	if err != nil {
		return err
	}
	db, err := poolConfig(raw)
	if err != nil {
		return err
	}
	startup, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	client := &http.Client{Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	provider, err := oidc.NewProvider(oidc.ClientContext(startup, client), c.issuer)
	if err != nil {
		return errors.New("could not discover OAuth provider")
	}
	pool, err := pgxpool.NewWithConfig(startup, db)
	if err != nil {
		return errors.New("invalid database configuration")
	}
	defer pool.Close()
	handler, err := routes(c, provider, store.NewPostgres(pool))
	if err != nil {
		return err
	}
	if store.Migrate(startup, pool) != nil {
		return errors.New("could not initialize Cheerio database")
	}
	if err := store.BindIdentity(startup, pool, c.issuer, c.teamClaim, c.team); err != nil {
		return errors.New("could not verify database issuer and team binding")
	}
	// Allow requests to finish during the grace period. On every exit,
	// cancel remaining database work before the deferred pool.Close.
	requests, cancelRequests := context.WithCancel(context.WithoutCancel(ctx))
	defer cancelRequests()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /readyz", readiness(pool.Ping))
	mux.Handle("/", handler)
	srv := http.Server{Addr: env("LISTEN_ADDR", "127.0.0.1:8080"), Handler: mux,
		BaseContext:       func(net.Listener) context.Context { return requests },
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 45 * time.Second, WriteTimeout: 90 * time.Second, IdleTimeout: 90 * time.Second,
		// Avoid echoing malformed request data or panic details to shared logs.
		ErrorLog: log.New(io.Discard, "", 0)}
	stopped := make(chan error, 1)
	go func() { stopped <- srv.ListenAndServe() }()
	select {
	case <-ctx.Done():
		shutdown, stop := context.WithTimeout(context.Background(), 15*time.Second)
		defer stop()
		return shutdownHTTP(shutdown, &srv)
	case <-stopped:
		return errors.New("could not serve Cheerio")
	}
}

func shutdownHTTP(ctx context.Context, srv *http.Server) error {
	if err := srv.Shutdown(ctx); err != nil {
		// Shutdown leaves active connections open when its deadline expires.
		_ = srv.Close()
		return err
	}
	return nil
}

func main() {
	if len(os.Args) > 1 {
		if len(os.Args) != 2 {
			os.Exit(2)
		}
		switch os.Args[1] {
		case "--version":
			fmt.Println("cheerio-server", version)
		case "healthcheck":
			if err := checkReady(env("LISTEN_ADDR", "127.0.0.1:8080")); err != nil {
				slog.Error(err.Error())
				os.Exit(1)
			}
		default:
			slog.Error("usage: cheerio-server [--version|healthcheck]")
			os.Exit(2)
		}
		return
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx); err != nil {
		slog.Error(err.Error())
		os.Exit(1)
	}
}
