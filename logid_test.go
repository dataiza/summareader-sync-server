package main

import (
	"encoding/json"
	"net/http"
	"testing"

	"github.com/pocketbase/pocketbase/core"
)

// Card 1217: a log emptied and grown again must not pass for the old one.

func mustLogID(t *testing.T, app core.App, accountID string) string {
	t.Helper()
	id := logIDFor(app, accountID)
	if id == "" {
		t.Fatalf("account %s has no log id", accountID)
	}
	return id
}

func TestANewAccountHasALogID(t *testing.T) {
	app, _ := newTestApp(t)
	device, err := createAccount(app, "Mine", "Desktop")
	if err != nil {
		t.Fatal(err)
	}
	other, err := createAccount(app, "Theirs", "Phone")
	if err != nil {
		t.Fatal(err)
	}
	// 16 bytes, base64url without padding.
	if id := mustLogID(t, app, device.AccountID); len(id) != 22 {
		t.Fatalf("log id %q is not 16 bytes in base64url", id)
	}
	if mustLogID(t, app, device.AccountID) == mustLogID(t, app, other.AccountID) {
		t.Fatal("two accounts share a log id")
	}
}

func TestAppendsKeepTheLogID(t *testing.T) {
	app, _ := newTestApp(t)
	device, err := createAccount(app, "Mine", "Desktop")
	if err != nil {
		t.Fatal(err)
	}
	before := mustLogID(t, app, device.AccountID)
	if _, err := appendEntry(app, device.AccountID, device.DeviceID, "x"); err != nil {
		t.Fatal(err)
	}
	if _, err := appendBatch(app, device.AccountID, device.DeviceID, []string{"y", "z"}); err != nil {
		t.Fatal(err)
	}
	if after := mustLogID(t, app, device.AccountID); after != before {
		t.Fatalf("an append changed the log id from %s to %s", before, after)
	}
}

// The device's own wipe, over the route, and the subscribe answer after it.
func TestADeviceWipeReplacesTheLogIDAndSubscribeSaysSo(t *testing.T) {
	app, _ := newTestApp(t)
	device, err := createAccount(app, "Mine", "Desktop")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := appendEntry(app, device.AccountID, device.DeviceID, "x"); err != nil {
		t.Fatal(err)
	}
	mux := builtinsMux(t, app)

	subscribe := func() (int64, string) {
		res := askAs(mux, device.Token, http.MethodGet, "/subscribe", "")
		if res.Code != http.StatusOK {
			t.Fatalf("/subscribe answered %d: %s", res.Code, res.Body.String())
		}
		var answer struct {
			Head int64  `json:"head"`
			Log  string `json:"log"`
		}
		if err := json.Unmarshal(res.Body.Bytes(), &answer); err != nil {
			t.Fatal(err)
		}
		return answer.Head, answer.Log
	}

	head, before := subscribe()
	if head != 1 || before != mustLogID(t, app, device.AccountID) {
		t.Fatalf("subscribe said head %d log %q", head, before)
	}
	if res := askAs(mux, device.Token, http.MethodPost, "/wipe", `{}`); res.Code != http.StatusOK {
		t.Fatalf("/wipe answered %d: %s", res.Code, res.Body.String())
	}
	head, after := subscribe()
	if head != 0 || after == "" || after == before {
		t.Fatalf("after the wipe subscribe said head %d log %q (was %q)", head, after, before)
	}
}

// The operator's wipe and a library's deletion both run through
// runOperatorWipe; with the removal left out, the account is still there to
// show what the wipe did to it.
func TestTheOperatorsWipeReplacesTheLogID(t *testing.T) {
	app, _ := newTestApp(t)
	device := fullLibrary(t, app, "Mine")
	before := mustLogID(t, app, device.AccountID)
	if !beginWipe(device.AccountID) {
		t.Fatal("could not hold the account")
	}
	keep := func(core.App) error { return nil }
	end := runOperatorWipe(app, []string{device.AccountID}, keep, func(core.App) {}, "done")
	if end.Error != "" {
		t.Fatal(end.Error)
	}
	if after := mustLogID(t, app, device.AccountID); after == before {
		t.Fatal("the operator's wipe kept the log id")
	}
}

// An account made before the field existed gets one at the next start.
func TestAnAccountFromBeforeTheFieldGetsALogID(t *testing.T) {
	app, _ := newTestApp(t)
	accounts := mustCollection(t, app, collAccounts)
	accounts.Fields.RemoveByName("log_id")
	if err := app.Save(accounts); err != nil {
		t.Fatal(err)
	}
	old := core.NewRecord(accounts)
	old.Set("seq", 0)
	if err := app.Save(old); err != nil {
		t.Fatal(err)
	}
	if err := ensureSchema(app); err != nil {
		t.Fatal(err)
	}
	mustLogID(t, app, old.Id)
}
