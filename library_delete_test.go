package main

import (
	"crypto/tls"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/pocketbase/dbx"
	"github.com/pocketbase/pocketbase/core"
)

// deleteLibrary asks for one library's deletion through the routes the server
// registers, over TLS unless told otherwise, from the LAN.
func deleteLibrary(t *testing.T, mux http.Handler, id, confirm string, overTLS bool) *httptest.ResponseRecorder {
	t.Helper()
	request := httptest.NewRequest(http.MethodDelete, "/operator/libraries/"+id,
		strings.NewReader(`{"confirm":"`+confirm+`"}`))
	request.RemoteAddr = fromLAN
	request.Header.Set("Authorization", "Bearer op")
	request.Header.Set("Content-Type", "application/json")
	if overTLS {
		request.TLS = &tls.ConnectionState{}
	}
	recorder := httptest.NewRecorder()
	mux.ServeHTTP(recorder, request)
	return recorder
}

// A library with entries, pictures, a second device and an event, so a
// deletion has something of every kind to take.
func fullLibrary(t *testing.T, app core.App, name string) *Device {
	t.Helper()
	first, err := createAccount(app, name, name+" phone")
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 5; i++ {
		if _, err := appendEntry(app, first.AccountID, first.DeviceID, "x"); err != nil {
			t.Fatal(err)
		}
	}
	for _, blob := range []string{"a", "b"} {
		if err := putBlob(app, first.AccountID, blob, "x"); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := enrollDevice(app, first.AccountID, name+" laptop", ""); err != nil {
		t.Fatal(err)
	}
	if err := recordEvent(app, first.AccountID, "device_added", first.DeviceID, "x", ""); err != nil {
		t.Fatal(err)
	}
	return first
}

func rowsOf(t *testing.T, app core.App, collection, account string) int64 {
	t.Helper()
	field := "account"
	if collection == collAccounts {
		field = "id"
	}
	n, err := app.CountRecords(collection, dbx.HashExp{field: account})
	if err != nil {
		t.Fatal(err)
	}
	return n
}

// Card 1203: exactly one library goes, with its devices, events and picture
// files; another is left as it was; its devices are strangers afterwards.
func TestDeletingOneLibraryLeavesTheOthers(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	gone := fullLibrary(t, app, "Work")
	kept := fullLibrary(t, app, "Home")
	mux := builtinsMux(t, app)

	res := deleteLibrary(t, mux, gone.AccountID, shortIDOf(gone.AccountID), true)
	if res.Code != http.StatusAccepted {
		t.Fatalf("delete answered %d: %s", res.Code, res.Body.String())
	}
	end := waitForOperatorWipe(t, app)
	if !end.Done || end.Error != "" || end.EntriesRemoved != 5 || end.BlobsRemoved != 2 || end.Library != gone.AccountID {
		t.Fatalf("end: %+v", end)
	}
	for _, coll := range []string{collAccounts, collDevices, collEvents, collEntries, collBlobs} {
		if n := rowsOf(t, app, coll, gone.AccountID); n != 0 {
			t.Fatalf("%s still holds %d rows of the deleted library", coll, n)
		}
	}
	if blobAccountDirExists(app, gone.AccountID) {
		t.Fatal("the deleted library's picture files remain")
	}
	want := map[string]int64{collAccounts: 1, collDevices: 2, collEvents: 1, collEntries: 5, collBlobs: 2}
	for coll, n := range want {
		if got := rowsOf(t, app, coll, kept.AccountID); got < n {
			t.Fatalf("%s holds %d rows of the other library, want %d", coll, got, n)
		}
	}
	if !blobAccountDirExists(app, kept.AccountID) {
		t.Fatal("the other library's picture files went")
	}

	if res := askAs(mux, gone.Token, http.MethodPost, "/append", `{"payload":"x"}`); res.Code != http.StatusUnauthorized {
		t.Fatalf("a deleted library's device answered %d, want 401", res.Code)
	}
	if res := askAs(mux, gone.Token, http.MethodGet, "/devices", ""); res.Code != http.StatusUnauthorized {
		t.Fatalf("a deleted library's device listing answered %d, want 401", res.Code)
	}
	if res := askAs(mux, kept.Token, http.MethodPost, "/append", `{"payload":"x"}`); res.Code != http.StatusOK {
		t.Fatalf("the other library's device answered %d", res.Code)
	}
}

// Only one deletion at a time, whichever kind: a second library delete, the
// server-wide wipe, and the other way round. Uploads to the library being
// deleted wait.
func TestOneDeletionAtATime(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	smallBatches(t, 2)
	gone := fullLibrary(t, app, "Work")
	other := fullLibrary(t, app, "Home")
	mux := builtinsMux(t, app)
	paused, release := pauseAfterFirstBatch(t)

	if res := deleteLibrary(t, mux, gone.AccountID, shortIDOf(gone.AccountID), true); res.Code != http.StatusAccepted {
		t.Fatalf("delete answered %d: %s", res.Code, res.Body.String())
	}
	<-paused
	halfway := operatorWipeProgress(t, app)
	if !halfway.Running || halfway.Library != gone.AccountID || halfway.EntriesTotal != 5 {
		t.Fatalf("halfway: %+v", halfway)
	}
	if res := deleteLibrary(t, mux, gone.AccountID, shortIDOf(gone.AccountID), true); res.Code != http.StatusConflict {
		t.Fatalf("the same library again answered %d", res.Code)
	}
	if res := deleteLibrary(t, mux, other.AccountID, shortIDOf(other.AccountID), true); res.Code != http.StatusConflict {
		t.Fatalf("another library meanwhile answered %d", res.Code)
	}
	if res, _ := callPairing(t, app, handleOperatorWipe, http.MethodPost, "h", "op", `{"confirm":"delete"}`); res.Code != http.StatusConflict {
		t.Fatalf("the server-wide wipe meanwhile answered %d", res.Code)
	}
	if res := askAs(mux, gone.Token, http.MethodPost, "/append", `{"payload":"x"}`); res.Code != http.StatusServiceUnavailable {
		t.Fatalf("an upload during the delete answered %d", res.Code)
	}
	release()
	waitForOperatorWipe(t, app)

	// And the other way round.
	paused, release = pauseAfterFirstBatch(t)
	if res, err := callPairing(t, app, handleOperatorWipe, http.MethodPost, "h", "op", `{"confirm":"delete"}`); err != nil || res.Code != http.StatusAccepted {
		t.Fatalf("wipe: %v %d", err, res.Code)
	}
	<-paused
	if res := deleteLibrary(t, mux, other.AccountID, shortIDOf(other.AccountID), true); res.Code != http.StatusConflict {
		t.Fatalf("a library delete during the server-wide wipe answered %d", res.Code)
	}
	release()
	waitForOperatorWipe(t, app)
}

// The short ID must be typed, the operator token given, over TLS; an id the
// server does not hold is not found.
func TestDeletingALibraryWantsItsShortIDTokenAndTLS(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	library := fullLibrary(t, app, "Work")
	mux := builtinsMux(t, app)

	if res := deleteLibrary(t, mux, library.AccountID, "delete", true); res.Code != http.StatusBadRequest {
		t.Fatalf("the wrong word answered %d", res.Code)
	}
	if res := deleteLibrary(t, mux, library.AccountID, shortIDOf(library.AccountID), false); res.Code != http.StatusNotFound {
		t.Fatalf("plain HTTP answered %d", res.Code)
	}
	request := httptest.NewRequest(http.MethodDelete, "/operator/libraries/"+library.AccountID, strings.NewReader(`{}`))
	request.TLS = &tls.ConnectionState{}
	request.Header.Set("Authorization", "Bearer wrong")
	recorder := httptest.NewRecorder()
	mux.ServeHTTP(recorder, request)
	if recorder.Code != http.StatusUnauthorized {
		t.Fatalf("a wrong token answered %d", recorder.Code)
	}
	if res := deleteLibrary(t, mux, "nosuchlibrary00", "nosu·chli", true); res.Code != http.StatusNotFound {
		t.Fatalf("an unknown library answered %d", res.Code)
	}
	if rowsOf(t, app, collAccounts, library.AccountID) != 1 {
		t.Fatal("a refused delete deleted")
	}
	// Typed as the page shows it, or without the dot, in either case.
	upper := strings.ToUpper(library.AccountID[:4] + "-" + library.AccountID[4:8])
	if res := deleteLibrary(t, mux, library.AccountID, upper, true); res.Code != http.StatusAccepted {
		t.Fatalf("the short ID in capitals answered %d: %s", res.Code, res.Body.String())
	}
	waitForOperatorWipe(t, app)
}

// Deleting one library holds that library alone: the others keep enrolling,
// joining, making libraries and renaming meanwhile, and the one being
// deleted is told to wait. Review of card 1203.
func TestDeletingOneLibraryHoldsOnlyThatLibrary(t *testing.T) {
	freshFailures(t)
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	smallBatches(t, 2)
	gone := fullLibrary(t, app, "Work")
	other := fullLibrary(t, app, "Home")
	for _, d := range []*Device{gone, other} {
		if err := setJoinVerifier(app, d.AccountID, verifierFor(d.AccountID+"-proof")); err != nil {
			t.Fatal(err)
		}
	}
	code := issueInvite(t, app).Code
	mux := builtinsMux(t, app)
	paused, release := pauseAfterFirstBatch(t)
	if res := deleteLibrary(t, mux, gone.AccountID, shortIDOf(gone.AccountID), true); res.Code != http.StatusAccepted {
		t.Fatalf("delete answered %d", res.Code)
	}
	<-paused

	calls := func(d *Device) map[string]*httptest.ResponseRecorder {
		return map[string]*httptest.ResponseRecorder{
			"enroll": askAs(mux, d.Token, http.MethodPost, "/enroll", `{"label":"Tablet"}`),
			"create": askAs(mux, d.Token, http.MethodPost, "/accounts", `{"label":"Tablet"}`),
			"rename": askAs(mux, d.Token, http.MethodPost, "/library", `{"label":"New name"}`),
			"join":   ask(mux, http.MethodPost, "/join", fromLAN, `{"proof":"`+d.AccountID+`-proof","label":"Tablet"}`),
		}
	}
	for name, res := range calls(other) {
		if res.Code != http.StatusOK {
			t.Errorf("another library's %s during the delete answered %d: %s", name, res.Code, res.Body.String())
		}
	}
	for name, res := range calls(gone) {
		if res.Code != http.StatusServiceUnavailable {
			t.Errorf("the deleted library's %s during the delete answered %d", name, res.Code)
		}
	}
	if res, err := callPairing(t, app, handleIssueInvite, http.MethodPost, "h", "op", ""); err != nil || res.Code != http.StatusOK {
		t.Errorf("issuing a server code during the delete: %v %d", err, res.Code)
	}
	if res := spend(t, app, fromLAN, `{"invite":"`+code+`"}`); res.Code != http.StatusOK {
		t.Errorf("a server code during the delete answered %d: %s", res.Code, res.Body.String())
	}
	release()
	waitForOperatorWipe(t, app)
	if n := rowsOf(t, app, collDevices, gone.AccountID); n != 0 {
		t.Fatalf("the deleted library kept %d devices", n)
	}
}

// Deleting one library rewrites the file only when most of it is free, as
// the move does: a full VACUUM holds the write lock for the whole rewrite,
// and the other libraries are live meanwhile. Review of card 1203.
func TestDeletingOneLibraryCompactsOnlyWhenMostlyFree(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	gone := fullLibrary(t, app, "Work")
	kept := fullLibrary(t, app, "Home")
	body := strings.Repeat("ciphertext ", 2000)
	for i := 0; i < 100; i++ {
		if _, err := appendEntry(app, kept.AccountID, kept.DeviceID, body); err != nil {
			t.Fatal(err)
		}
	}
	for i := 0; i < 20; i++ {
		if _, err := appendEntry(app, gone.AccountID, gone.DeviceID, body); err != nil {
			t.Fatal(err)
		}
	}
	mux := builtinsMux(t, app)
	if res := deleteLibrary(t, mux, gone.AccountID, shortIDOf(gone.AccountID), true); res.Code != http.StatusAccepted {
		t.Fatalf("delete answered %d", res.Code)
	}
	waitForOperatorWipe(t, app)
	var free struct {
		N int64 `db:"n"`
	}
	if err := app.DB().NewQuery("SELECT freelist_count AS n FROM pragma_freelist_count()").One(&free); err != nil {
		t.Fatal(err)
	}
	if free.N == 0 {
		t.Fatal("the file was rewritten although most of it is still in use")
	}
}

// deleteOwnLibrary is a device asking for its own library's deletion, over
// TLS unless told otherwise.
func deleteOwnLibrary(mux http.Handler, token, confirm string, overTLS bool) *httptest.ResponseRecorder {
	request := httptest.NewRequest(http.MethodDelete, "/library",
		strings.NewReader(`{"confirm":"`+confirm+`"}`))
	request.RemoteAddr = fromLAN
	request.Header.Set("Authorization", "Bearer "+token)
	request.Header.Set("Content-Type", "application/json")
	if overTLS {
		request.TLS = &tls.ConnectionState{}
	}
	recorder := httptest.NewRecorder()
	mux.ServeHTTP(recorder, request)
	return recorder
}

// Card 1209: a device deletes its own library as the operator would, and is
// told what went once it has gone; the other library is untouched, and every
// token of the deleted one is refused afterwards.
func TestADeviceDeletesItsOwnLibrary(t *testing.T) {
	app := emptyTestApp(t)
	gone := fullLibrary(t, app, "Work")
	kept := fullLibrary(t, app, "Home")
	laptop, err := enrollDevice(app, gone.AccountID, "Work tablet", "")
	if err != nil {
		t.Fatal(err)
	}
	mux := builtinsMux(t, app)

	res := deleteOwnLibrary(mux, gone.Token, shortIDOf(gone.AccountID), true)
	if res.Code != http.StatusOK {
		t.Fatalf("delete answered %d: %s", res.Code, res.Body.String())
	}
	if got := strings.TrimSpace(res.Body.String()); got != `{"blobs":2,"entries":5}` {
		t.Fatalf("delete said %s", got)
	}
	for _, coll := range []string{collAccounts, collDevices, collEvents, collEntries, collBlobs} {
		if n := rowsOf(t, app, coll, gone.AccountID); n != 0 {
			t.Fatalf("%s still holds %d rows of the deleted library", coll, n)
		}
	}
	if blobAccountDirExists(app, gone.AccountID) {
		t.Fatal("the deleted library's picture files remain")
	}
	want := map[string]int64{collAccounts: 1, collDevices: 2, collEvents: 1, collEntries: 5, collBlobs: 2}
	for coll, n := range want {
		if got := rowsOf(t, app, coll, kept.AccountID); got < n {
			t.Fatalf("%s holds %d rows of the other library, want %d", coll, got, n)
		}
	}
	for _, token := range []string{gone.Token, laptop.Token} {
		if res := askAs(mux, token, http.MethodGet, "/devices", ""); res.Code != http.StatusUnauthorized {
			t.Fatalf("a deleted library's token answered %d, want 401", res.Code)
		}
	}
	if res := askAs(mux, kept.Token, http.MethodPost, "/append", `{"payload":"x"}`); res.Code != http.StatusOK {
		t.Fatalf("the other library's device answered %d", res.Code)
	}
}

// The short ID must be typed, over TLS, and nothing runs beside another
// deletion or a wipe of the same library.
func TestADeviceDeletingItsLibraryIsRefused(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	smallBatches(t, 2)
	mine := fullLibrary(t, app, "Work")
	other := fullLibrary(t, app, "Home")
	mux := builtinsMux(t, app)

	if res := deleteOwnLibrary(mux, mine.Token, shortIDOf(other.AccountID), true); res.Code != http.StatusBadRequest ||
		strings.TrimSpace(res.Body.String()) != `{"error":"not confirmed"}` {
		t.Fatalf("another library's short ID answered %d: %s", res.Code, res.Body.String())
	}
	if res := deleteOwnLibrary(mux, mine.Token, shortIDOf(mine.AccountID), false); res.Code != http.StatusNotFound {
		t.Fatalf("plain HTTP answered %d", res.Code)
	}
	if res := deleteOwnLibrary(mux, "wrong", shortIDOf(mine.AccountID), true); res.Code != http.StatusUnauthorized {
		t.Fatalf("a wrong token answered %d", res.Code)
	}

	// The device's own wipe running.
	beginWipe(mine.AccountID)
	res := deleteOwnLibrary(mux, mine.Token, shortIDOf(mine.AccountID), true)
	endWipe(mine.AccountID)
	if res.Code != http.StatusConflict || strings.TrimSpace(res.Body.String()) != `{"error":"a deletion is already running"}` {
		t.Fatalf("during its own wipe: %d %s", res.Code, res.Body.String())
	}

	// The operator deleting another library.
	paused, release := pauseAfterFirstBatch(t)
	if res := deleteLibrary(t, mux, other.AccountID, shortIDOf(other.AccountID), true); res.Code != http.StatusAccepted {
		t.Fatalf("operator delete answered %d", res.Code)
	}
	<-paused
	res = deleteOwnLibrary(mux, mine.Token, shortIDOf(mine.AccountID), true)
	release()
	waitForOperatorWipe(t, app)
	if res.Code != http.StatusConflict || strings.TrimSpace(res.Body.String()) != `{"error":"a deletion is already running"}` {
		t.Fatalf("during the operator's delete: %d %s", res.Code, res.Body.String())
	}
	if rowsOf(t, app, collAccounts, mine.AccountID) != 1 || rowsOf(t, app, collEntries, mine.AccountID) != 5 {
		t.Fatal("a refused delete deleted")
	}
}
