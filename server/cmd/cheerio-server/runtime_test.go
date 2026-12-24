package main

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestDatabaseSecret(t *testing.T) {
	const value = "postgres://user:synthetic@db.example/test?sslmode=verify-full"
	path := filepath.Join(t.TempDir(), "secret")
	for _, tc := range []struct {
		name, env, file, contents string
		ok                        bool
	}{
		{"missing", "", "", "", false},
		{"existing env", value, "", "", true},
		{"both", value, path, value, false},
		{"file", "", path, value + "\r\n", true},
		{"empty", "", path, "  ", false},
		{"multiple", "", path, value + "\n" + value, false},
		{"too long", "", path, strings.Repeat("x", 65537), false},
		{"missing file", "", path + "-synthetic", "", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("DATABASE_URL", tc.env)
			t.Setenv("DATABASE_URL_FILE", tc.file)
			if err := os.WriteFile(path, []byte(tc.contents), 0600); err != nil {
				t.Fatal(err)
			}
			got, err := databaseURL()
			if tc.ok {
				if err != nil || got != value {
					t.Fatal("wrong connection string")
				}
			} else if err == nil || got != "" || strings.Contains(err.Error(), "synthetic") {
				t.Fatal("invalid secret was accepted or exposed")
			}
		})
	}
}

func TestReadiness(t *testing.T) {
	for _, status := range []int{204, 503} {
		h := readiness(func(ctx context.Context) error {
			d, ok := ctx.Deadline()
			if !ok || time.Until(d) > 2*time.Second {
				t.Fatal("ping must have a deadline")
			}
			if status == 503 {
				return errors.New("private database details")
			}
			return nil
		})
		w := httptest.NewRecorder()
		h(w, httptest.NewRequest("GET", "/readyz", nil))
		if w.Code != status || w.Body.Len() != 0 || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("unexpected readiness response %d", w.Code)
		}
	}
}

func TestHealthCommand(t *testing.T) {
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/readyz" {
			t.Error("unexpected probe path")
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer s.Close()
	addr := s.Listener.Addr().String()
	_, port, _ := net.SplitHostPort(addr)
	if err := checkReady("0.0.0.0:" + port); err != nil {
		t.Fatal(err)
	}
	redirect := httptest.NewServer(http.RedirectHandler(s.URL+"/readyz", http.StatusFound))
	defer redirect.Close()
	for _, bad := range []string{"broken", redirect.Listener.Addr().String()} {
		if checkReady(bad) == nil {
			t.Error("probe accepted invalid address or redirect")
		}
	}
}
