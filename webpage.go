package main

import (
	"embed"
	"fmt"
	"io/fs"
	"net/http"
	"slices"
	"strings"

	"github.com/pocketbase/pocketbase/core"
)

// The web page: the console's own screens, built for the browser by Flutter
// and embedded here, for a server with no desktop console beside it — a pod in
// Kubernetes, a box in a cupboard. It asks for the operator token as a
// password and talks only to the operator routes in pairpage.go.
//
// The files themselves are not behind the token: they hold nothing until the
// password is typed. They are still off when no token is set, like every
// operator route, and over plain HTTP, where the password would cross the LAN
// in clear.
//
// webui/ holds only placeholder.html in the repository. The build copies the
// Flutter bundle beside it before go build; a binary built without that
// serves the placeholder at / instead.

//go:embed webui
var webEmbed embed.FS

// A variable so the tests can serve a bundle of their own. fs.Sub fails only
// for a malformed directory name, which "webui" is not.
var webFS, _ = fs.Sub(webEmbed, "webui")

// Everything comes from this server. Flutter compiles WebAssembly and inlines
// styles, hence 'wasm-unsafe-eval' and 'unsafe-inline'; the engine builds
// fonts and images in memory, hence data: and blob:. The built index.html
// carries <base href="/">, which base-uri 'none' would refuse with a
// violation in the browser's console on every load, hence 'self'.
const webCSP = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; connect-src 'self'; worker-src 'self' blob:; frame-ancestors 'none'; base-uri 'self'; form-action 'none'"

// The top-level names the server's own routes use. A bundle file under one of
// them would either shadow an API route or be shadowed by it, so a bundle that
// has one is refused at start rather than half served.
var reservedTopLevel = []string{
	"append", "append-batch", "from", "blob", "blob-batch", "subscribe", "wipe", "enroll",
	"accounts", "recovery", "join", "events", "devices", "revoke", "rename",
	"operator", "pair", "instance", "metrics", "overview", "api", "_",
}

func webIndex(fsys fs.FS) string {
	if _, err := fs.Stat(fsys, "index.html"); err == nil {
		return "index.html"
	}
	return "placeholder.html"
}

// One route per top-level entry of the bundle rather than a catch-all at /,
// which would answer every path nothing else claims and turn a typo in an API
// path into a page.
func webRoutes(fsys fs.FS) ([]string, error) {
	entries, err := fs.ReadDir(fsys, ".")
	if err != nil {
		return nil, err
	}
	var routes []string
	for _, entry := range entries {
		name := entry.Name()
		if name == "placeholder.html" {
			continue
		}
		if slices.Contains(reservedTopLevel, name) {
			return nil, fmt.Errorf("the web page's %q would take a server route", name)
		}
		if entry.IsDir() {
			routes = append(routes, "/"+name+"/{path...}")
		} else {
			routes = append(routes, "/"+name)
		}
	}
	return routes, nil
}

func registerWebRoutes(e *core.ServeEvent) error {
	routes, err := webRoutes(webFS)
	if err != nil {
		return err
	}
	e.Router.GET("/{$}", handleWebPage)
	for _, route := range routes {
		e.Router.GET(route, handleWebPage)
	}
	return nil
}

func webPageOff(e *core.RequestEvent) bool {
	return operatorToken() == "" || plainHTTP(e)
}

func handleWebPage(e *core.RequestEvent) error {
	if webPageOff(e) {
		return e.NotFoundError("", nil)
	}
	name := strings.TrimPrefix(e.Request.URL.Path, "/")
	if name == "" {
		name = webIndex(webFS)
	}
	// A directory would be listed rather than refused.
	if info, err := fs.Stat(webFS, name); err != nil || info.IsDir() {
		return e.NotFoundError("", nil)
	}
	noStore(e)
	e.Response.Header().Set("Content-Security-Policy", webCSP)
	http.ServeFileFS(e.Response, e.Request, webFS, name)
	return nil
}

// The pairing page's old address, kept so that bookmarks made before the page
// moved to / still arrive there.
func handlePairRedirect(e *core.RequestEvent) error {
	if webPageOff(e) {
		return e.NotFoundError("", nil)
	}
	return e.Redirect(http.StatusFound, "/")
}
