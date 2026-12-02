package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/pocketbase/dbx"
	"github.com/pocketbase/pocketbase/core"
)

// issueInvite asks for a code the way the window and the page do.
func issueInvite(t *testing.T, app core.App) inviteResponse {
	t.Helper()
	recorder, err := callPairing(t, app, handleIssueInvite, http.MethodPost, "10.0.0.5:8099", "op", "")
	if err != nil || recorder.Code != http.StatusOK {
		t.Fatalf("invite: %v %d %s", err, recorder.Code, recorder.Body)
	}
	var answer inviteResponse
	if err := json.Unmarshal(recorder.Body.Bytes(), &answer); err != nil {
		t.Fatal(err)
	}
	return answer
}

// spendCode posts /accounts with no bearer, from the given address. Safe from
// any goroutine: it reports instead of failing the test.
func spendCode(app core.App, from, body string) (*httptest.ResponseRecorder, error) {
	request := httptest.NewRequest(http.MethodPost, "/accounts", strings.NewReader(body))
	request.Header.Set("Content-Type", "application/json")
	request.RemoteAddr = from
	recorder := httptest.NewRecorder()
	event := &core.RequestEvent{App: app}
	event.Request, event.Response = request, recorder
	return recorder, handleCreateAccount(event)
}

// spend is spendCode for the test's own goroutine.
func spend(t *testing.T, app core.App, from, body string) *httptest.ResponseRecorder {
	t.Helper()
	recorder, err := spendCode(app, from, body)
	if err != nil {
		t.Fatalf("no response written: %v", err)
	}
	return recorder
}

// freshFailures gives the test an allowance of its own: the counter is the
// process's, and every test spends from 192.0.2.1.
func freshFailures(t *testing.T) {
	t.Helper()
	saved := inviteFailures
	inviteFailures = newRateLimit(10, 10*time.Minute)
	t.Cleanup(func() { inviteFailures = saved })
}

func TestAnInviteIsEightCrockfordCharacters(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	answer := issueInvite(t, app)
	if len(answer.Code) != 8 || strings.Trim(answer.Code, crockford) != "" {
		t.Fatalf("code %q is not eight Crockford characters", answer.Code)
	}
	expires, err := time.Parse(time.RFC3339, answer.ExpiresAt)
	if err != nil {
		t.Fatal(err)
	}
	if left := time.Until(expires); left < 14*time.Minute || left > 15*time.Minute {
		t.Fatalf("valid for %v, want 15 minutes", left)
	}
	if !strings.Contains(answer.QRSVG, "<svg") {
		t.Fatal("no QR drawn")
	}
}

// An address, a fingerprint and the code: never a token, never a key.
func TestTheInvitePayloadIsVersionThree(t *testing.T) {
	got := invitePayload("https://h:1", "ABCDEFGH", "ab")
	want := `{"version":3,"server":"https://h:1","invite":"ABCDEFGH","server_fingerprint":"ab"}`
	if got != want {
		t.Fatalf("got %s", got)
	}
	if got := invitePayload("s", "ABCDEFGH", ""); got != `{"version":3,"server":"s","invite":"ABCDEFGH"}` {
		t.Fatalf("an empty fingerprint was kept: %s", got)
	}
}

func TestSpendingAnInviteCreatesTheLibraryAndItsDevice(t *testing.T) {
	freshFailures(t)
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	answer := issueInvite(t, app)
	var payload struct {
		Invite string `json:"invite"`
		Server string `json:"server"`
	}
	if err := json.Unmarshal([]byte(answer.Payload), &payload); err != nil {
		t.Fatal(err)
	}
	if payload.Invite != answer.Code || payload.Server != "https://10.0.0.5:8099" {
		t.Fatalf("payload is %s", answer.Payload)
	}
	// As a person reads it off the screen: grouped, and in lower case.
	shown := strings.ToLower(answer.Code[:4] + "-" + answer.Code[4:])
	rec := spend(t, app, fromLAN, `{"invite":"`+shown+`","library":"Home","label":"Phone"}`)
	if rec.Code != http.StatusOK {
		t.Fatalf("status %d: %s", rec.Code, rec.Body)
	}
	var d Device
	if err := json.Unmarshal(rec.Body.Bytes(), &d); err != nil {
		t.Fatal(err)
	}
	account, _, err := accountForToken(app, d.Token)
	if err != nil || account != d.AccountID {
		t.Fatalf("token resolves to %q, %v", account, err)
	}
	if got := libraryLabel(t, app, account); got != "Home" {
		t.Fatalf("library = %q, want Home", got)
	}
	if d.Label != "Phone" {
		t.Fatalf("device = %q, want Phone", d.Label)
	}
	if n, _ := countInvites(app); n != 0 {
		t.Fatalf("%d codes still unspent", n)
	}
}

