package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"

	"github.com/pocketbase/pocketbase/core"
)

// The window asks one question and gets the whole answer, including the parts
// that are easy to leave out: a device that has never sent anything, and one
// that has been revoked. Both belong on screen — a device missing from the
// list is indistinguishable from a device that was never paired.
func TestOverviewCountsAndLists(t *testing.T) {
	app, account := newTestApp(t)

	devices, err := app.FindCollectionByNameOrId(collDevices)
	if err != nil {
		t.Fatal(err)
	}
	add := func(label string, revoked bool) string {
		record := core.NewRecord(devices)
		record.Set("account", account)
		record.Set("token", hashToken("token-"+label))
		record.Set("label", label)
		record.Set("revoked", revoked)
		if err := app.Save(record); err != nil {
			t.Fatal(err)
		}
		return record.Id
	}

	busy := add("Desktop", false)
	add("Never synced", false)
	add("Old phone", true)

	for i := 0; i < 4; i++ {
		if _, err := appendEntry(app, account, busy, "payload"); err != nil {
			t.Fatal(err)
		}
	}

	out, err := collectOverview(app)
	if err != nil {
		t.Fatal(err)
	}

	if out.Entries != 4 {
		t.Fatalf("entries = %d, want 4", out.Entries)
	}
	if out.Bytes != 4*int64(len("payload")) {
		t.Fatalf("bytes = %d, want %d", out.Bytes, 4*len("payload"))
	}
	if len(out.Devices) != 3 {
		t.Fatalf("listed %d devices, want 3", len(out.Devices))
	}

	byLabel := map[string]overviewDevice{}
	for _, device := range out.Devices {
		byLabel[device.Label] = device
	}
	if byLabel["Desktop"].Entries != 4 {
		t.Fatalf("Desktop appended %d, want 4", byLabel["Desktop"].Entries)
	}
	// The quiet device is the one worth seeing: new, or not getting through.
	quiet, ok := byLabel["Never synced"]
	if !ok {
		t.Fatal("a device that has sent nothing was left out of the list")
	}
	if quiet.Entries != 0 {
		t.Fatalf("quiet device appended %d, want 0", quiet.Entries)
	}
	if !byLabel["Old phone"].Revoked {
		t.Fatal("a revoked device must still be listed, and say so")
	}
	if out.ComputedAt == "" {
		t.Fatal("the answer does not say when its counts were taken")
	}

	// The counts are cached for a minute; the device rows are not. A rename
	// pressed in the console has to show on the very next answer.
	record, err := app.FindRecordById(collDevices, busy)
	if err != nil {
		t.Fatal(err)
	}
	record.Set("label", "Renamed")
	if err := app.Save(record); err != nil {
		t.Fatal(err)
	}
	again, err := collectOverview(app)
	if err != nil {
		t.Fatal(err)
	}
	renamed := false
	for _, device := range again.Devices {
		if device.ID == busy {
			renamed = device.Label == "Renamed" && device.Entries == 4
		}
	}
	if !renamed {
		t.Fatal("a rename did not show until the cached counts expired")
	}
}

func TestEveryServerHasAnIdentityOfItsOwn(t *testing.T) {
	// It used to answer with PocketBase's Meta.AppName, which nothing here
	// sets — so every install said "Acme" and no client could tell one server
	// from another, which is the whole job of the endpoint.
	first, _ := newTestApp(t)
	second, _ := newTestApp(t)

	a := instanceId(first)
	b := instanceId(second)

	if a == "" || b == "" {
		t.Fatal("a server with no identity cannot be told apart from any other")
	}
	if a == b {
		t.Fatalf("two databases share the identity %q", a)
	}
	if a == "Acme" || b == "Acme" {
		t.Fatal("the display name is not an identity")
	}
}

func TestTheIdentitySurvivesABoot(t *testing.T) {
	// It has to be stable, or every launch looks to a client like a different
	// server and asks whether to merge.
	app, _ := newTestApp(t)
	before := instanceId(app)

	if err := ensureSchema(app); err != nil {
		t.Fatal(err)
	}
	if err := ensureSchema(app); err != nil {
		t.Fatal(err)
	}

	if after := instanceId(app); after != before {
		t.Fatalf("identity changed from %q to %q across a boot", before, after)
	}
}

// Card 1197: each library with its own counts, in the order the libraries
// were made, so the screens can group the devices under them.
func TestOverviewListsEachLibrary(t *testing.T) {
	app := emptyTestApp(t)
	first, err := createAccount(app, "", "Desktop")
	if err != nil {
		t.Fatal(err)
	}
	second, err := createAccount(app, "Work", "Laptop")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := enrollDevice(app, second.AccountID, "Phone", ""); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 3; i++ {
		if _, err := appendEntry(app, second.AccountID, second.DeviceID, "payload"); err != nil {
			t.Fatal(err)
		}
	}

	out, err := collectOverview(app)
	if err != nil {
		t.Fatal(err)
	}
	want := []overviewLibrary{
		{ID: first.AccountID, Devices: 1},
		{ID: second.AccountID, Label: "Work", Devices: 2, Entries: 3, Bytes: 3 * int64(len("payload"))},
	}
	if !reflect.DeepEqual(out.Libraries, want) {
		t.Fatalf("libraries = %+v, want %+v", out.Libraries, want)
	}
}

// A library's name is the operator's to see, not the dashboard's: /overview
// answers the metrics token, which is handed to monitoring and forgotten.
func TestOverviewOnTheMetricsTokenCarriesNoLibraryNames(t *testing.T) {
	app := emptyTestApp(t)
	t.Setenv("SUMMAREADER_METRICS_TOKEN", "m")
	if _, err := createAccount(app, "Private name", "Desktop"); err != nil {
		t.Fatal(err)
	}
	request := httptest.NewRequest(http.MethodGet, "/overview", nil)
	request.Header.Set("Authorization", "Bearer m")
	recorder := httptest.NewRecorder()
	event := &core.RequestEvent{App: app}
	event.Request, event.Response = request, recorder
	if err := handleOverview(event); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(recorder.Body.String(), "Private name") {
		t.Fatalf("/overview named a library: %s", recorder.Body)
	}
	var answer overview
	if err := json.Unmarshal(recorder.Body.Bytes(), &answer); err != nil {
		t.Fatal(err)
	}
	if len(answer.Libraries) != 1 || answer.Libraries[0].Devices != 1 {
		t.Fatalf("libraries = %+v, want one with its device", answer.Libraries)
	}
}
