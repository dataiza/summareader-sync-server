package main

import (
	"crypto/tls"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"

	"github.com/pocketbase/pocketbase/core"
)

func TestOperatorTokenIsItsOwnCredential(t *testing.T) {
	// The whole point of the separation: a monitoring system holding the
	// metrics token must not be able to rename or revoke anything.
	os.Setenv("SUMMAREADER_METRICS_TOKEN", "scraper")
	t.Cleanup(func() { os.Unsetenv("SUMMAREADER_METRICS_TOKEN") })
	settings.OperatorToken = ""
	t.Cleanup(func() { settings.OperatorToken = "" })

	if operatorToken() != "" {
		t.Fatal("the metrics token was accepted as the operator's")
	}

	os.Setenv("SUMMAREADER_OPERATOR_TOKEN", "  sesame\n")
	t.Cleanup(func() { os.Unsetenv("SUMMAREADER_OPERATOR_TOKEN") })
	// Trimmed, for the reason the metrics one is: a token pasted out of a
	// file arrives with a newline on it more often than not.
	if operatorToken() != "sesame" {
		t.Fatalf("operator token is %q, want %q", operatorToken(), "sesame")
	}
}

func TestOperatorTokenFallsBackToTheConfigFile(t *testing.T) {
	os.Unsetenv("SUMMAREADER_OPERATOR_TOKEN")
	settings.OperatorToken = " from-the-file "
	t.Cleanup(func() { settings.OperatorToken = "" })
	if operatorToken() != "from-the-file" {
		t.Fatalf("operator token is %q", operatorToken())
	}
}

// An operator is paired with nobody, so there is no account to scope them to.
// The handler reads the account off the device record and hands it to the same
// renameDevice an ordinary device uses — which is what keeps that function's
// own scope check meaningful instead of bypassed.
func TestTheOperatorReachesAnyAccount(t *testing.T) {
	app, _ := newTestApp(t)

	mine, err := createAccount(app, "Mine", "Desktop")
	if err != nil {
		t.Fatal(err)
	}
	theirs, err := createAccount(app, "Theirs", "Their laptop")
	if err != nil {
		t.Fatal(err)
	}

	for _, target := range []*Device{mine, theirs} {
		record, err := app.FindRecordById(collDevices, target.DeviceID)
		if err != nil {
			t.Fatal(err)
		}
		// Exactly what the handler does.
		err = renameDevice(app, record.GetString("account"), record.Id, "Renamed")
		if err != nil {
			t.Fatalf("operator rename on %s: %v", target.AccountID, err)
		}
		if err := renameDevice(app, record.GetString("account"), record.Id, "Renamed"); err != nil {
			t.Fatalf("renaming to the same name again: %v", err)
		}
	}
}

func TestTheOperatorIsRefusedADuplicateName(t *testing.T) {
	app, _ := newTestApp(t)
	account, err := createAccount(app, "My library", "Desktop")
	if err != nil {
		t.Fatal(err)
	}
	phone, err := enrollDevice(app, account.AccountID, "Phone", "")
	if err != nil {
		t.Fatal(err)
	}

	record, err := app.FindRecordById(collDevices, phone.DeviceID)
	if err != nil {
		t.Fatal(err)
	}
	err = renameDevice(app, record.GetString("account"), record.Id, "desktop")
	if !errors.Is(err, ErrLabelTaken) {
		t.Fatalf("want ErrLabelTaken, got %v", err)
	}
}

func TestOperatorRevokeStopsTheDevice(t *testing.T) {
	app, _ := newTestApp(t)
	account, err := createAccount(app, "My library", "Desktop")
	if err != nil {
		t.Fatal(err)
	}
	phone, err := enrollDevice(app, account.AccountID, "Phone", "")
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := accountForToken(app, phone.Token); err != nil {
		t.Fatalf("the token did not work before revoking: %v", err)
	}

	record, err := app.FindRecordById(collDevices, phone.DeviceID)
	if err != nil {
		t.Fatal(err)
	}
	if err := revokeDevice(app, record.GetString("account"), record.Id); err != nil {
		t.Fatal(err)
	}

	if _, _, err := accountForToken(app, phone.Token); !errors.Is(err, ErrNoAccount) {
		t.Fatal("a revoked device's token still resolves")
	}
}

