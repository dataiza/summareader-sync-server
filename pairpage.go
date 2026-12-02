package main

import (
	"fmt"
	"net/http"
	"os"
	"strings"
	"sync"

	"github.com/pocketbase/dbx"
	"github.com/pocketbase/pocketbase/core"
	qrcode "github.com/skip2/go-qrcode"
)

// The operator routes behind the web page (webpage.go), for a server with no
// desktop console beside it: the server code is drawn as the console draws it
// (console/lib/screens/pairing.dart is the contract), the device list and the
// wipe act on the whole server, and one library can be deleted on its own.
// All of them want the operator token and answer as if absent when no token
// is set.

// Nothing on the page or behind it may come from anywhere else, or sit in a
// cache: what it shows is a live device token.
func noStore(e *core.RequestEvent) {
	e.Response.Header().Set("Cache-Control", "no-store")
}

// Under --insecure-http the operator token would cross the LAN in clear, so
// these routes answer as if absent unless the request came over TLS, from this
// machine too: the page is a browser's, and a browser here is no different.
func plainHTTP(e *core.RequestEvent) bool { return e.Request.TLS == nil }

// An hour: long enough to pair a few devices with reloads in between, short
// enough that a tab left open on a shared machine stops being a way in.
const defaultPairIdle = 60

func pairIdleMinutes() int {
	if settings.PairIdleMinutes > 0 {
		return settings.PairIdleMinutes
	}
	return defaultPairIdle
}

// The page's first question after the password: the fingerprint to compare
// with the server log before trusting anything, and how long it may sit idle.
// `libraries` is kept for scripts that read it; nothing on the page does now.
func handlePairingState(e *core.RequestEvent) error {
	noStore(e)
	if plainHTTP(e) {
		return e.NotFoundError("", nil)
	}
	if ok, err := operatorOK(e); !ok {
		return err
	}
	libraries, err := e.App.CountRecords(collAccounts)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "unavailable"})
	}
	state := map[string]any{"libraries": libraries, "idle_minutes": pairIdleMinutes()}
	fingerprint, err := pairingFingerprint(e)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "unavailable"})
	}
	if fingerprint != "" {
		state["fingerprint"] = fingerprint
	}
	return e.JSON(http.StatusOK, state)
}

// The self-signed certificate's fingerprint, or none where an authority
// signed the certificate: the device checks that one as a browser does, and a
// self-signed pair must not be made beside it just to have something to show.
func pairingFingerprint(e *core.RequestEvent) (string, error) {
	if publicCertificate {
		return "", nil
	}
	_, fingerprint, err := loadOrCreateCertificate(e.App.DataDir())
	return fingerprint, err
}

// The address the code carries. --public-url as given, less a trailing slash
// because the app appends paths; else the address this request came in on,
// which behind a LoadBalancer is the one the browser — and so the phone —
// can reach. Host includes the port.
func pairingServerURL(e *core.RequestEvent) string {
	if publicURL != "" {
		return strings.TrimRight(publicURL, "/")
	}
	return "https://" + e.Request.Host
}

// go-qrcode draws PNGs only. One rect per dark module on a white ground;
// Bitmap already carries the 4-module quiet zone.
func qrSVG(payload string) (string, error) {
	code, err := qrcode.New(payload, qrcode.Medium)
	if err != nil {
		return "", err
	}
	bitmap := code.Bitmap()
	var svg strings.Builder
	fmt.Fprintf(&svg, `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" shape-rendering="crispEdges">`+
		`<rect width="100%%" height="100%%" fill="#fff"/>`, len(bitmap), len(bitmap))
	for y, row := range bitmap {
		for x, dark := range row {
			if dark {
				fmt.Fprintf(&svg, `<rect x="%d" y="%d" width="1" height="1"/>`, x, y)
			}
		}
	}
	svg.WriteString(`</svg>`)
	return svg.String(), nil
}

// The console's overview, for the page: the same counts and device rows
// /overview gives, on the operator token rather than the metrics one, because
// this page renames and removes and the metrics token is meant to be handed to
// a dashboard. The whole object rather than the rows alone, because the page
// is the console's status screen as well as its device list.
func handleOperatorDevices(e *core.RequestEvent) error {
	noStore(e)
	if plainHTTP(e) {
		return e.NotFoundError("", nil)
	}
	if ok, err := operatorOK(e); !ok {
		return err
	}
	out, err := collectOverview(e.App)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "unavailable"})
	}
	return e.JSON(http.StatusOK, out)
}

// Who emptied the library, as the receipt and the devices' notice name it.
const operatorWipeName = "the server page"

