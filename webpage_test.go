package main

import (
	"crypto/tls"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
	"testing/fstest"

	"github.com/pocketbase/pocketbase/core"
)

// callWeb asks the routes registerRoutes sets up, so what is tested is the
// routing as served as well as the handlers behind it.
func callWeb(t *testing.T, app core.App, path string, overTLS bool) *httptest.ResponseRecorder {
	t.Helper()
	request := httptest.NewRequest(http.MethodGet, path, nil)
	request.RemoteAddr = fromLAN
	if overTLS {
		request.TLS = &tls.ConnectionState{}
	}
	recorder := httptest.NewRecorder()
	builtinsMux(t, app).ServeHTTP(recorder, request)
	return recorder
}

// A stand-in bundle, so the tests do not depend on whether the real one was
// built into this checkout.
func withWebFS(t *testing.T, fsys fstest.MapFS) {
	t.Helper()
	saved := webFS
	webFS = fsys
	t.Cleanup(func() { webFS = saved })
}

func testBundle() fstest.MapFS {
	return fstest.MapFS{
		"index.html":       {Data: []byte("<html>the page</html>")},
		"main.dart.js":     {Data: []byte("main()")},
		"placeholder.html": {Data: []byte("<html>no page</html>")},
	}
}

func TestWebPageIsOffWithoutAToken(t *testing.T) {
	app := emptyTestApp(t)
	withWebFS(t, testBundle())
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "")
	for _, path := range []string{"/", "/pair", "/main.dart.js"} {
		if r := callWeb(t, app, path, true); r.Code != http.StatusNotFound {
			t.Fatalf("%s answered %d, want 404", path, r.Code)
		}
	}
}

func TestWebPageIsOffOverPlainHTTP(t *testing.T) {
	app := emptyTestApp(t)
	withWebFS(t, testBundle())
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	for _, path := range []string{"/", "/pair"} {
		if r := callWeb(t, app, path, false); r.Code != http.StatusNotFound {
			t.Fatalf("%s answered %d over plain HTTP, want 404", path, r.Code)
		}
	}
}

func TestWebPageIsServedWithAToken(t *testing.T) {
	app := emptyTestApp(t)
	withWebFS(t, testBundle())
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	r := callWeb(t, app, "/", true)
	if r.Code != http.StatusOK || !strings.Contains(r.Body.String(), "<html") {
		t.Fatalf("page not served: %d %s", r.Code, r.Body)
	}
	if r.Header().Get("Cache-Control") != "no-store" {
		t.Fatal("the page may be cached")
	}
	if got := r.Header().Get("Content-Security-Policy"); got != webCSP {
		t.Fatalf("CSP = %q", got)
	}
	for _, want := range []string{"frame-ancestors 'none'", "connect-src 'self'"} {
		if !strings.Contains(webCSP, want) {
			t.Fatalf("the CSP lacks %q", want)
		}
	}
	if strings.Contains(webCSP, "http") {
		t.Fatal("the CSP names a host")
	}
}

func TestPairRedirectsToTheRoot(t *testing.T) {
	app := emptyTestApp(t)
	withWebFS(t, testBundle())
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	r := callWeb(t, app, "/pair", true)
	if r.Code != http.StatusFound || r.Header().Get("Location") != "/" {
		t.Fatalf("/pair answered %d to %q", r.Code, r.Header().Get("Location"))
	}
}

func TestThePlaceholderStandsInForAMissingBuild(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	bundle := fstest.MapFS{"placeholder.html": {Data: []byte("<html>no page</html>")}}
	withWebFS(t, bundle)
	if r := callWeb(t, app, "/", true); !strings.Contains(r.Body.String(), "no page") {
		t.Fatalf("the placeholder was not served: %d %s", r.Code, r.Body)
	}
	if r := callWeb(t, app, "/main.dart.js", true); r.Code != http.StatusNotFound {
		t.Fatalf("a missing bundle file answered %d, want 404", r.Code)
	}
	bundle["index.html"] = &fstest.MapFile{Data: []byte("<html>the page</html>")}
	if r := callWeb(t, app, "/", true); !strings.Contains(r.Body.String(), "the page") {
		t.Fatalf("the built page was not served: %d %s", r.Code, r.Body)
	}
}

func TestWebRoutesFollowTheBundle(t *testing.T) {
	bundle := testBundle()
	bundle["assets/a"] = &fstest.MapFile{Data: []byte("a")}
	routes, err := webRoutes(bundle)
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"/assets/{path...}", "/index.html", "/main.dart.js"}
	if !reflect.DeepEqual(routes, want) {
		t.Fatalf("routes = %v, want %v", routes, want)
	}
	_, err = webRoutes(fstest.MapFS{"operator/x": {Data: []byte("x")}})
	if err == nil || !strings.Contains(err.Error(), "operator") {
		t.Fatalf("a bundle claiming /operator was accepted: %v", err)
	}
}

func TestTheEmbeddedBundleClaimsNoAPIRoute(t *testing.T) {
	if _, err := webRoutes(webFS); err != nil {
		t.Fatal(err)
	}
}

func TestOperatorDevicesCarriesTheCounts(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	recorder, err := callPairing(t, app, handleOperatorDevices, http.MethodGet, "h", "op", "")
	if err != nil || recorder.Code != http.StatusOK {
		t.Fatalf("list: %v %d", err, recorder.Code)
	}
	var answer map[string]json.RawMessage
	if err := json.Unmarshal(recorder.Body.Bytes(), &answer); err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"devices", "entries", "accounts", "bytes", "computed_at"} {
		if _, ok := answer[key]; !ok {
			t.Fatalf("no %q in %s", key, recorder.Body)
		}
	}
}
