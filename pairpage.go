package main

import (
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"

	"github.com/pocketbase/pocketbase/core"
	qrcode "github.com/skip2/go-qrcode"
)

// Pairing from a browser, for a server with no desktop console beside it — a
// pod in Kubernetes, a box in a cupboard. The page draws the same code the
// console draws (console/lib/src/pairing.dart is the contract), behind the
// operator token, which the page asks for as a password.
//
// The page itself is not behind the token: it holds nothing until the
// password is typed, and keeps that in a JS variable, never in storage. It is
// still off when no token is set, like every operator route.

//go:embed pairpage.html
var pairPage string

// Nothing on the page or behind it may come from anywhere else, or sit in a
// cache: what it shows is a live device token.
func noStore(e *core.RequestEvent) {
	e.Response.Header().Set("Cache-Control", "no-store")
}

// Under --insecure-http the operator token would cross the LAN in clear, so
// these routes answer as if absent unless the request came over TLS.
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

func handlePairPage(e *core.RequestEvent) error {
	if operatorToken() == "" || plainHTTP(e) {
		return e.NotFoundError("", nil)
	}
	noStore(e)
	// Inline style and script only; fetches to this server only. The QR is an
	// inline SVG for the same reason.
	e.Response.Header().Set("Content-Security-Policy",
		"default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
	return e.HTML(http.StatusOK, pairPage)
}

// The page's first question after the password: which button to show, and the
// fingerprint to compare with the server log before trusting anything.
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

type pairingResponse struct {
	First       bool   `json:"first"`
	Server      string `json:"server"`
	Payload     string `json:"payload"`
	QRSVG       string `json:"qr_svg"`
	Fingerprint string `json:"fingerprint,omitempty"`
}

var errSeveralLibraries = errors.New("several libraries")

// One route for both buttons, where the spec named two (first-device and
// enroll): no library → make it, one → a token into it, more → refuse, so a
// second library can never be made from here.
func handlePairingCode(e *core.RequestEvent) error {
	noStore(e)
	if plainHTTP(e) {
		return e.NotFoundError("", nil)
	}
	if ok, err := operatorOK(e); !ok {
		return err
	}

	var body struct {
		Label string `json:"label"`
	}
	_ = e.BindBody(&body)
	label := strings.TrimSpace(body.Label)
	if label == "" {
		label = "A new device"
	}

	var device *Device
	first := false
	// Count and create in one transaction, so two browsers pressing *Create
	// first device* at once make one library and enrol into it, not two.
	err := e.App.RunInTransaction(func(tx core.App) error {
		accounts := []*core.Record{}
		if err := tx.RecordQuery(collAccounts).Limit(2).All(&accounts); err != nil {
			return err
		}
		var err error
		switch len(accounts) {
		case 0:
			first = true
			device, err = createAccount(tx, "My library", label)
		case 1:
			var free string
			if free, err = freeLabel(tx, accounts[0].Id, label); err == nil {
				// Told to the devices, as handleOperatorEnroll does. Card 715.
				device, err = enrollAndTell(tx, accounts[0].Id, free, eventEnrolled, "operator")
			}
		default:
			err = errSeveralLibraries
		}
		return err
	})
	if errors.Is(err, errSeveralLibraries) {
		return e.JSON(http.StatusConflict, map[string]string{
			"error": "more than one library here — use the console",
		})
	}
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "could not pair"})
	}

	fingerprint, err := pairingFingerprint(e)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "unavailable"})
	}
	server := pairingServerURL(e)
	payload := pairingPayload(server, device.Token, fingerprint)
	svg, err := qrSVG(payload)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "could not draw the code"})
	}
	return e.JSON(http.StatusOK, pairingResponse{
		First:       first,
		Server:      server,
		Payload:     payload,
		QRSVG:       svg,
		Fingerprint: fingerprint,
	})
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

// The console's payload, field for field and in its order: a renamed field is
// a phone that refuses to scan. See console/lib/src/pairing.dart.
func pairingPayload(server, token, fingerprint string) string {
	out, _ := json.Marshal(struct {
		Version     int    `json:"version"`
		Server      string `json:"server"`
		DeviceToken string `json:"device_token"`
		Fingerprint string `json:"server_fingerprint,omitempty"`
	}{2, server, token, fingerprint})
	return string(out)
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

// The console's device list, for the page: the same rows /overview
// gives, on the operator token rather than the metrics one, because this page
// renames and removes and the metrics token is meant to be handed to a
// dashboard.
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
	return e.JSON(http.StatusOK, map[string]any{"devices": out.Devices})
}

// Who emptied the library, as the receipt and the devices' notice name it.
const operatorWipeName = "the server page"

type operatorWipeRequest struct {
	Confirm string `json:"confirm"`
}

// handleOperatorWipe empties every library on the server, from the page.
//
// The same wipe a device asks for, so the devices read it the same way: they
// stay paired, each is told the library was emptied and by whom, and each
// one that still syncs uploads what it holds again, since its stored cursor is
// now past the log's end. That makes this a way to start the server's copy
// over, not a way to make the data go away while devices still have it.
//
// "confirm": "delete" is required as well as the token, so that nothing but a
// person who read the page's warning sends it.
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
	accounts := []*core.Record{}
	if err := e.App.RecordQuery(collAccounts).All(&accounts); err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "unavailable"})
	}
	total := map[string]int{"entries_removed": 0, "blobs_removed": 0}
	for _, account := range accounts {
		result, err := wipeAccount(e.App, account.Id, operatorWipeName, false)
		if result != nil {
			total["entries_removed"] += result.EntriesRemoved
			total["blobs_removed"] += result.BlobsRemoved
		}
		if err != nil {
			e.App.Logger().Error("could not wipe", "account", account.Id, "error", err)
			return e.JSON(http.StatusInternalServerError, map[string]any{
				"error": "could not delete everything", "result": total,
			})
		}
		if err := recordEvent(e.App, account.Id, eventWiped, "", operatorWipeName, "operator"); err != nil {
			e.App.Logger().Error("could not record a wipe", "error", err)
		}
	}
	e.App.Logger().Warn("library emptied from the server page",
		"entries", total["entries_removed"], "blobs", total["blobs_removed"])
	return e.JSON(http.StatusOK, total)
}
