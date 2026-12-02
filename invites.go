package main

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"strings"
	"time"

	"github.com/pocketbase/dbx"
	"github.com/pocketbase/pocketbase/core"
)

// One-time server codes. Card 1199.
//
// An empty server used to give its first library to whoever asked first, and
// the window's *Create first device* made a library before any device had
// asked for one. Now the window or the page issues a code, and a device
// spends it on POST /accounts to make its library and be paired to it in the
// same step. The code carries an address, a fingerprint and itself: never a
// token, never a key, and never the page's password.
//
// It is a secret for its fifteen minutes, so the table holds its SHA-256 and
// nothing here logs it, traces it or counts it in /metrics.

const collInvites = "invites"

// Crockford's base32: no I, L, O or U, so nothing read off a screen is
// ambiguous. Eight of them are forty bits, which ten tries per address per
// ten minutes, for fifteen minutes, does not come near.
const crockford = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

const inviteLife = 15 * time.Minute

// Ten failed codes per address in ten minutes. Behind a reverse proxy without
// trusted proxy headers the address is the proxy's, so bad codes from anyone
// lock everybody out for those ten minutes; RUNNING.md says so.
var inviteFailures = newRateLimit(10, 10*time.Minute)

// What every refused spend is told, whatever the reason: no code, a wrong one,
// a used one or an expired one, on an empty server or a full one.
var codeRequired = map[string]string{"error": "code_required"}

var errNoInvite = errors.New("no such code")

// A name past the column's limit, found once the code is known to be good.
var errLabelTooLong = errors.New("that label is too long")

// inviteSender is who the failures are counted against: the address, or on
// IPv6 its /64, which one household or one host is commonly handed whole.
func inviteSender(ip string) string {
	parsed := net.ParseIP(ip)
	if parsed == nil || parsed.To4() != nil {
		return ip
	}
	return parsed.Mask(net.CIDRMask(64, 128)).String()
}

func ensureInvites(app core.App) error {
	if _, err := app.FindCollectionByNameOrId(collInvites); err == nil {
		return nil
	}
	c := core.NewBaseCollection(collInvites)
	c.Fields.Add(&core.TextField{Name: "hash", Required: true, Max: 64})
	c.Fields.Add(&core.TextField{Name: "expires_at", Required: true, Max: 40})
	c.Fields.Add(&core.TextField{Name: "used_at", Max: 40})
	return app.Save(c)
}

func inviteHash(code string) string {
	sum := sha256.Sum256([]byte(code))
	return hex.EncodeToString(sum[:])
}

// normalInvite turns what somebody typed into the code as issued: upper case,
// without the hyphen or spaces it is shown with, and with the letters
// Crockford reads as digits read as those digits.
func normalInvite(raw string) string {
	return strings.NewReplacer("-", "", " ", "", "O", "0", "I", "1", "L", "1").
		Replace(strings.ToUpper(raw))
}

func newInviteCode() (string, error) {
	random := make([]byte, 8)
	if _, err := rand.Read(random); err != nil {
		return "", err
	}
	// 256 is a multiple of 32, so taking the low five bits is unbiased.
	code := make([]byte, len(random))
	for i, b := range random {
		code[i] = crockford[b&31]
	}
	return string(code), nil
}

// The code's QR, field for field and in this order: a renamed field is a phone
// that refuses to scan. The window builds the same thing with the address the
// person picks (console/lib/screens/pairing.dart).
func invitePayload(server, code, fingerprint string) string {
	out, _ := json.Marshal(struct {
		Version     int    `json:"version"`
		Server      string `json:"server"`
		Invite      string `json:"invite"`
		Fingerprint string `json:"server_fingerprint,omitempty"`
	}{3, server, code, fingerprint})
	return string(out)
}

type inviteResponse struct {
	Code        string `json:"code"`
	ExpiresAt   string `json:"expires_at"`
	Payload     string `json:"payload"`
	QRSVG       string `json:"qr_svg"`
	Fingerprint string `json:"fingerprint,omitempty"`
}

