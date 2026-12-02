package main

import (
	"crypto/rand"
	"encoding/base64"

	"github.com/pocketbase/dbx"
	"github.com/pocketbase/pocketbase/core"
)

// The server's entire view of the world.
//
// It knows account ids, device tokens, sequence numbers and ciphertext. It
// does not know what any of it means, and cannot: everything of substance is
// encrypted before it arrives. Billing identity lives in a separate table
// outside the sync path, so the sync path never needs to know who anyone is.
const (
	collAccounts = "accounts"
	collServer   = "server"
	collEntries  = "log_entries"
	collBlobs    = "blobs"
	collDevices  = "devices"
)

// ensureSchema creates the collections on first run.
//
// Written in Go rather than as migrations-by-dashboard because the server is
// meant to be a single binary someone self-hosts without ever opening an admin
// UI.
func ensureSchema(app core.App) error {
	if err := ensureAccounts(app); err != nil {
		return err
	}
	if err := ensureEntries(app); err != nil {
		return err
	}
	if err := ensureBlobs(app); err != nil {
		return err
	}
	if err := ensureDevices(app); err != nil {
		return err
	}
	if err := ensureEvents(app); err != nil {
		return err
	}
	if err := ensureInvites(app); err != nil {
		return err
	}
	if err := ensureInstanceId(app); err != nil {
		return err
	}
	return lockDownBuiltins(app)
}

// A name for this database that no other database shares.
//
// `/instance` used to answer with PocketBase's `Meta.AppName`, which nothing
// here ever sets — so every sync server in existence introduced itself as
// "Acme". That is the default, and it made the endpoint unable to do the one
// job it exists for: telling a client that it is talking to a *different*
// server rather than to its own with everything deleted. Recreate the
// database, restore somebody else's, point at a colleague's machine, and the
// client saw the same identity and carried on — collecting 401s it had no way
// to explain, because as far as it knew nothing had changed.
//
// Generated once, stored, and never derived from anything an operator can
// edit. The display name stays theirs to set; this is not a name, it is an
// identity, in the same way a device token is not a label.
func ensureInstanceId(app core.App) error {
	if existing, err := app.FindCollectionByNameOrId(collServer); err == nil {
		records := []*core.Record{}
		if err := app.RecordQuery(collServer).Limit(1).All(&records); err != nil {
			return err
		}
		if len(records) > 0 && records[0].GetString("instance") != "" {
			return nil
		}
		return writeInstanceId(app, existing)
	}

	c := core.NewBaseCollection(collServer)
	c.Fields.Add(&core.TextField{Name: "instance", Required: true, Max: 100})
	if err := app.Save(c); err != nil {
		return err
	}
	return writeInstanceId(app, c)
}

func writeInstanceId(app core.App, collection *core.Collection) error {
	id, err := newToken()
	if err != nil {
		return err
	}
	record := core.NewRecord(collection)
	record.Set("instance", id)
	return app.Save(record)
}

// instanceId is what /instance answers with. Empty only if the row is somehow
// missing, which the handler treats as a server that cannot identify itself.
func instanceId(app core.App) string {
	records := []*core.Record{}
	if err := app.RecordQuery(collServer).Limit(1).All(&records); err != nil {
		return ""
	}
	if len(records) == 0 {
		return ""
	}
	return records[0].GetString("instance")
}

// The storage ceiling, in bytes. Zero — the default for every account this
// server creates — means no ceiling at all. See quota.go for why that is the
// default and why it stays one.
func quotaField() *core.NumberField {
	return &core.NumberField{Name: "quota_bytes", Required: false}
}

// What a device must show to join by typed code: SHA-256 of the proof the
// recovery code derives, base64. Never the code, and never anything that opens
// the wrapped master key — see provision.go.
//
// Empty on every account made before this existed, and on every account whose
// owner has not made a recovery code. joinDevice refuses an empty one rather
// than matching all of them.
func joinVerifierField() *core.TextField {
	return &core.TextField{Name: "join_verifier", Max: 100}
}

// Which log this is, as opposed to how far along it is. Card 1217.
//
// A wiped library starts counting from 1 again under the same library id on
// the same server, so a device that was at entry 100,685 of the old log sees
// nothing wrong once the new one grows past that number, and carries on from
// there. The head alone cannot tell two logs apart; this can, because every
// path that empties a log replaces it (wipeAccount) and every new account is
// given one (createAccount).
func logIDField() *core.TextField {
	return &core.TextField{Name: "log_id", Max: 100}
}

// newLogID is 16 random bytes, base64url without padding: enough that two
// logs never share one, and short enough to sit beside the head in every
// answer without anyone minding.
func newLogID() (string, error) {
	buf := make([]byte, 16)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(buf), nil
}