// Several devices, each with its own code, each make a library of their own.
func TestEachInviteMakesItsOwnLibrary(t *testing.T) {
	freshFailures(t)
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	first, second := issueInvite(t, app), issueInvite(t, app)
	for _, code := range []string{first.Code, second.Code} {
		if rec := spend(t, app, fromLAN, `{"invite":"`+code+`"}`); rec.Code != http.StatusOK {
			t.Fatalf("status %d: %s", rec.Code, rec.Body)
		}
	}
	if n := accountCount(t, app); n != 2 {
		t.Fatalf("%d libraries, want 2", n)
	}
}

// No code, a wrong one, a used one and an expired one are told the same
// thing, on an empty server and on one that holds a library: the answer must
// not say whether the server is empty or whether the code ever existed.
func TestEveryRefusedCodeGetsTheSame403(t *testing.T) {
	freshFailures(t)
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")

	answers := []string{}
	refuse := func(why, body string) {
		t.Helper()
		rec := spend(t, app, fromLAN, body)
		if rec.Code != http.StatusForbidden {
			t.Fatalf("%s: status %d, want 403", why, rec.Code)
		}
		answers = append(answers, rec.Body.String())
	}
	refuse("no code on an empty server", `{"label":"Phone"}`)
	refuse("a wrong code on an empty server", `{"invite":"ZZZZZZZZ"}`)

	used := issueInvite(t, app)
	if rec := spend(t, app, fromLAN, `{"invite":"`+used.Code+`"}`); rec.Code != http.StatusOK {
		t.Fatalf("status %d", rec.Code)
	}
	refuse("a used code", `{"invite":"`+used.Code+`"}`)
	refuse("no code on a full server", `{}`)

	expired := issueInvite(t, app)
	if _, err := app.DB().Update(collInvites,
		dbx.Params{"expires_at": time.Now().Add(-time.Second).UTC().Format(time.RFC3339)},
		dbx.HashExp{"hash": inviteHash(expired.Code)}).Execute(); err != nil {
		t.Fatal(err)
	}
	refuse("an expired code", `{"invite":"`+expired.Code+`"}`)

	for _, got := range answers {
		if got != answers[0] {
			t.Fatalf("answers differ: %q and %q", answers[0], got)
		}
	}
	if !strings.Contains(answers[0], `"code_required"`) {
		t.Fatalf("answer is %s", answers[0])
	}
	if n := accountCount(t, app); n != 1 {
		t.Fatalf("%d libraries, want 1", n)
	}
}

// Counted per address before the code is looked up: the eleventh try in ten
// minutes is refused even when it is right, and somebody else is not.
func TestTheEleventhFailureIsA429(t *testing.T) {
	freshFailures(t)
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	for i := 0; i < 10; i++ {
		if rec := spend(t, app, fromLAN, `{"invite":"ZZZZZZZZ"}`); rec.Code != http.StatusForbidden {
			t.Fatalf("try %d: status %d, want 403", i+1, rec.Code)
		}
	}
	good := issueInvite(t, app)
	if rec := spend(t, app, fromLAN, `{"invite":"`+good.Code+`"}`); rec.Code != http.StatusTooManyRequests {
		t.Fatalf("eleventh: status %d, want 429", rec.Code)
	}
	if rec := spend(t, app, "198.51.100.7:4000", `{"invite":"`+good.Code+`"}`); rec.Code != http.StatusOK {
		t.Fatalf("another address: status %d, want 200", rec.Code)
	}

	// And it passes with the window.
	inviteFailures.now = func() time.Time { return time.Now().Add(10 * time.Minute) }
	if rec := spend(t, app, fromLAN, `{"invite":"ZZZZZZZZ"}`); rec.Code != http.StatusForbidden {
		t.Fatalf("after the window: status %d, want 403", rec.Code)
	}
}

// The code is a secret for its fifteen minutes; the table holds its SHA-256.
func TestInvitesAreStoredHashed(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	answer := issueInvite(t, app)
	rows := []*core.Record{}
	if err := app.RecordQuery(collInvites).All(&rows); err != nil {
		t.Fatal(err)
	}
	if len(rows) != 1 {
		t.Fatalf("%d rows", len(rows))
	}
	sum := sha256.Sum256([]byte(answer.Code))
	if got := rows[0].GetString("hash"); got != hex.EncodeToString(sum[:]) {
		t.Fatalf("hash = %q", got)
	}
	for key, value := range rows[0].FieldsData() {
		if s, ok := value.(string); ok && strings.Contains(s, answer.Code) {
			t.Fatalf("the code is stored in %q", key)
		}
	}
}