// handleIssueInvite is *Connect a library*, on both screens. Issuing
// another does not cancel the ones before it.
func handleIssueInvite(e *core.RequestEvent) error {
	noStore(e)
	if plainHTTP(e) {
		return e.NotFoundError("", nil)
	}
	if ok, err := operatorOK(e); !ok {
		return err
	}
	// The whole-server wipe deletes unspent codes, so one issued meanwhile
	// could vanish; deleting one library leaves them be.
	if progress := operatorWipeNow(); progress.Running && progress.Library == "" {
		return wipeInProgress(e)
	}
	fingerprint, err := pairingFingerprint(e)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "unavailable"})
	}
	code, err := newInviteCode()
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "unavailable"})
	}
	expires := time.Now().Add(inviteLife).UTC().Format(time.RFC3339)
	invites, err := e.App.FindCollectionByNameOrId(collInvites)
	if err == nil {
		record := core.NewRecord(invites)
		record.Set("hash", inviteHash(code))
		record.Set("expires_at", expires)
		err = e.App.Save(record)
	}
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "could not make a code"})
	}
	payload := invitePayload(pairingServerURL(e), code, fingerprint)
	svg, err := qrSVG(payload)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "could not draw the code"})
	}
	return e.JSON(http.StatusOK, inviteResponse{
		Code:        code,
		ExpiresAt:   expires,
		Payload:     payload,
		QRSVG:       svg,
		Fingerprint: fingerprint,
	})
}

// handleCancelInvites is the server codes' half of *Cancel unused codes*: every
// code not spent yet stops working.
func handleCancelInvites(e *core.RequestEvent) error {
	noStore(e)
	if plainHTTP(e) {
		return e.NotFoundError("", nil)
	}
	if ok, err := operatorOK(e); !ok {
		return err
	}
	if _, err := e.App.DB().Delete(collInvites, dbx.HashExp{"used_at": ""}).Execute(); err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{"error": "could not cancel"})
	}
	return e.JSON(http.StatusOK, map[string]bool{"ok": true})
}

// spendInvite makes the library a code was issued for, and its first device,
// and marks the code used, in one transaction. The names are checked only once
// the code is known to be good, so every stranger with a bad code is told the
// same thing whatever else they sent.
//
// Every live code's hash is compared in constant time, rather than the one
// asked for looked up by an index, so how long a refusal takes says nothing
// about how close a guess was. ponytail: a scan of the unspent codes; there
// are a handful at most, and the sweep keeps it so.
func spendInvite(app core.App, raw, rawLibrary, rawLabel string) (*Device, error) {
	want := []byte(inviteHash(normalInvite(raw)))
	var device *Device
	err := app.RunInTransaction(func(tx core.App) error {
		now := time.Now().UTC().Format(time.RFC3339)
		var rows []struct {
			ID   string `db:"id"`
			Hash string `db:"hash"`
		}
		err := tx.DB().Select("id", "hash").From(collInvites).
			Where(dbx.HashExp{"used_at": ""}).
			AndWhere(dbx.NewExp("expires_at > {:now}", dbx.Params{"now": now})).
			All(&rows)
		if err != nil {
			return err
		}
		id := ""
		for _, row := range rows {
			if subtle.ConstantTimeCompare([]byte(row.Hash), want) == 1 {
				id = row.ID
			}
		}
		if id == "" {
			return errNoInvite
		}
		library, okLibrary := trimLabel(rawLibrary)
		label, okLabel := trimLabel(rawLabel)
		if !okLibrary || !okLabel {
			return errLabelTooLong
		}
		if label == "" {
			label = "A new device"
		}
		// Only where it is still unspent, so two devices spending one code at
		// once make one library between them.
		result, err := tx.DB().Update(collInvites, dbx.Params{"used_at": now},
			dbx.HashExp{"id": id, "used_at": ""}).Execute()
		if err != nil {
			return err
		}
		if n, err := result.RowsAffected(); err != nil || n != 1 {
			return errNoInvite
		}
		device, err = createAccount(tx, library, label)
		return err
	})
	return device, err
}

// countInvites is how many codes could still be spent, for the line under the
// device list.
func countInvites(app core.App) (int64, error) {
	return app.CountRecords(collInvites, dbx.HashExp{"used_at": ""},
		dbx.NewExp("expires_at > {:now}", dbx.Params{"now": time.Now().UTC().Format(time.RFC3339)}))
}

// sweepInvites deletes the used and the expired, which can never be spent.
func sweepInvites(app core.App) {
	now := time.Now().UTC().Format(time.RFC3339)
	_, err := app.DB().Delete(collInvites, dbx.Or(
		dbx.NewExp("used_at != ''"),
		dbx.NewExp("expires_at <= {:now}", dbx.Params{"now": now}),
	)).Execute()
	if err != nil {
		app.Logger().Error("could not sweep the server codes", "error", err)
	}
}

// startInviteSweep sweeps now and every day after.
func startInviteSweep(app core.App) {
	sweepInvites(app)
	app.Cron().MustAdd("summareader_invite_sweep", "@daily", func() { sweepInvites(app) })
}
