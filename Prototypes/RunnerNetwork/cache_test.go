package main

import (
	"bytes"
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestArchiveRouting(t *testing.T) {
	bin := os.Getenv("YIELDD_TEST_CACHE")
	if bin == "" {
		t.Skip("set YIELDD_TEST_CACHE to the packaged archive helper")
	}
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	noErr(t, err)
	b64 := base64.RawURLEncoding.EncodeToString
	issuer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"keys": []any{map[string]string{
			"kid": "fixture", "kty": "RSA", "alg": "RS256", "use": "sig", "n": b64(key.N.Bytes()), "e": "AQAB",
		}}})
	}))
	defer issuer.Close()
	origin := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != resultsHost || r.URL.Path != artifactRPC+"CreateArtifact" {
			t.Errorf("unexpected GitHub forwarding: %s", r.URL.Path)
		}
		io.WriteString(w, "fixture artifact")
	}))
	defer origin.Close()
	results := fixtureResultsTransport(t, origin)
	token := func(repo, ref string, perm int) string {
		grants, err := json.Marshal([]map[string]any{{"Scope": ref, "Permission": perm}})
		noErr(t, err)
		claims := map[string]any{"iss": issuer.URL, "exp": time.Now().Add(time.Hour).Unix(), "repository_id": repo}
		if perm != 0 {
			claims["ac"] = string(grants)
		}
		payload, err := json.Marshal(claims)
		noErr(t, err)
		input := b64([]byte(`{"alg":"RS256","kid":"fixture"}`)) + "." + b64(payload)
		hash := sha256.Sum256([]byte(input))
		sig, err := rsa.SignPKCS1v15(rand.Reader, key, crypto.SHA256, hash[:])
		noErr(t, err)
		return input + "." + b64(sig)
	}
	dir := socketTestDirectory(t)
	socket := filepath.Join(dir, "cache.sock")
	p := exec.CommandContext(t.Context(), bin)
	p.Dir, p.Stderr = dir, os.Stderr
	p.Env = []string{"API_BASE_URL=http://" + cacheAddress, "YIELDD_CACHE_SOCKET=" + socket,
		"ACTIONS_TOKEN_ISSUER=" + issuer.URL, "ACTIONS_TOKEN_JWKS_URL=" + issuer.URL + "/jwks",
		`YIELDD_CACHE_POLICY={"trustedGroups":[[{"repositoryID":"123","ref":"refs/heads/main"},{"repositoryID":"456","ref":"refs/heads/master"}]]}`}
	owner, err := p.StdinPipe()
	noErr(t, err)
	noErr(t, p.Start())
	done := make(chan error, 1)
	go func() { done <- p.Wait() }()
	t.Cleanup(func() {
		owner.Close()
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			p.Process.Kill()
			<-done
			t.Error("cache helper outlived its owner")
		}
	})
	for deadline := time.Now().Add(10 * time.Second); ; {
		if _, err := os.Stat(socket); err == nil {
			break
		}
		req(t, !time.Now().After(deadline), "archive socket did not appear")
		time.Sleep(10 * time.Millisecond)
	}
	request := func(c http.Handler, method, route, bearer, body string, status int) []byte {
		t.Helper()
		r := httptest.NewRequestWithContext(context.Background(), method, route, bytes.NewBufferString(body))
		r.Header.Set("Content-Type", "application/json")
		if bearer != "" {
			r.Header.Set("Authorization", "Bearer "+bearer)
		}
		rec := httptest.NewRecorder()
		c.ServeHTTP(rec, r)
		req(t, rec.Code == status, method, r.URL.Path, rec.Code, status, rec.Body.String())
		req(t, rec.Header().Get("X-Yieldd-Transfer") == "", "private header reached guest")
		return rec.Body.Bytes()
	}
	newGuest := func(bearer string) *relayCache {
		c := newRelayCache(socket, results)
		t.Cleanup(c.transport.CloseIdleConnections)
		request(c, "POST", "/yieldd/bind", bearer, "", 204)
		return c
	}
	urlField := func(body []byte, key string) *url.URL {
		t.Helper()
		var obj map[string]any
		noErr(t, json.Unmarshal(body, &obj))
		s, _ := obj[key].(string)
		u, err := url.Parse(s)
		req(t, err == nil && u.Host == cacheAddress, "missing", key, string(body))
		return u
	}
	rpc := func(c *relayCache, name, bearer string, status int) []byte {
		return request(c, "POST", cacheRPC+name, bearer, `{"key":"subprocess-cache-test","version":"v1"}`, status)
	}
	primary, reader := token("123", "refs/heads/main", 3), token("456", "refs/heads/master", 1)
	writer := newGuest(primary)
	request(writer, "POST", "/yieldd/bind", reader, "", 409)
	unbound := newRelayCache(socket, results)
	t.Cleanup(unbound.transport.CloseIdleConnections)
	request(unbound, "POST", "/yieldd/bind", "", "", 401)
	noAccess := newGuest("invalid")
	rpc(noAccess, "GetCacheEntryDownloadURL", "invalid", 401)
	rpc(noAccess, "CreateCacheEntry", "invalid", 401)
	artifactOnly := token("123", "refs/heads/main", 0)
	artifactGuest := newGuest(artifactOnly)
	offline := newRelayCache(filepath.Join(dir, "missing-archive.sock"), results)
	t.Cleanup(offline.transport.CloseIdleConnections)
	request(offline, "POST", "/yieldd/bind", artifactOnly, "", 204)
	request(offline, "POST", cacheRPC+"CreateCacheEntry", artifactOnly, "{}", 502)
	req(t, string(request(offline, "POST", artifactRPC+"CreateArtifact", artifactOnly, "{}", 200)) == "fixture artifact", "artifact-only job failed")
	rpc(artifactGuest, "CreateCacheEntry", artifactOnly, 401)
	request(writer, "POST", "/yieldd/verify", primary, "", 404)
	request(writer, "GET", "/management-api/cache-entries", primary, "", 404)
	rpc(writer, "CreateCacheEntry", reader, 401)
	up := urlField(rpc(writer, "CreateCacheEntry", primary, 200), "signed_upload_url")
	request(writer, "PUT", up.RequestURI(), "", "local bytes", 201)
	request(writer, "POST", cacheRPC+"FinalizeCacheEntryUpload", primary, `{"key":"subprocess-cache-test","version":"v1","size_bytes":"11"}`, 200)
	otherWriter := token("456", "refs/heads/master", 3)
	rpc(newGuest(otherWriter), "CreateCacheEntry", otherWriter, 409)
	shared := newGuest(reader)
	down := urlField(rpc(shared, "GetCacheEntryDownloadURL", reader, 200), "signed_download_url")
	req(t, string(request(shared, "GET", down.RequestURI(), "", "", 200)) == "local bytes", "unexpected bytes")
	rpc(shared, "CreateCacheEntry", reader, 403)
	request(shared, "PUT", up.RequestURI(), "", "cannot replace", 403)
	retired := newGuest(token("123", "refs/pull/1/merge", 3))
	request(retired, "GET", down.RequestURI(), "", "", 403)
	request(retired, "POST", cacheRPC+"GetCacheEntryDownloadURL", primary, "{}", 401)
	unknown := token("999", "refs/heads/main", 3)
	req(t, !strings.Contains(string(rpc(newGuest(unknown), "GetCacheEntryDownloadURL", unknown, 200)), "http"), "untrusted repo saw bytes")
	req(t, string(request(writer, "POST", artifactRPC+"CreateArtifact", primary, "{}", 200)) == "fixture artifact", "artifact forwarding failed")
}