func TestCancellingUnusedCodesDeletesTheInvites(t *testing.T) {
	freshFailures(t)
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	answer := issueInvite(t, app)
	issueInvite(t, app)

	recorder, err := callPairing(t, app, handleOperatorDevices, http.MethodGet, "h", "op", "")
	if err != nil {
		t.Fatal(err)
	}
	var listed struct {
		Invites int `json:"invites"`
	}
	if err := json.Unmarshal(recorder.Body.Bytes(), &listed); err != nil || listed.Invites != 2 {
		t.Fatalf("invites = %d, %v; want 2", listed.Invites, err)
	}

	recorder, err = callPairing(t, app, handleCancelInvites, http.MethodDelete, "h", "op", "")
	if err != nil || recorder.Code != http.StatusOK {
		t.Fatalf("cancel: %v %d", err, recorder.Code)
	}
	if n, _ := countInvites(app); n != 0 {
		t.Fatalf("%d codes left", n)
	}
	if rec := spend(t, app, fromLAN, `{"invite":"`+answer.Code+`"}`); rec.Code != http.StatusForbidden {
		t.Fatalf("a cancelled code: status %d, want 403", rec.Code)
	}
}

func TestInviteRoutesWantThePasswordAndTLS(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	for _, h := range []func(*core.RequestEvent) error{handleIssueInvite, handleCancelInvites} {
		_, err := callPairing(t, app, h, http.MethodPost, "h", "wrong", "")
		if apiStatus(err) != http.StatusUnauthorized {
			t.Fatalf("got %v, want a 401", err)
		}
		event := &core.RequestEvent{App: app}
		event.Request = httptest.NewRequest(http.MethodPost, "/", nil)
		event.Request.RemoteAddr = fromThisHost
		event.Request.Header.Set("Authorization", "Bearer op")
		event.Response = httptest.NewRecorder()
		if apiStatus(h(event)) != http.StatusNotFound {
			t.Fatal("plain HTTP was served")
		}
	}
	recorder, _ := callPairing(t, app, handleIssueInvite, http.MethodPost, "h", "op", "")
	if recorder.Header().Get("Cache-Control") != "no-store" {
		t.Fatal("a live code may be cached")
	}
}

// Expired and used rows go at start and daily; a live one stays.
func TestTheSweepKeepsOnlyLiveInvites(t *testing.T) {
	freshFailures(t)
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	used, expired, live := issueInvite(t, app), issueInvite(t, app), issueInvite(t, app)
	if rec := spend(t, app, fromLAN, `{"invite":"`+used.Code+`"}`); rec.Code != http.StatusOK {
		t.Fatalf("status %d", rec.Code)
	}
	if _, err := app.DB().Update(collInvites,
		dbx.Params{"expires_at": time.Now().Add(-time.Second).UTC().Format(time.RFC3339)},
		dbx.HashExp{"hash": inviteHash(expired.Code)}).Execute(); err != nil {
		t.Fatal(err)
	}
	sweepInvites(app)
	rows := []*core.Record{}
	if err := app.RecordQuery(collInvites).All(&rows); err != nil {
		t.Fatal(err)
	}
	if len(rows) != 1 || rows[0].GetString("hash") != inviteHash(live.Code) {
		t.Fatalf("%d rows left, want the live one", len(rows))
	}
}

// Delete synced data leaves the server as new: no code from before it works.
func TestTheOperatorWipeClearsTheInvites(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	issueInvite(t, app)
	if err := removeAllAccounts(app); err != nil {
		t.Fatal(err)
	}
	if n, _ := countInvites(app); n != 0 {
		t.Fatalf("%d codes survived the wipe", n)
	}
}

// Review fix 1: an address heard from once and not again is forgotten once
// its window has passed, so fresh source addresses cannot grow the map.
func TestTheFailureCountForgetsQuietAddresses(t *testing.T) {
	limit := newRateLimit(10, 10*time.Minute)
	start := time.Now()
	limit.now = func() time.Time { return start }
	for i := 0; i < 500; i++ {
		limit.allow(fmt.Sprintf("192.0.2.%d", i))
	}
	limit.now = func() time.Time { return start.Add(10 * time.Minute) }
	limit.allow("198.51.100.1")
	if n := len(limit.seen); n != 1 {
		t.Fatalf("%d addresses remembered after the window, want 1", n)
	}
	limit.forget("198.51.100.1")
	if n := len(limit.seen); n != 0 {
		t.Fatalf("%d addresses remembered after a refund, want 0", n)
	}
}