// fillLogIDs gives every account without a log id a fresh one. It runs on
// every boot, which is how accounts made before the field existed get theirs;
// a device seeing a log id for the first time has nothing to compare it with,
// so a fresh one is as good as any. Repeating it touches nothing.
func fillLogIDs(app core.App) error {
	records, err := app.FindAllRecords(collAccounts, dbx.HashExp{"log_id": ""})
	if err != nil {
		return err
	}
	return app.RunInTransaction(func(tx core.App) error {
		for _, record := range records {
			id, err := newLogID()
			if err != nil {
				return err
			}
			record.Set("log_id", id)
			if err := tx.Save(record); err != nil {
				return err
			}
		}
		return nil
	})
}

func ensureAccounts(app core.App) error {
	if err := ensureAccountFields(app); err != nil {
		return err
	}
	return fillLogIDs(app)
}

func ensureAccountFields(app core.App) error {
	if existing, err := app.FindCollectionByNameOrId(collAccounts); err == nil {
		// A server that predates quotas has every other field already. Adding
		// the missing one here is what upgrades an existing deployment: the
		// alternative is a migration to run by hand, on servers whose owners
		// did not ask for a ceiling and will not be expecting a chore.
		//
		// Every missing field in one pass, and one save. Returning after the
		// first one meant a server old enough to be missing two of them got
		// the second only on its next boot — a route answering 500 for a day
		// with nothing anywhere to say why.
		changed := false
		if existing.Fields.GetByName("quota_bytes") == nil {
			existing.Fields.Add(quotaField())
			changed = true
		}
		if existing.Fields.GetByName("join_verifier") == nil {
			existing.Fields.Add(joinVerifierField())
			// Added with the field rather than beside it: the two arrive
			// together on every path, so a collection holding one and not the
			// other cannot happen. Not unique — every account that predates
			// this holds the same empty string, and a unique index over them
			// refuses to save at all.
			existing.AddIndex("idx_accounts_join", false, "join_verifier", "")
			changed = true
		}
		if existing.Fields.GetByName("log_id") == nil {
			existing.Fields.Add(logIDField())
			changed = true
		}
		if !changed {
			return nil
		}
		return app.Save(existing)
	}

	c := core.NewBaseCollection(collAccounts)
	// The counter that makes seq gap-free. It is a column on a row we update
	// inside the same transaction as the insert, never an identity column —
	// see append.go for why that distinction is the whole design.
	c.Fields.Add(&core.NumberField{Name: "seq", Required: false})
	// Opaque. Set at pairing time; the server never derives meaning from it.
	c.Fields.Add(&core.TextField{Name: "label", Max: 200})

	// The deletion receipt. No user content — just enough for another device
	// to be told "deleted from your desktop on 20 July" instead of being left
	// to guess why its log is empty.
	c.Fields.Add(&core.TextField{Name: "deleted_at", Max: 40})
	c.Fields.Add(&core.TextField{Name: "deleted_by", Max: 200})
	c.Fields.Add(&core.BoolField{Name: "deleted_replacement"})

	c.Fields.Add(quotaField())
	c.Fields.Add(joinVerifierField())
	c.Fields.Add(logIDField())
	c.AddIndex("idx_accounts_join", false, "join_verifier", "")

	// No collection rules: every route is a Go handler that checks the device
	// token itself. Rules are evaluated per record and cannot express "this
	// counter must move in the same transaction as that insert".
	return app.Save(c)
}

func ensureEntries(app core.App) error {
	if _, err := app.FindCollectionByNameOrId(collEntries); err == nil {
		return nil
	}

	c := core.NewBaseCollection(collEntries)
	c.Fields.Add(&core.TextField{Name: "account", Required: true, Max: 100})
	c.Fields.Add(&core.NumberField{Name: "seq", Required: true})
	// Base64 ciphertext. The server has no key and no opinion about it.
	c.Fields.Add(&core.TextField{Name: "payload", Required: true, Max: 2000000})
	c.Fields.Add(&core.TextField{Name: "device", Max: 100})

	c.AddIndex("idx_entries_account_seq", true, "account, seq", "")
	return app.Save(c)
}

// The bytes the blob's file holds. See blobfiles.go for why that is the
// length of the payload as it arrived, and the same number the payload column
// used to give.
func blobSizeField() *core.NumberField {
	return &core.NumberField{Name: "size", Required: false}
}

// Empty on every blob written since card 1191, which keeps its bytes in a
// file. It stays for the rows the move to files has not reached, and for any
// whose name cannot be a file name.
func blobPayloadField() *core.TextField {
	return &core.TextField{Name: "payload", Max: maxBlobBytes}
}

