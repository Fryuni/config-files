package main

import (
	"bytes"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
)

func TestMCPCompatibilityProxy(t *testing.T) {
	var upstreamHits atomic.Int32
	var lastMethod, lastPath, lastQuery, lastBody, lastHost, lastForwardedHost string

	upstreamSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upstreamHits.Add(1)
		body, _ := io.ReadAll(r.Body)
		lastMethod = r.Method
		lastPath = r.URL.Path
		lastQuery = r.URL.RawQuery
		lastBody = string(body)
		lastHost = r.Host
		lastForwardedHost = r.Header.Get("X-Forwarded-Host")
		w.Header().Set("Mcp-Session-Id", "sess-123")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"ok":true}`))
	}))
	defer upstreamSrv.Close()

	upstreamURL, err := url.Parse(upstreamSrv.URL)
	if err != nil {
		t.Fatal(err)
	}
	proxySrv := httptest.NewServer(newHandler(upstreamURL))
	defer proxySrv.Close()

	t.Run("GET /mcp returns 405 without hitting upstream", func(t *testing.T) {
		before := upstreamHits.Load()
		resp, err := http.Get(proxySrv.URL + "/mcp")
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusMethodNotAllowed {
			t.Fatalf("status = %d, want 405", resp.StatusCode)
		}
		if allow := resp.Header.Get("Allow"); allow != "POST, DELETE, OPTIONS" {
			t.Fatalf("Allow = %q, want %q", allow, "POST, DELETE, OPTIONS")
		}
		if upstreamHits.Load() != before {
			t.Fatalf("upstream was hit on GET /mcp")
		}
	})

	t.Run("pre-session notifications/roots/list_changed returns 202 without hitting upstream", func(t *testing.T) {
		before := upstreamHits.Load()
		payload := `{"jsonrpc":"2.0","method":"notifications/roots/list_changed","params":{}}`
		resp, err := http.Post(proxySrv.URL+"/mcp", "application/json", strings.NewReader(payload))
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusAccepted {
			t.Fatalf("status = %d, want 202", resp.StatusCode)
		}
		if upstreamHits.Load() != before {
			t.Fatalf("upstream was hit on pre-session roots notification")
		}
	})

	t.Run("notifications/roots/list_changed WITH Mcp-Session-Id is forwarded", func(t *testing.T) {
		before := upstreamHits.Load()
		payload := `{"jsonrpc":"2.0","method":"notifications/roots/list_changed","params":{}}`
		req, err := http.NewRequest(http.MethodPost, proxySrv.URL+"/mcp", strings.NewReader(payload))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Mcp-Session-Id", "sess-123")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("status = %d, want 200", resp.StatusCode)
		}
		if upstreamHits.Load() != before+1 {
			t.Fatalf("expected upstream hit")
		}
		if lastBody != payload {
			t.Fatalf("forwarded body = %q, want %q", lastBody, payload)
		}
	})

	t.Run("POST /mcp initialize is forwarded untouched", func(t *testing.T) {
		before := upstreamHits.Load()
		payload := `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`
		req, err := http.NewRequest(http.MethodPost, proxySrv.URL+"/mcp?foo=bar", strings.NewReader(payload))
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Forwarded-Host", "executor.loem.lferraz.dev")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("status = %d, want 200", resp.StatusCode)
		}
		if upstreamHits.Load() != before+1 {
			t.Fatalf("expected upstream hit")
		}
		if lastMethod != http.MethodPost || lastPath != "/mcp" || lastQuery != "foo=bar" {
			t.Fatalf("unexpected forwarded request: %s %s?%s", lastMethod, lastPath, lastQuery)
		}
		if lastBody != payload {
			t.Fatalf("forwarded body = %q, want %q", lastBody, payload)
		}
		if lastHost != upstreamURL.Host {
			t.Fatalf("Host = %q, want %q", lastHost, upstreamURL.Host)
		}
		if lastForwardedHost != "executor.loem.lferraz.dev" {
			t.Fatalf("X-Forwarded-Host = %q, want executor.loem.lferraz.dev", lastForwardedHost)
		}
	})

	t.Run("large POST /mcp body (>64KiB) is forwarded without truncation", func(t *testing.T) {
		before := upstreamHits.Load()
		big := `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"data":"` + strings.Repeat("a", maxPeekBytes+4096) + `"}}`
		resp, err := http.Post(proxySrv.URL+"/mcp", "application/json", bytes.NewBufferString(big))
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("status = %d, want 200", resp.StatusCode)
		}
		if upstreamHits.Load() != before+1 {
			t.Fatalf("expected upstream hit")
		}
		if len(lastBody) != len(big) {
			t.Fatalf("forwarded len = %d, want %d", len(lastBody), len(big))
		}
	})

	t.Run("non-MCP GET requests pass through untouched", func(t *testing.T) {
		before := upstreamHits.Load()
		resp, err := http.Get(proxySrv.URL + "/api/health?check=1")
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("status = %d, want 200", resp.StatusCode)
		}
		if upstreamHits.Load() != before+1 || lastPath != "/api/health" || lastQuery != "check=1" {
			t.Fatalf("expected /api/health?check=1 passthrough")
		}
	})

	t.Run("request with id and notifications/roots/list_changed is forwarded", func(t *testing.T) {
		before := upstreamHits.Load()
		payload := `{"jsonrpc":"2.0","id":9,"method":"notifications/roots/list_changed"}`
		resp, err := http.Post(proxySrv.URL+"/mcp", "application/json", strings.NewReader(payload))
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK || upstreamHits.Load() != before+1 {
			t.Fatalf("expected request with id to be forwarded")
		}
	})
}