func fixtureResultsTransport(t *testing.T, origin *httptest.Server) *http.Transport {
	t.Helper()
	results := origin.Client().Transport.(*http.Transport).Clone()
	results.TLSClientConfig.ServerName = "example.com"
	results.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		if addr != resultsHost+":443" {
			t.Errorf("unexpected artifact destination %q", addr)
		}
		return (&net.Dialer{}).DialContext(ctx, network, origin.Listener.Addr().String())
	}
	t.Cleanup(results.CloseIdleConnections)
	return results
}

func TestArtifactMetadataAndResultsTransportPolicy(t *testing.T) {
	var calls atomic.Int32
	origin := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.Host != resultsHost || r.Header.Get("Authorization") != "Bearer bound-job" || r.Header.Get("X-Yieldd-Transfer") != "" {
			t.Error("unexpected origin or headers")
		}
		if r.URL.Path == artifactRPC+"ListArtifacts" {
			http.Redirect(w, r, "http://127.0.0.1/private", http.StatusTemporaryRedirect)
			return
		}
		io.WriteString(w, "artifact metadata")
	}))
	defer origin.Close()
	c := newRelayCache(filepath.Join(t.TempDir(), "absent.sock"), fixtureResultsTransport(t, origin))
	t.Cleanup(c.transport.CloseIdleConnections)
	for _, tc := range []struct {
		route, token string
		want         int
	}{
		{artifactRPC + "CreateArtifact", "bound-job", 401},
		{"/yieldd/bind", "bound-job", 204},
		{artifactRPC + "CreateArtifact", "other", 401},
		{artifactRPC + "UnknownMethod", "bound-job", 404},
		{artifactRPC + "ListArtifacts?destination=local", "bound-job", 404},
		{cacheRPC + "UnknownMethod", "bound-job", 404},
		{artifactRPC + "ListArtifacts", "bound-job", 502},
		{artifactRPC + "FinalizeArtifact", "bound-job", 200},
	} {
		r := httptest.NewRequest("POST", tc.route, strings.NewReader("{}"))
		r.Host = "guest.invalid"
		r.Header.Set("Authorization", "Bearer "+tc.token)
		r.Header.Set("X-Yieldd-Transfer", "private")
		w := httptest.NewRecorder()
		c.ServeHTTP(w, r)
		req(t, w.Code == tc.want && w.Header().Get("Location") == "", tc.route, w.Code, tc.want)
	}
	req(t, calls.Load() == 2, "origin calls:", calls.Load())

	counts := new(denialCounters)
	dialCtx := outboundDialContext(counts)
	tr := githubResultsTransport(dialCtx, newRelayDNS(t.Context(), dialCtx, counts))
	req(t, tr.Proxy == nil && (tr.TLSClientConfig == nil || !tr.TLSClientConfig.InsecureSkipVerify), "unsafe transport")
	for _, target := range []string{"127.0.0.1:443", resultsHost + ":80", "github.com:443"} {
		if _, err := tr.DialContext(t.Context(), "tcp", target); !errors.Is(err, errDenied) {
			t.Errorf("expected destination rejection for %s: %v", target, err)
		}
	}
}
