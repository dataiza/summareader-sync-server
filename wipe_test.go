package main

import (
	"encoding/json"
	"github.com/pocketbase/pocketbase/core"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// waitForOperatorWipe follows the page's wipe to its end, as the page does.
// Every test that starts one waits here, or the wipe outlives its app.
func waitForOperatorWipe(t *testing.T, app core.App) wipeProgress {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for {
		progress := operatorWipeProgress(t, app)
		if !progress.Running {
			return progress
		}
		if time.Now().After(deadline) {
			t.Fatalf("the wipe never ended: %+v", progress)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func operatorWipeProgress(t *testing.T, app core.App) wipeProgress {
	t.Helper()
	recorder, err := callPairing(t, app, handleOperatorWipeProgress, http.MethodGet, "h", "op", "")
	if err != nil || recorder.Code != http.StatusOK {
		t.Fatalf("progress: %v %d", err, recorder.Code)
	}
	var progress wipeProgress
	if err := json.Unmarshal(recorder.Body.Bytes(), &progress); err != nil {
		t.Fatal(err)
	}
	return progress
}

func smallBatches(t *testing.T, n int) {
	t.Helper()
	wipeBatch = n
	t.Cleanup(func() { wipeBatch = 5000 })
}

// Parks the wipe after its first batch until the returned function is called.
func pauseAfterFirstBatch(t *testing.T) (paused chan struct{}, release func()) {
	t.Helper()
	paused = make(chan struct{})
	gate := make(chan struct{})
	first := true
	afterWipeBatch = func() {
		if first {
			first = false
			close(paused)
			<-gate
		}
	}
	released := false
	release = func() {
		if !released {
			released = true
			close(gate)
		}
	}
	t.Cleanup(func() { release(); afterWipeBatch = func() {} })
	return paused, release
}

// Many small batches end where the single statement did: nothing left, the
// counter back at the start, a receipt.
func TestABatchedWipeEndsWhereTheSingleOneDid(t *testing.T) {
	app, account := newTestApp(t)
	smallBatches(t, 2)
	for i := 0; i < 7; i++ {
		if _, err := appendEntry(app, account, "d", "x"); err != nil {
			t.Fatal(err)
		}
	}
	for _, name := range []string{"a", "b", "c"} {
		if err := putBlob(app, account, name, "x"); err != nil {
			t.Fatal(err)
		}
	}
	batches := 0
	result, err := wipeAccount(app, account, "Desktop", false, func(entries, blobs int) {
		if entries+blobs > 0 {
			batches++
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	if result.EntriesRemoved != 7 || result.BlobsRemoved != 3 || !result.Verified {
		t.Fatalf("result %+v", result)
	}
	if batches != 6 {
		t.Fatalf("%d batches, want 4 of entries and 2 of blobs", batches)
	}
	if receipt, _ := receiptFor(app, account); receipt == nil || receipt["deleted_by"] != "Desktop" {
		t.Fatalf("receipt %v", receipt)
	}
	if seq, err := appendEntry(app, account, "d", "after"); err != nil || seq != 1 {
		t.Fatalf("first seq after the wipe = %d, %v", seq, err)
	}
}

// Halfway through, the page sees the halfway figures; a second press starts
// nothing; uploads are told to come back; and the end says done.
func TestTheOperatorWipeRunsInTheBackground(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	smallBatches(t, 2)
	first, err := createAccount(app, "My library", "Phone")
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 5; i++ {
		if _, err := appendEntry(app, first.AccountID, first.DeviceID, "x"); err != nil {
			t.Fatal(err)
		}
	}
	for _, name := range []string{"a", "b"} {
		if err := putBlob(app, first.AccountID, name, "x"); err != nil {
			t.Fatal(err)
		}
	}
	mux := builtinsMux(t, app)
	paused, release := pauseAfterFirstBatch(t)

	recorder, err := callPairing(t, app, handleOperatorWipe, http.MethodPost, "h", "op", `{"confirm":"delete"}`)
	if err != nil || recorder.Code != http.StatusAccepted {
		t.Fatalf("wipe: %v %d %s", err, recorder.Code, recorder.Body.String())
	}
	<-paused

	halfway := operatorWipeProgress(t, app)
	if !halfway.Running || halfway.Done || halfway.EntriesTotal != 5 || halfway.BlobsTotal != 2 || halfway.EntriesRemoved != 2 {
		t.Fatalf("halfway: %+v", halfway)
	}

	again, _ := callPairing(t, app, handleOperatorWipe, http.MethodPost, "h", "op", `{"confirm":"delete"}`)
	if again.Code != http.StatusConflict {
		t.Fatalf("a second press answered %d", again.Code)
	}
	// A device emptying the same library meanwhile is told to wait too.
	if res := askAs(mux, first.Token, http.MethodPost, "/wipe", `{}`); res.Code != http.StatusServiceUnavailable {
		t.Fatalf("a device wipe during the page's answered %d", res.Code)
	}

	for _, call := range []struct{ method, path, body string }{
		{http.MethodPost, "/append", `{"payload":"x"}`},
		{http.MethodPost, "/append-batch", `{"payloads":["x"]}`},
		{http.MethodPut, "/blob/c", `{"payload":"x"}`},
	} {
		if res := askAs(mux, first.Token, call.method, call.path, call.body); res.Code != http.StatusServiceUnavailable {
			t.Fatalf("%s during a wipe answered %d: %s", call.path, res.Code, res.Body.String())
		}
	}

	release()
	end := waitForOperatorWipe(t, app)
	if !end.Done || end.Error != "" || end.EntriesRemoved != 5 || end.BlobsRemoved != 2 {
		t.Fatalf("end: %+v", end)
	}
	if res := askAs(mux, first.Token, http.MethodPost, "/append", `{"payload":"x"}`); res.Code != http.StatusUnauthorized {
		t.Fatalf("an append after the wipe answered %d", res.Code)
	}
}

func TestOperatorWipeProgressWantsTokenAndTLS(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	if _, err := callPairing(t, app, handleOperatorWipeProgress, http.MethodGet, "h", "wrong", ""); apiStatus(err) != http.StatusUnauthorized {
		t.Fatalf("a wrong token was let through: %v", err)
	}
	recorder, err := callPairing(t, app, handleOperatorWipeProgress, http.MethodGet, "h", "op", "")
	if err != nil || recorder.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("the progress may be cached: %v", err)
	}
	event := &core.RequestEvent{App: app}
	event.Request = httptest.NewRequest(http.MethodGet, "/operator/wipe", nil)
	event.Request.Header.Set("Authorization", "Bearer op")
	event.Response = httptest.NewRecorder()
	if apiStatus(handleOperatorWipeProgress(event)) != http.StatusNotFound {
		t.Fatal("plain HTTP was served")
	}
}

// After a wipe the file gives its space back. SQLite keeps deleted pages for
// reuse, so without compacting, data.db stayed the size it had full.
func TestAWipeGivesTheSpaceBack(t *testing.T) {
	app, account := newTestApp(t)
	body := strings.Repeat("ciphertext ", 2000) // ~22 KB an entry
	for i := 0; i < 300; i++ {
		if _, err := appendEntry(app, account, "d", body); err != nil {
			t.Fatal(err)
		}
	}
	size := func() int64 {
		if _, err := app.DB().NewQuery("PRAGMA wal_checkpoint(TRUNCATE)").Execute(); err != nil {
			t.Fatal(err)
		}
		info, err := os.Stat(filepath.Join(app.DataDir(), "data.db"))
		if err != nil {
			t.Fatal(err)
		}
		return info.Size()
	}
	full := size()
	if _, err := wipeAccount(app, account, "Desktop", false, nil); err != nil {
		t.Fatal(err)
	}
	compactAfterWipe(app)
	if after := size(); after > full/4 {
		t.Fatalf("data.db is %d bytes after the wipe, %d before: the space was not given back", after, full)
	}
}

// The page's wipe leaves the server as if new: no account, device, event,
// server code or picture file, so the next library comes from a new code.
func TestOperatorWipeLeavesAServerThatProvisionsAgain(t *testing.T) {
	freshFailures(t)
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	before := issueInvite(t, app).Code
	first, err := createAccount(app, "My library", "Phone")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := appendEntry(app, first.AccountID, first.DeviceID, "x"); err != nil {
		t.Fatal(err)
	}
	if err := putBlob(app, first.AccountID, "a", "x"); err != nil {
		t.Fatal(err)
	}
	if res := callCreateAccount(t, app, ""); res.Code == http.StatusOK {
		t.Fatal("a second account was created without a token")
	}
	if recorder, err := callPairing(t, app, handleOperatorWipe, http.MethodPost, "h", "op", `{"confirm":"delete"}`); err != nil || recorder.Code != http.StatusAccepted {
		t.Fatalf("wipe: %v %d", err, recorder.Code)
	}
	if end := waitForOperatorWipe(t, app); end.Error != "" {
		t.Fatalf("ended as %+v", end)
	}
	for _, coll := range []string{collAccounts, collDevices, collEvents, collEntries, collBlobs, collInvites} {
		if n, _ := app.CountRecords(coll); n != 0 {
			t.Fatalf("%s still holds %d rows", coll, n)
		}
	}
	if blobAccountDirExists(app, first.AccountID) {
		t.Fatal("the picture directory remains")
	}
	if instanceId(app) == "" {
		t.Fatal("the instance id went")
	}
	if res := callCreateAccount(t, app, ""); res.Code != http.StatusForbidden {
		t.Fatalf("no code after the wipe answered %d, want 403", res.Code)
	}
	if res := spend(t, app, fromLAN, `{"invite":"`+before+`"}`); res.Code != http.StatusForbidden {
		t.Fatalf("a code from before the wipe answered %d, want 403", res.Code)
	}
	if res := spend(t, app, fromLAN, `{"invite":"`+issueInvite(t, app).Code+`"}`); res.Code != http.StatusOK {
		t.Fatalf("provisioning after the wipe answered %d: %s", res.Code, res.Body.String())
	}
}

// A device paired before the wipe is a stranger afterwards.
func TestADeviceTokenFromBeforeTheOperatorWipeIsRefused(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	first, err := createAccount(app, "My library", "Phone")
	if err != nil {
		t.Fatal(err)
	}
	mux := builtinsMux(t, app)
	if recorder, err := callPairing(t, app, handleOperatorWipe, http.MethodPost, "h", "op", `{"confirm":"delete"}`); err != nil || recorder.Code != http.StatusAccepted {
		t.Fatalf("wipe: %v %d", err, recorder.Code)
	}
	waitForOperatorWipe(t, app)
	if res := askAs(mux, first.Token, http.MethodPost, "/append", `{"payload":"x"}`); res.Code != http.StatusUnauthorized {
		t.Fatalf("the old token answered %d", res.Code)
	}
}

// An account made while the wipe runs is refused, and a second delete empties
// every table whatever is left in it.
func TestNoAccountIsMadeDuringTheOperatorWipe(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	smallBatches(t, 2)
	first, err := createAccount(app, "My library", "Phone")
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 5; i++ {
		if _, err := appendEntry(app, first.AccountID, first.DeviceID, "x"); err != nil {
			t.Fatal(err)
		}
	}
	paused, release := pauseAfterFirstBatch(t)
	if recorder, err := callPairing(t, app, handleOperatorWipe, http.MethodPost, "h", "op", `{"confirm":"delete"}`); err != nil || recorder.Code != http.StatusAccepted {
		t.Fatalf("wipe: %v %d", err, recorder.Code)
	}
	<-paused
	if res := callCreateAccount(t, app, first.Token); res.Code != http.StatusServiceUnavailable {
		t.Fatalf("an account during the wipe answered %d", res.Code)
	}
	release()
	waitForOperatorWipe(t, app)

	// A leftover row, as a race would have left it.
	ghost := core.NewRecord(mustCollection(t, app, collEntries))
	ghost.Set("account", "ghost")
	ghost.Set("seq", 1)
	ghost.Set("payload", "x")
	if err := app.Save(ghost); err != nil {
		t.Fatal(err)
	}
	if recorder, err := callPairing(t, app, handleOperatorWipe, http.MethodPost, "h", "op", `{"confirm":"delete"}`); err != nil || recorder.Code != http.StatusAccepted {
		t.Fatalf("second wipe: %v %d", err, recorder.Code)
	}
	waitForOperatorWipe(t, app)
	for _, coll := range []string{collAccounts, collDevices, collEvents, collEntries, collBlobs} {
		if n, _ := app.CountRecords(coll); n != 0 {
			t.Fatalf("%s still holds %d rows", coll, n)
		}
	}
}

func mustCollection(t *testing.T, app core.App, name string) *core.Collection {
	t.Helper()
	c, err := app.FindCollectionByNameOrId(name)
	if err != nil {
		t.Fatal(err)
	}
	return c
}
