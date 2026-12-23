package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"time"
)

// Set by the container build. Local Go builds can still identify themselves.
var version = "dev"

func databaseURL() (string, error) {
	raw, file := os.Getenv("DATABASE_URL"), os.Getenv("DATABASE_URL_FILE")
	if (raw == "") == (file == "") {
		return "", errors.New("set exactly one of DATABASE_URL or DATABASE_URL_FILE")
	}
	if file != "" {
		f, err := os.Open(file)
		if err != nil {
			return "", errors.New("cannot open database secret")
		}
		defer f.Close()
		const max = 64 << 10
		b, err := io.ReadAll(io.LimitReader(f, max+1))
		if err != nil || len(b) > max {
			return "", errors.New("cannot read database secret")
		}
		raw = strings.TrimRight(string(b), "\r\n")
	}
	if strings.TrimSpace(raw) == "" || strings.ContainsAny(raw, "\r\n\x00") {
		return "", errors.New("expected a single nonempty database connection string")
	}
	return raw, nil
}

// Operational probe only. Do not forward this route through the public proxy.
func readiness(ping func(context.Context) error) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
		defer cancel()
		if ping(ctx) != nil {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}
}

// The scratch image has no shell or curl. Connect only to the listener on
// this container's loopback interface. Never follow redirects or use a proxy.
func checkReady(addr string) error {
	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		return errors.New("invalid LISTEN_ADDR")
	}
	loopback := "127.0.0.1"
	if strings.Contains(host, ":") {
		loopback = "::1"
	}
	client := &http.Client{Timeout: 3 * time.Second, Transport: &http.Transport{}, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Get("http://" + net.JoinHostPort(loopback, port) + "/readyz")
	if err != nil {
		return errors.New("server unreachable")
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusNoContent {
		return fmt.Errorf("not ready (HTTP %d)", resp.StatusCode)
	}
	return nil
}
