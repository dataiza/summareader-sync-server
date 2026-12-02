package main

import (
	"bytes"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/pocketbase/pocketbase/core"
)

// Card 1216: uploads and batches leave a row in PocketBase's request log only
// when they are refused or fail; every other route logs as before.

// lockedBuffer is a log destination the test can read while the logger, which
// writes from its own goroutine, is still writing.
type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// loggedApp is the test app with its logger swapped for one the test can
// read. The request log is otherwise written to the database in batches from
// a goroutine, which a test can neither wait for nor safely outlive.
type loggedApp struct {
	core.App
	logger *slog.Logger
}

func (a loggedApp) Logger() *slog.Logger { return a.logger }

// waitForLine waits for the request log to name want, and gives up after a
// few seconds.
func waitForLine(t *testing.T, log *lockedBuffer, want string) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for !strings.Contains(log.String(), want) {
		if time.Now().After(deadline) {
			t.Fatalf("no log line for %q in:\n%s", want, log.String())
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestBlobsAndBatchesLogOnlyFailures(t *testing.T) {
	base, account := newTestApp(t)
	pairedDevice(t, base, account, "good-token")
	base.Settings().Logs.MaxDays = 1
	log := &lockedBuffer{}
	app := loggedApp{App: base, logger: slog.New(slog.NewTextHandler(log, nil))}
	mux := builtinsMux(t, app)

	successes := []struct{ method, path, body string }{
		{http.MethodPut, "/blob/ok-upload", `{"payload":"x"}`},
		{http.MethodGet, "/blob/ok-upload", ""},
		{http.MethodPost, "/append-batch", `{"payloads":["x"]}`},
		{http.MethodPost, "/blob-batch", `{"blobs":[{"name":"ok-batch","payload":"x"}]}`},
	}
	for _, r := range successes {
		if code := askAs(mux, "good-token", r.method, r.path, r.body).Code; code != http.StatusOK {
			t.Fatalf("%s %s answered %d", r.method, r.path, code)
		}
	}
	// A route without the filter, to show the log is on at all.
	if code := askAs(mux, "good-token", http.MethodGet, "/from/0", "").Code; code != http.StatusOK {
		t.Fatalf("GET /from/0 answered %d", code)
	}

	failures := []struct {
		method, path, token, body string
		code                      int
	}{
		{http.MethodPut, "/blob/refused-upload", "made-up", `{"payload":"x"}`, http.StatusUnauthorized},
		{http.MethodPut, "/blob/empty-upload", "good-token", `{}`, http.StatusBadRequest},
		{http.MethodGet, "/blob/no-such-blob", "good-token", "", http.StatusNotFound},
		{http.MethodPost, "/append-batch?refused", "made-up", `{"payloads":["x"]}`, http.StatusUnauthorized},
		{http.MethodPost, "/blob-batch?refused", "made-up", `{"blobs":[{"name":"a","payload":"x"}]}`, http.StatusUnauthorized},
		{http.MethodPost, "/blob-batch?empty", "good-token", `{"blobs":[]}`, http.StatusBadRequest},
	}
	for _, r := range failures {
		if code := askAs(mux, r.token, r.method, r.path, r.body).Code; code != r.code {
			t.Fatalf("%s %s answered %d, want %d", r.method, r.path, code, r.code)
		}
	}

	waitForLine(t, log, "GET /from/0")
	for _, r := range failures {
		waitForLine(t, log, r.method+" "+r.path)
	}
	// The successes were sent first, so by now their lines would be there.
	for _, r := range successes {
		if line := `msg="` + r.method + " " + r.path + `"`; strings.Contains(log.String(), line) {
			t.Errorf("a successful %s %s was logged:\n%s", r.method, r.path, log.String())
		}
	}
}