// Review fix 1: on IPv6 a whole /64 is one sender, and shares one budget.
func TestOneIPv6PrefixSharesABudget(t *testing.T) {
	freshFailures(t)
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	for i := 1; i <= 10; i++ {
		from := fmt.Sprintf("[2001:db8::%d]:4000", i)
		if rec := spend(t, app, from, `{"invite":"ZZZZZZZZ"}`); rec.Code != http.StatusForbidden {
			t.Fatalf("try %d: status %d, want 403", i, rec.Code)
		}
	}
	good := issueInvite(t, app).Code
	if rec := spend(t, app, "[2001:db8::ffff]:4000", `{"invite":"`+good+`"}`); rec.Code != http.StatusTooManyRequests {
		t.Fatalf("same /64: status %d, want 429", rec.Code)
	}
	if rec := spend(t, app, "[2001:db8:0:1::1]:4000", `{"invite":"`+good+`"}`); rec.Code != http.StatusOK {
		t.Fatalf("another /64: status %d, want 200", rec.Code)
	}
}

// Review fix 2: the slot is taken before the lookup, so parallel guesses
// cannot all slip past the check before any of them is counted.
func TestParallelWrongCodesReachTheLookupTenTimes(t *testing.T) {
	freshFailures(t)
	app := emptyTestApp(t)
	var wg sync.WaitGroup
	codes := make([]int, 20)
	for i := range codes {
		wg.Add(1)
		go func() {
			defer wg.Done()
			rec, err := spendCode(app, fromLAN, `{"invite":"ZZZZZZZZ"}`)
			if err != nil {
				t.Errorf("no response written: %v", err)
				return
			}
			codes[i] = rec.Code
		}()
	}
	wg.Wait()
	count := map[int]int{}
	for _, code := range codes {
		count[code]++
	}
	if count[http.StatusForbidden] != 10 || count[http.StatusTooManyRequests] != 10 {
		t.Fatalf("answers were %v, want ten 403 and ten 429", count)
	}
}

// Review fix 3: a request with no code at all is not a guess, so an older
// app asking without one cannot use up the budget of a device that has one.
func TestARequestWithoutACodeIsNotCounted(t *testing.T) {
	freshFailures(t)
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	for i := 0; i < 20; i++ {
		if rec := spend(t, app, fromLAN, `{"label":"Phone"}`); rec.Code != http.StatusForbidden {
			t.Fatalf("try %d: status %d, want 403", i+1, rec.Code)
		}
	}
	good := issueInvite(t, app).Code
	if rec := spend(t, app, fromLAN, `{"invite":"`+good+`"}`); rec.Code != http.StatusOK {
		t.Fatalf("a real code: status %d, want 200", rec.Code)
	}
}

// Review fix 6: a stranger is asked for the code before anything else, so a
// long name with a wrong code is the same 403; with a right code it is the
// 400 it deserves, and the code is still good afterwards.
func TestAStrangerIsAskedForTheCodeFirst(t *testing.T) {
	freshFailures(t)
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	long := strings.Repeat("x", 201)
	if rec := spend(t, app, fromLAN, `{"invite":"ZZZZZZZZ","library":"`+long+`"}`); rec.Code != http.StatusForbidden {
		t.Fatalf("wrong code, long name: status %d, want 403", rec.Code)
	}
	good := issueInvite(t, app).Code
	if rec := spend(t, app, fromLAN, `{"invite":"`+good+`","label":"`+long+`"}`); rec.Code != http.StatusBadRequest {
		t.Fatalf("right code, long name: status %d, want 400", rec.Code)
	}
	if rec := spend(t, app, fromLAN, `{"invite":"`+good+`","label":"Phone"}`); rec.Code != http.StatusOK {
		t.Fatalf("the code after the 400: status %d, want 200", rec.Code)
	}
}

// Review fixes 4 and 8: nothing new is made while the page empties the server.
func TestNoCodeOrLibraryNameDuringTheOperatorWipe(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	device, err := createAccount(app, "", "Desktop")
	if err != nil {
		t.Fatal(err)
	}
	// As the wipe holds it: running, and every account held.
	operatorWipeMu.Lock()
	operatorWipe.Running = true
	operatorWipeMu.Unlock()
	beginWipe(device.AccountID)
	t.Cleanup(func() {
		endWipe(device.AccountID)
		operatorWipeMu.Lock()
		operatorWipe.Running = false
		operatorWipeMu.Unlock()
	})
	recorder, err := callPairing(t, app, handleIssueInvite, http.MethodPost, "h", "op", "")
	if err != nil || recorder.Code != http.StatusServiceUnavailable {
		t.Fatalf("invite during the wipe: %v %d, want 503", err, recorder.Code)
	}
	if rec := postAs(t, app, handleRenameLibrary, "/library", device.Token, `{"label":"X"}`); rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("rename during the wipe: status %d, want 503", rec.Code)
	}
}