func ensureBlobs(app core.App) error {
	if existing, err := app.FindCollectionByNameOrId(collBlobs); err == nil {
		// The upgrade from pictures in rows: a size, and a payload no longer
		// required. Both in one save, for the reason ensureAccounts gives.
		changed := false
		if existing.Fields.GetByName("size") == nil {
			existing.Fields.Add(blobSizeField())
			changed = true
		}
		if payload, ok := existing.Fields.GetByName("payload").(*core.TextField); ok && payload.Required {
			payload.Required = false
			changed = true
		}
		if !changed {
			return nil
		}
		return app.Save(existing)
	}

	c := core.NewBaseCollection(collBlobs)
	c.Fields.Add(&core.TextField{Name: "account", Required: true, Max: 100})
	// The HMAC name from the client. Content-addressed, so re-uploading the
	// same blob is idempotent and two of the user's devices converge on one
	// copy — while the server still cannot tell whether two *accounts* hold
	// the same file.
	c.Fields.Add(&core.TextField{Name: "name", Required: true, Max: 200})
	c.Fields.Add(blobPayloadField())
	c.Fields.Add(blobSizeField())

	c.AddIndex("idx_blobs_account_name", true, "account, name", "")
	return app.Save(c)
}

// When this device last presented its token, to the minute. See seen.go for
// why it is only to the minute, and why an empty value is normal rather than
// an error.
func lastSeenField() *core.TextField {
	return &core.TextField{Name: "last_seen", Max: 40}
}

// Which build of the app the device last said it was, card 1004: already in
// the form the operator reads. See clientLabel.
func clientField() *core.TextField {
	return &core.TextField{Name: "client", Max: 200}
}

// Who enrolled the device: a device id, "operator", or empty.
func enrolledByField() *core.TextField {
	return &core.TextField{Name: "enrolled_by", Max: 100}
}

func ensureDevices(app core.App) error {
	if existing, err := app.FindCollectionByNameOrId(collDevices); err == nil {
		// Added to a collection that already exists, for the same reason
		// quota_bytes is: an upgrade must not need its owner to run anything.
		if existing.Fields.GetByName("last_seen") == nil {
			existing.Fields.Add(lastSeenField())
			if err := app.Save(existing); err != nil {
				return err
			}
		}
		if existing.Fields.GetByName("client") == nil {
			existing.Fields.Add(clientField())
			if err := app.Save(existing); err != nil {
				return err
			}
		}
		if existing.Fields.GetByName("enrolled_by") == nil {
			existing.Fields.Add(enrolledByField())
			if err := app.Save(existing); err != nil {
				return err
			}
		}
		return rehashTokens(app)
	}

	c := core.NewBaseCollection(collDevices)
	c.Fields.Add(&core.TextField{Name: "account", Required: true, Max: 100})
	// The token's SHA-256 in hex, never the token: see hashToken. The name is
	// the one it had when it held the token itself, kept so that an upgrade
	// changes values and not the schema.
	c.Fields.Add(&core.TextField{Name: "token", Required: true, Max: 200})
	c.Fields.Add(&core.TextField{Name: "label", Max: 200})
	// Revocation is nominal: dropping the token stops this device syncing.
	// Whatever it already downloaded stays readable, because it still holds
	// its own copy of the master key. Nothing here can change that.
	c.Fields.Add(&core.BoolField{Name: "revoked"})

	c.Fields.Add(lastSeenField())
	c.Fields.Add(clientField())
	c.Fields.Add(enrolledByField())

	c.AddIndex("idx_devices_token", true, "token", "")
	return app.Save(c)
}

// rehashTokens replaces every token stored as it was issued with its hash.
// Card 714.
//
// A database written before tokens were hashed holds them in the clear, and
// the devices holding them must go on syncing without being paired again. So
// each boot hashes whatever is not a hash yet, and the token a device presents
// hashes to the same value it always would have. Repeating it is harmless —
// looksHashed is why — so there is no flag to say it has been done.
//
// One transaction, so the collection is never half one thing and half the
// other. It holds a row per device, so reading all of it is no cost worth
// avoiding.
func rehashTokens(app core.App) error {
	records, err := app.FindAllRecords(collDevices)
	if err != nil {
		return err
	}
	return app.RunInTransaction(func(tx core.App) error {
		for _, record := range records {
			stored := record.GetString("token")
			if looksHashed(stored) {
				continue
			}
			record.Set("token", hashToken(stored))
			if err := tx.Save(record); err != nil {
				return err
			}
		}
		return nil
	})
}