func TestTheDeviceCommandsAreRegistered(t *testing.T) {
	// The one thing a compiler cannot catch here: registerDeviceCommands is
	// called from registerCommands, and forgetting that line leaves a CLI
	// that builds and has no devices command.
	source, err := os.ReadFile("main.go")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(source), "registerDeviceCommands(app)") {
		t.Fatal("registerCommands no longer calls registerDeviceCommands")
	}
}

func TestStoppingIsReversible(t *testing.T) {
	// The column was always a boolean; only the interface made it one-way. A
	// device stopped by mistake, or stopped while somebody was away, needed
	// pairing again from scratch to come back.
	app, _ := newTestApp(t)
	account, err := createAccount(app, "My library", "Desktop")
	if err != nil {
		t.Fatal(err)
	}
	phone, err := enrollDevice(app, account.AccountID, "Phone", "")
	if err != nil {
		t.Fatal(err)
	}

	if err := revokeDevice(app, account.AccountID, phone.DeviceID); err != nil {
		t.Fatal(err)
	}
	if _, _, err := accountForToken(app, phone.Token); !errors.Is(err, ErrNoAccount) {
		t.Fatal("a stopped device still syncs")
	}

	if err := resumeDevice(app, account.AccountID, phone.DeviceID); err != nil {
		t.Fatal(err)
	}
	// The same token: nothing had to be carried back to the device.
	if _, _, err := accountForToken(app, phone.Token); err != nil {
		t.Fatalf("a resumed device cannot sync: %v", err)
	}
}

func TestRemovingIsNotStopping(t *testing.T) {
	// Stopping keeps the row, which is the honest state for a phone somebody
	// still owns. Removing is for one that is gone, and takes the token with
	// it — so it cannot be resumed.
	app, _ := newTestApp(t)
	account, err := createAccount(app, "My library", "Desktop")
	if err != nil {
		t.Fatal(err)
	}
	phone, err := enrollDevice(app, account.AccountID, "Phone", "")
	if err != nil {
		t.Fatal(err)
	}

	if err := removeDevice(app, account.AccountID, phone.DeviceID); err != nil {
		t.Fatal(err)
	}

	devices, err := listDevices(app, account.AccountID)
	if err != nil {
		t.Fatal(err)
	}
	if len(devices) != 1 || devices[0].Label != "Desktop" {
		t.Fatalf("removed device is still listed: %v", devices)
	}
	if err := resumeDevice(app, account.AccountID, phone.DeviceID); err == nil {
		t.Fatal("a removed device was resumed")
	}
}

func TestRemovingIsScopedToTheAccount(t *testing.T) {
	// The same guard revoke and rename carry: an id from one account must not
	// reach another's rows.
	app, _ := newTestApp(t)
	mine, err := createAccount(app, "Mine", "Desktop")
	if err != nil {
		t.Fatal(err)
	}
	theirs, err := createAccount(app, "Theirs", "Their laptop")
	if err != nil {
		t.Fatal(err)
	}

	if err := removeDevice(app, mine.AccountID, theirs.DeviceID); err == nil {
		t.Fatal("removed a device belonging to another account")
	}
	if _, _, err := accountForToken(app, theirs.Token); err != nil {
		t.Fatal("the other account's device stopped working anyway")
	}
}

func TestTheNameIsNotTheIdentity(t *testing.T) {
	// Two servers may be called the same thing without either being mistaken
	// for the other. That was the arrangement missing when the name *was* the
	// identity and every install was called "Acme".
	first, _ := newTestApp(t)
	second, _ := newTestApp(t)

	settings.Name = "Home"
	t.Cleanup(func() { settings.Name = "" })
	if err := applyServerName(first); err != nil {
		t.Fatal(err)
	}
	if err := applyServerName(second); err != nil {
		t.Fatal(err)
	}

	if first.Settings().Meta.AppName != "Home" {
		t.Fatalf("name is %q", first.Settings().Meta.AppName)
	}
	if instanceId(first) == instanceId(second) {
		t.Fatal("two servers sharing a name share an identity")
	}
}