type operatorWipeRequest struct {
	Confirm string `json:"confirm"`
}

// How far the page's wipe has got. One for the whole server, shared by the
// whole-server wipe and the deletion of one library (card 1203): only one of
// either runs at a time, so neither can delete under the other.
type wipeProgress struct {
	Running        bool `json:"running"`
	EntriesTotal   int  `json:"entries_total"`
	EntriesRemoved int  `json:"entries_removed"`
	BlobsTotal     int  `json:"blobs_total"`
	BlobsRemoved   int  `json:"blobs_removed"`
	// Rewriting the file after the rows went; see compactAfterWipe.
	Compacting bool `json:"compacting,omitempty"`
	Done       bool `json:"done"`
	// The library being deleted, by its id, when the run is one library's
	// rather than the whole server's. Card 1203.
	Library string `json:"library,omitempty"`
	Error   string `json:"error,omitempty"`
}

var (
	operatorWipeMu sync.Mutex
	operatorWipe   wipeProgress
)

func operatorWipeNow() wipeProgress {
	operatorWipeMu.Lock()
	defer operatorWipeMu.Unlock()
	return operatorWipe
}

// handleOperatorWipe empties the whole server, from the page.
//
// Every library goes, and then every account with its devices, join codes,
// history, receipt and unspent server codes, so the server is as it was when
// new: the next library comes from a new server code, and a token from before
// is refused, which the apps read as unpaired. Each device
// keeps its own library and is connected again afterwards. Only the server's
// instance id stays, so that a device that pinned it still finds the same
// server. This is not the wipe a device asks for, which keeps the account.
//
// "confirm": "delete" is required as well as the token, so that nothing but a
// person who read the page's warning sends it.
//
// It answers at once with what there is to delete and goes on in the
// background; the page follows it on GET. A library of 96,000 entries takes
// longer than a page should sit on one request, and longer than some proxies
// let it. Card 1189.
func handleOperatorWipe(e *core.RequestEvent) error {
	noStore(e)
	if plainHTTP(e) {
		return e.NotFoundError("", nil)
	}
	if ok, err := operatorOK(e); !ok {
		return err
	}
	var body operatorWipeRequest
	_ = e.BindBody(&body)
	if strings.TrimSpace(strings.ToLower(body.Confirm)) != "delete" {
		return e.JSON(http.StatusBadRequest, map[string]string{"error": "not confirmed"})
	}

	// Held from the check to the start, so two clicks make one wipe.
	operatorWipeMu.Lock()
	defer operatorWipeMu.Unlock()
	if operatorWipe.Running {
		return e.JSON(http.StatusConflict, operatorWipe)
	}
	accounts := []*core.Record{}
	if err := e.App.RecordQuery(collAccounts).All(&accounts); err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "unavailable"})
	}
	progress := wipeProgress{Running: true}
	for _, account := range accounts {
		entries, err := e.App.CountRecords(collEntries, dbx.HashExp{"account": account.Id})
		if err != nil {
			return e.JSON(http.StatusInternalServerError, map[string]string{"error": "unavailable"})
		}
		blobs, err := e.App.CountRecords(collBlobs, dbx.HashExp{"account": account.Id})
		if err != nil {
			return e.JSON(http.StatusInternalServerError, map[string]string{"error": "unavailable"})
		}
		progress.EntriesTotal += int(entries)
		progress.BlobsTotal += int(blobs)
	}
	ids := make([]string, 0, len(accounts))
	for _, account := range accounts {
		if !beginWipe(account.Id) {
			// A device is emptying its own library this moment.
			for _, id := range ids {
				endWipe(id)
			}
			return e.JSON(http.StatusConflict, map[string]string{"error": "a deletion is already running"})
		}
		ids = append(ids, account.Id)
	}
	operatorWipe = progress
	go runOperatorWipe(e.App, ids, removeAllAccounts, compactAfterWipe, "server emptied from the server page")
	return e.JSON(http.StatusAccepted, progress)
}

