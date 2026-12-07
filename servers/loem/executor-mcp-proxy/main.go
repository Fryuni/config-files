// executor-mcp-proxy is a minimal loopback HTTP compatibility hop between Caddy
// and Executor's Streamable HTTP MCP endpoint.
//
// It works around two protocol incompatibilities between Antigravity (agy,
// using modelcontextprotocol/go-sdk) and executor-selfhost:
//  1. Executor accepts GET /mcp without flushing HTTP response headers until an
//     SSE event is emitted, causing Streamable HTTP clients that open the
//     standalone SSE stream during startup to hang indefinitely. Returning 405
//     Method Not Allowed is standard under MCP Streamable HTTP when no
//     server-initiated SSE stream is offered.
//  2. agy sends notifications/roots/list_changed concurrently with startup
//     before initialize completes (without Mcp-Session-Id). Executor rejects it
//     with HTTP 400, which causes agy to abort the handshake. Returning 202
//     Accepted for that pre-session notification lets initialize and tools/list
//     complete normally.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"io"
	"log"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os/signal"
	"syscall"
	"time"
)

const (
	mcpPath      = "/mcp"
	maxPeekBytes = 64 << 10
)

type readCloser struct {
	io.Reader
	io.Closer
}

// isPreSessionRootsNotification reports whether body is a JSON-RPC notification
// (no "id" member) for notifications/roots/list_changed.
func isPreSessionRootsNotification(body []byte) bool {
	var msg map[string]json.RawMessage
	if err := json.Unmarshal(body, &msg); err != nil {
		return false
	}
	if _, hasID := msg["id"]; hasID {
		return false
	}
	rawMethod, ok := msg["method"]
	if !ok {
		return false
	}
	var method string
	if err := json.Unmarshal(rawMethod, &method); err != nil {
		return false
	}
	return method == "notifications/roots/list_changed"
}

func newHandler(upstream *url.URL) http.Handler {
	proxy := &httputil.ReverseProxy{
		FlushInterval: -1,
		Rewrite: func(r *httputil.ProxyRequest) {
			r.SetURL(upstream)
			// Preserve the original query; ReverseProxy cleans it before Rewrite.
			r.Out.URL.RawQuery = r.In.URL.RawQuery
			// Preserve forwarding headers already sanitized by Caddy.
			for _, h := range []string{"X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Proto"} {
				if values := r.In.Header.Values(h); len(values) > 0 {
					r.Out.Header[h] = values
				}
			}
		},
	}

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == mcpPath {
			if r.Method == http.MethodGet {
				w.Header().Set("Allow", "POST, DELETE, OPTIONS")
				w.WriteHeader(http.StatusMethodNotAllowed)
				return
			}
			if r.Method == http.MethodPost && r.Header.Get("Mcp-Session-Id") == "" && r.Body != nil {
				origBody := r.Body
				peek, err := io.ReadAll(io.LimitReader(origBody, maxPeekBytes+1))
				if err != nil {
					http.Error(w, "failed to read request body", http.StatusBadRequest)
					return
				}
				if len(peek) <= maxPeekBytes && isPreSessionRootsNotification(peek) {
					_ = origBody.Close()
					w.WriteHeader(http.StatusAccepted)
					return
				}
				r.Body = readCloser{
					Reader: io.MultiReader(bytes.NewReader(peek), origBody),
					Closer: origBody,
				}
			}
		}
		proxy.ServeHTTP(w, r)
	})
}

func main() {
	listenAddr := flag.String("listen", "127.0.0.1:4789", "address to listen on")
	upstreamRaw := flag.String("upstream", "http://127.0.0.1:4788", "upstream Executor base URL")
	flag.Parse()

	upstream, err := url.Parse(*upstreamRaw)
	if err != nil || upstream.Scheme == "" || upstream.Host == "" {
		log.Fatalf("invalid upstream URL %q", *upstreamRaw)
	}

	server := &http.Server{
		Addr:              *listenAddr,
		Handler:           newHandler(upstream),
		ReadHeaderTimeout: 30 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = server.Shutdown(shutdownCtx)
	}()

	log.Printf("listening on %s -> %s", *listenAddr, upstream)
	if err := server.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
}