func TestTheOperatorCanIssueATokenIntoTheOneLibrary(t *testing.T) {
	// Not a second library — the mistake this button used to make. A token
	// into the account that is already there, which is what a device coming
	// back to a library it already holds the key for needs.
	app, _ := newTestApp(t)
	account, err := createAccount(app, "My library", "Desktop")
	if err != nil {
		t.Fatal(err)
	}

	before, err := listDevices(app, account.AccountID)
	if err != nil {
		t.Fatal(err)
	}

	issued, err := enrollDevice(app, account.AccountID, "Coming back", "")
	if err != nil {
		t.Fatal(err)
	}
	if issued.AccountID != account.AccountID {
		t.Fatal("issued a token into a different library")
	}

	after, err := listDevices(app, account.AccountID)
	if err != nil {
		t.Fatal(err)
	}
	if len(after) != len(before)+1 {
		t.Fatalf("devices went from %d to %d", len(before), len(after))
	}
	// And it works, which is the whole point of issuing it.
	if _, _, err := accountForToken(app, issued.Token); err != nil {
		t.Fatalf("the issued token does not resolve: %v", err)
	}
}

// Card 1032: the devices command sends the operator token over plain http
// only to this machine.
func TestPlainHTTPIsOnlyForThisMachine(t *testing.T) {
	for raw, want := range map[string]bool{
		"http://127.0.0.1:8090":      true,
		"http://[::1]:8090":          true,
		"http://localhost:8090":      true,
		"http://192.0.2.10:8090":     false,
		"http://sync.example.com":    false,
		"http://localhost.evil.test": false,
	} {
		if got := loopbackURL(raw); got != want {
			t.Errorf("loopbackURL(%q) = %v, want %v", raw, got, want)
		}
	}
}

// callOperator posts to an operator route through the routes registerRoutes
// sets up, from the given address, with or without TLS.
func callOperator(t *testing.T, app core.App, path, body, remote string, overTLS bool) int {
	t.Helper()
	request := httptest.NewRequest(http.MethodPost, path, strings.NewReader(body))
	request.RemoteAddr = remote
	request.Header.Set("Authorization", "Bearer op")
	request.Header.Set("Content-Type", "application/json")
	if overTLS {
		request.TLS = &tls.ConnectionState{}
	}
	recorder := httptest.NewRecorder()
	builtinsMux(t, app).ServeHTTP(recorder, request)
	return recorder.Code
}

// Card 1175: under --insecure-http the operator token would cross the LAN in
// clear on the action routes too, not only on the page's. This machine is
// the exception, because `summareader-sync devices` talks to a local
// --insecure-http server over plain http and nothing leaves the box.
func TestOperatorActionsRefusePlainHTTPFromTheLAN(t *testing.T) {
	app, _ := newTestApp(t)
	t.Setenv("SUMMAREADER_OPERATOR_TOKEN", "op")
	device, err := createAccount(app, "", "Desktop")
	if err != nil {
		t.Fatal(err)
	}
	body := `{"device":"` + device.DeviceID + `","label":"Laptop"}`
	for _, path := range []string{"/operator/rename", "/operator/revoke", "/operator/resume"} {
		if got := callOperator(t, app, path, body, fromLAN, false); got != http.StatusNotFound {
			t.Errorf("%s over plain HTTP from the LAN: %d, want 404", path, got)
		}
		if got := callOperator(t, app, path, body, fromThisHost, false); got != http.StatusOK {
			t.Errorf("%s over plain HTTP from this machine: %d, want 200", path, got)
		}
		if got := callOperator(t, app, path, body, fromLAN, true); got != http.StatusOK {
			t.Errorf("%s over TLS from the LAN: %d, want 200", path, got)
		}
	}
	// A reverse proxy on this machine relaying somebody else is not this
	// machine.
	request := httptest.NewRequest(http.MethodPost, "/operator/rename", strings.NewReader(body))
	request.RemoteAddr = fromThisHost
	request.Header.Set("Authorization", "Bearer op")
	request.Header.Set("X-Forwarded-For", "192.0.2.10")
	recorder := httptest.NewRecorder()
	builtinsMux(t, app).ServeHTTP(recorder, request)
	if recorder.Code != http.StatusNotFound {
		t.Errorf("relayed over plain HTTP: %d, want 404", recorder.Code)
	}
	for _, path := range []string{"/operator/remove", "/operator/invites"} {
		if got := callOperator(t, app, path, body, fromLAN, false); got != http.StatusNotFound {
			t.Errorf("%s over plain HTTP from the LAN: %d, want 404", path, got)
		}
	}
}