// runOperatorWipe empties each account in ids, then calls remove for what the
// per-account wipe keeps, then compact. done is what the log says at the end,
// and the progress as it ended is returned for a caller that waited.
func runOperatorWipe(app core.App, ids []string, remove func(core.App) error, compact func(core.App), done string) wipeProgress {
	tally := func(entries, blobs int) {
		operatorWipeMu.Lock()
		operatorWipe.EntriesRemoved += entries
		operatorWipe.BlobsRemoved += blobs
		operatorWipeMu.Unlock()
	}
	var failed error
	for _, id := range ids {
		_, err := wipeAccount(app, id, operatorWipeName, false, tally)
		if err != nil {
			app.Logger().Error("could not wipe", "account", id, "error", err)
			failed = err
			break
		}
	}
	if failed == nil {
		// The accounts' own rows go with the accounts, so no wipe event is
		// written: nobody is left to read it.
		failed = remove(app)
	}
	if failed == nil {
		operatorWipeMu.Lock()
		operatorWipe.Compacting = true
		operatorWipeMu.Unlock()
		compact(app)
	}
	for _, id := range ids {
		endWipe(id)
	}
	operatorWipeMu.Lock()
	defer operatorWipeMu.Unlock()
	operatorWipe.Compacting = false
	operatorWipe.Running = false
	operatorWipe.Done = true
	if failed != nil {
		// The database's own words go to the log, not to the page.
		operatorWipe.Error = "could not delete everything"
		return operatorWipe
	}
	app.Logger().Warn(done,
		"entries", operatorWipe.EntriesRemoved, "blobs", operatorWipe.BlobsRemoved)
	return operatorWipe
}

// A library's short ID: the first eight characters of its id, as the screens
// and the app show it (abcd·efgh). Card 1201.
func shortIDOf(id string) string {
	if len(id) < 8 {
		return id
	}
	return id[:8]
}

// What was typed to confirm a library's deletion, as the id's own characters:
// lower case, without the dot the screens draw or a hyphen or space typed in
// its place.
func typedShortID(typed string) string {
	return strings.ToLower(strings.NewReplacer("·", "", "-", "", " ", "").Replace(strings.TrimSpace(typed)))
}

// handleOperatorDeleteLibrary deletes one library from the server, from the
// library's own view on the page or in the window. Card 1203.
//
// Its entries and pictures go as a device's own wipe takes them, and then its
// devices, its events and the account itself, which holds the recovery
// verifier: the other libraries are untouched. Its devices keep their own
// copies; their tokens are refused afterwards, which the app reads as
// unpaired.
//
// "confirm" must be the library's short ID, not a fixed word, so that the
// wrong library cannot be deleted by habit. It runs in the background on the
// same progress as the whole-server wipe (GET /operator/wipe, which names the
// library), and is refused while either is running.
func handleOperatorDeleteLibrary(e *core.RequestEvent) error {
	noStore(e)
	if plainHTTP(e) {
		return e.NotFoundError("", nil)
	}
	if ok, err := operatorOK(e); !ok {
		return err
	}
	id := e.Request.PathValue("id")
	if _, err := e.App.FindRecordById(collAccounts, id); err != nil {
		return e.NotFoundError("", nil)
	}
	var body operatorWipeRequest
	_ = e.BindBody(&body)
	if typedShortID(body.Confirm) != strings.ToLower(shortIDOf(id)) {
		return e.JSON(http.StatusBadRequest, map[string]string{"error": "not confirmed"})
	}

	progress, status, refusal := beginLibraryDeletion(e.App, id)
	if status != 0 {
		return e.JSON(status, refusal)
	}
	go deleteOneLibrary(e.App, id, "library deleted from the server page")
	return e.JSON(http.StatusAccepted, progress)
}

// beginLibraryDeletion holds one library for its deletion and puts it on the
// operator's progress, or says what to answer instead: 409 while any deletion
// or wipe of it, or the whole-server wipe, runs. Card 1209 shares it between
// the operator's route and the device's own.
func beginLibraryDeletion(app core.App, id string) (wipeProgress, int, any) {
	// Held from the check to the start, as the whole-server wipe holds it.
	operatorWipeMu.Lock()
	defer operatorWipeMu.Unlock()
	if operatorWipe.Running {
		return wipeProgress{}, http.StatusConflict, operatorWipe
	}
	unavailable := map[string]string{"error": "unavailable"}
	entries, err := app.CountRecords(collEntries, dbx.HashExp{"account": id})
	if err != nil {
		return wipeProgress{}, http.StatusInternalServerError, unavailable
	}
	blobs, err := app.CountRecords(collBlobs, dbx.HashExp{"account": id})
	if err != nil {
		return wipeProgress{}, http.StatusInternalServerError, unavailable
	}
	// Uploads to this library wait from here, as they do for a device's wipe.
	if !beginWipe(id) {
		return wipeProgress{}, http.StatusConflict, map[string]string{"error": "a deletion is already running"}
	}
	operatorWipe = wipeProgress{
		Running:      true,
		Library:      id,
		EntriesTotal: int(entries),
		BlobsTotal:   int(blobs),
	}
	return operatorWipe, 0, nil
}

// deleteOneLibrary deletes a library held by beginLibraryDeletion and says
// how it ended. done is what the log says when it succeeds.
func deleteOneLibrary(app core.App, id, done string) wipeProgress {
	remove := func(app core.App) error { return removeAccount(app, id) }
	// Compacted only when most of the file is free, as after a move: the
	// other libraries are live, and a full rewrite would hold every upload
	// behind its lock, with no check that the volume has room for it.
	compact := func(app core.App) { compactIfMostlyFree(app) }
	return runOperatorWipe(app, []string{id}, remove, compact, done)
}

// handleDeleteLibrary lets a device delete its own library from the server,
// as the operator can from the library's view: the same deletion, the same
// confirmation by short ID, and the same refusal while another runs. Card
// 1209.
//
// The caller's own library, always: there is no id in the path, so a token
// can delete the library it syncs and nothing else. Over TLS only, as the
// operator's routes, since it is no less final than theirs.
//
// It answers when the deletion is done rather than in the background, because
// a device has nothing to poll afterwards: its token goes with the account.
// Nothing after the authentication above depends on it.
func handleDeleteLibrary(e *core.RequestEvent) error {
	noStore(e)
	if plainHTTP(e) {
		return e.NotFoundError("", nil)
	}
	accountID, _, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}
	var body operatorWipeRequest
	_ = e.BindBody(&body)
	if typedShortID(body.Confirm) != strings.ToLower(shortIDOf(accountID)) {
		return e.JSON(http.StatusBadRequest, map[string]string{"error": "not confirmed"})
	}
	_, status, refusal := beginLibraryDeletion(e.App, accountID)
	if status == http.StatusConflict {
		// The operator's own refusal carries their progress, which is none
		// of a device's business.
		return e.JSON(status, map[string]string{"error": "a deletion is already running"})
	}
	if status != 0 {
		return e.JSON(status, refusal)
	}
	end := deleteOneLibrary(e.App, accountID, "library deleted by one of its own devices")
	if end.Error != "" {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": end.Error})
	}
	return e.JSON(http.StatusOK, map[string]int{
		"entries": end.EntriesRemoved,
		"blobs":   end.BlobsRemoved,
	})
}

// removeAccount deletes what wipeAccount keeps of one account: its devices,
// its events and the account row, in one transaction, so a failure leaves the
// library whole and the delete can be run again. Anything that arrived while
// the wipe ran - a device enrolled, an event written - goes with it.
func removeAccount(app core.App, id string) error {
	err := app.RunInTransaction(func(tx core.App) error {
		for _, table := range []string{collDevices, collEvents, collEntries, collBlobs} {
			if _, err := tx.DB().Delete(table, dbx.HashExp{"account": id}).Execute(); err != nil {
				return err
			}
		}
		_, err := tx.DB().Delete(collAccounts, dbx.HashExp{"id": id}).Execute()
		return err
	})
	if err != nil {
		app.Logger().Error("could not remove the library", "account", id, "error", err)
	}
	return err
}

// removeAllAccounts deletes what the per-account wipe keeps: devices, events
// and the accounts, and again every entry and picture row whatever account it
// names, so that a run with no accounts left still repairs a leftover. Then the pictures' directory. The rows go in one
// transaction, so a failure leaves the accounts as they were and the wipe can
// be run again.
func removeAllAccounts(app core.App) error {
	err := app.RunInTransaction(func(tx core.App) error {
		// The unspent server codes too: after this the server is empty, and
		// the next library comes from a new code. Card 1199.
		for _, table := range []string{collDevices, collEvents, collAccounts, collEntries, collBlobs, collInvites} {
			if _, err := tx.DB().Delete(table, dbx.NewExp("1=1")).Execute(); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		app.Logger().Error("could not remove the accounts", "error", err)
		return err
	}
	if err := os.RemoveAll(blobsDir(app)); err != nil {
		app.Logger().Error("could not remove the pictures", "error", err)
		return err
	}
	return nil
}

// handleOperatorWipeProgress is what the page polls while a wipe runs, and
// asks on load, so a reload halfway picks the bar up again. Counts only:
// nothing about what the libraries hold.
func handleOperatorWipeProgress(e *core.RequestEvent) error {
	noStore(e)
	if plainHTTP(e) {
		return e.NotFoundError("", nil)
	}
	if ok, err := operatorOK(e); !ok {
		return err
	}
	return e.JSON(http.StatusOK, operatorWipeNow())
}
