package main

import (
	"database/sql"
	"errors"
	"fmt"
	"os"

	"github.com/pocketbase/dbx"
	"github.com/pocketbase/pocketbase/core"
)

// ErrNoAccount is returned when the token does not resolve.
var ErrNoAccount = errors.New("unknown or revoked device")

// ErrLookupFailed is returned when a lookup could not be made at all: the
// database was busy, the query timed out, the collection was not where the
// schema says it is. It covers the token and the account alike — what failed
// is named where it is wrapped.
//
// It is deliberately not ErrNoAccount. The two used to be one error, so a
// server that could not read its own table answered a perfectly valid device
// with "unknown or revoked device" — and the device, having no way to tell
// that from a revocation, asked its owner to set it up again. A fault on this
// side of the wire is ours to report as ours.
var ErrLookupFailed = errors.New("lookup failed")

// ErrWipeRunning is returned for an upload to a library being emptied.
var ErrWipeRunning = errors.New("this library is being emptied")

// ErrBatchTooLarge is returned when a batch asks for more than maxBatch.
var ErrBatchTooLarge = errors.New("batch too large")

// ErrLabelTaken is returned when another device on the account already
// answers to the name being asked for.
var ErrLabelTaken = errors.New("that name is already used on this library")

// appendEntry writes one log entry and returns its sequence number.
//
// # Why this is a Go hook and not a collection rule
//
// The contract is: seq is strictly monotonic per account, gap-free, and
// visible to a reader only after commit.
//
// A bare auto-increment column cannot provide it. Identity values are assigned
// at INSERT, not at COMMIT. With two devices appending at once, a reader can
// observe seq 5 while seq 4 is still in flight, advance its cursor past 4, and
// never see entry 4 again. Nothing errors. The entry is simply gone from that
// device's view forever, and only under concurrency — which is to say, only in
// production and never in a test written by hand.
//
// The fix is a counter row bumped inside the same transaction as the insert.
// Both become visible at the same commit, so a reader can never see a gap.
// It serializes appends per account, which costs nothing when an account has
// three devices.
func appendEntry(app core.App, accountID, deviceID, payload string) (int64, error) {
	var seq int64

	err := app.RunInTransaction(func(tx core.App) error {
		account, err := tx.FindRecordById(collAccounts, accountID)
		if err != nil {
			return fmt.Errorf("account: %w", err)
		}

		// Inside the transaction, so two devices filling the last of an
		// account's room cannot both be told there was space. Costs nothing
		// when no ceiling is set, which is every self-hosted account.
		if err := checkQuota(tx, accountID, len(payload)); err != nil {
			return err
		}

		// Read-modify-write inside the transaction. SQLite's single writer
		// makes this a genuine serialization point rather than a race.
		seq = int64(account.GetInt("seq")) + 1
		account.Set("seq", seq)
		if err := tx.Save(account); err != nil {
			return fmt.Errorf("counter: %w", err)
		}

		collection, err := tx.FindCollectionByNameOrId(collEntries)
		if err != nil {
			return err
		}

		entry := core.NewRecord(collection)
		entry.Set("account", accountID)
		entry.Set("seq", seq)
		entry.Set("payload", payload)
		entry.Set("device", deviceID)

		// The unique index on (account, seq) is the belt to this braces: if
		// the counter were ever wrong, this fails loudly instead of silently
		// duplicating a sequence number.
		return tx.Save(entry)
	})

	if err != nil {
		return 0, err
	}
	return seq, nil
}

// maxBatch is how many entries one request may carry.
//
// A ceiling, not a tuning knob: the whole batch is held in memory, encoded in
// one JSON body and written in one transaction that blocks every other
// writer for the account. 500 sealed records is a few megabytes and a few
// milliseconds; a client asking to send its entire library in one request
// would be a long write lock and an easy way to exhaust memory from outside.
const maxBatch = 500

// appendBatch writes many entries in one transaction and returns the last
// sequence number.
//
// All or nothing, and that is the point. The client marks records as sent
// only after the call returns, so a partial write would leave it believing
// records went that did not — or resending ones that did, which the log
// cannot deduplicate. One transaction also means one commit rather than one
// per record.
//
// The counter is bumped once for the whole batch rather than per entry: the
// gap-free guarantee comes from the counter and the insert becoming visible
// at the same commit, and a batch is one commit.
func appendBatch(app core.App, accountID, deviceID string, payloads []string) (int64, error) {
	if len(payloads) == 0 {
		return 0, errors.New("nothing to append")
	}
	if len(payloads) > maxBatch {
		return 0, ErrBatchTooLarge
	}

	var last int64

	err := app.RunInTransaction(func(tx core.App) error {
		account, err := tx.FindRecordById(collAccounts, accountID)
		if err != nil {
			return fmt.Errorf("account: %w", err)
		}

		// Charged for the whole batch at once, so a batch cannot slip past a
		// ceiling that each of its records individually would have hit.
		size := 0
		for _, payload := range payloads {
			size += len(payload)
		}
		if err := checkQuota(tx, accountID, size); err != nil {
			return err
		}

		collection, err := tx.FindCollectionByNameOrId(collEntries)
		if err != nil {
			return err
		}

		seq := int64(account.GetInt("seq"))
		for _, payload := range payloads {
			seq++
			entry := core.NewRecord(collection)
			entry.Set("account", accountID)
			entry.Set("seq", seq)
			entry.Set("payload", payload)
			entry.Set("device", deviceID)
			if err := tx.Save(entry); err != nil {
				return err
			}
		}

		account.Set("seq", seq)
		if err := tx.Save(account); err != nil {
			return fmt.Errorf("counter: %w", err)
		}
		last = seq
		return nil
	})

	if err != nil {
		return 0, err
	}
	return last, nil
}

// LogEntry is what a reader gets back. Deliberately four fields: anything more
// would be the server understanding the data.
type LogEntry struct {
	Seq     int64  `json:"seq"`
	Payload string `json:"payload"`
	Device  string `json:"device"`
}

// readFrom returns entries strictly after the given seq, in order.
//
// Exclusive on purpose: a client stores "the last seq I have" and asks for
// what follows. Inclusive would re-deliver the last entry on every poll.
func readFrom(app core.App, accountID string, after int64, limit int) ([]LogEntry, error) {
	if limit <= 0 || limit > 1000 {
		limit = 500
	}

	records := []*core.Record{}
	err := app.RecordQuery(collEntries).
		AndWhere(dbx.HashExp{"account": accountID}).
		AndWhere(dbx.NewExp("seq > {:after}", dbx.Params{"after": after})).
		OrderBy("seq ASC").
		Limit(int64(limit)).
		All(&records)
	if err != nil {
		return nil, err
	}

	entries := make([]LogEntry, 0, len(records))
	for _, record := range records {
		entries = append(entries, LogEntry{
			Seq:     int64(record.GetInt("seq")),
			Payload: record.GetString("payload"),
			Device:  record.GetString("device"),
		})
	}
	return entries, nil
}

// headSeq is the highest entry that actually exists, or 0 for an empty log.
//
// Not the account counter, which is what this used to report. The counter is
// the *next* number to hand out and it never goes down — so a log emptied
// out of band (a superuser deleting rows, a restore from before the entries
// existed) still announced a head of 1426, and every client concluded there
// was nothing new and that everything it held had already been sent. Sync
// completed instantly and moved nothing, which is the worst way to be wrong.
//
// The counter stays the source of new sequence numbers. This is only the
// answer to "what is there", and those are different questions.
func headSeq(app core.App, accountID string) (int64, error) {
	var result struct {
		Head int64 `db:"head"`
	}
	err := app.DB().
		Select("COALESCE(MAX(seq), 0) AS head").
		From(collEntries).
		Where(dbx.HashExp{"account": accountID}).
		One(&result)
	if err != nil {
		return 0, err
	}
	return result.Head, nil
}

// putBlob stores content-addressed bytes. Idempotent: the name is derived from
// the content, so re-uploading is a no-op rather than a duplicate.
//
// The bytes go to a file before the row is written; see blobfiles.go for the
// order and why it is that one.
func putBlob(app core.App, accountID, name, payload string) error {
	return putBlobs(app, accountID, []blobUpload{{name, payload}})
}

// One picture of a batch.
type blobUpload struct {
	Name    string `json:"name"`
	Payload string `json:"payload"`
}

// maxBlobBatch is how many pictures one request may carry. Their payloads
// together may not pass maxBlobBytes either, so a batch is never more in
// memory than the largest single picture already was.
const maxBlobBatch = 100

// putBlobs stores many blobs: their files first, all synced, and then their
// rows in one transaction. Card 1223.
//
// All or nothing as far as the rows go, as appendBatch is: a batch refused or
// failed commits no row, so no row names a file that is not on the disk, and
// the device sends the batch again. Files written before the failure are left
// for the sweep, as a refused single upload leaves its own.
//
// Each blob is otherwise treated as putBlob always treated one: a name
// already stored is taken as stored and costs no room, and the quota is
// charged for the rest together, so a batch cannot slip past a ceiling that
// each of its pictures alone would have hit.
func putBlobs(app core.App, accountID string, blobs []blobUpload) error {
	if len(blobs) > maxBlobBatch {
		return ErrBatchTooLarge
	}
	total := 0
	for _, blob := range blobs {
		if !validBlobName(blob.Name) {
			return ErrBadBlobName
		}
		if len(blob.Payload) > maxBlobBytes {
			return fmt.Errorf("blob of %d bytes is over the limit", len(blob.Payload))
		}
		total += len(blob.Payload)
	}
	if total > maxBlobBytes {
		return ErrBatchTooLarge
	}

	// Asked once before the files are written as well as again inside the
	// transaction: a device sending its library again would otherwise rewrite
	// every picture the server already holds, only to be told it had one. A
	// name twice in one batch is one picture.
	fresh := make([]blobUpload, 0, len(blobs))
	seen := make(map[string]bool, len(blobs))
	size := 0
	for _, blob := range blobs {
		if seen[blob.Name] {
			continue
		}
		seen[blob.Name] = true
		if exists, err := blobRowExists(app, accountID, blob.Name); err == nil && exists {
			continue
		}
		fresh = append(fresh, blob)
		size += len(blob.Payload)
	}
	if len(fresh) == 0 {
		return nil
	}
	// And the ceiling, so that an upload refused for room is refused before
	// its files are written. Only a first look: the check in the transaction
	// below is the one that decides.
	if err := checkQuota(app, accountID, size); err != nil {
		return err
	}
	if err := writeBlobFiles(app, accountID, fresh); err != nil {
		return err
	}
	afterBlobFile()

	// One transaction, as appendEntry is, so parallel uploads under a ceiling
	// cannot each be told there is room the others are about to take. Card
	// 1031.
	err := app.RunInTransaction(func(tx core.App) error {
		insert := make([]blobUpload, 0, len(fresh))
		size := 0
		for _, blob := range fresh {
			existing, _ := tx.FindFirstRecordByFilter(
				collBlobs,
				"account = {:account} && name = {:name}",
				dbx.Params{"account": accountID, "name": blob.Name},
			)
			if existing != nil {
				continue
			}
			insert = append(insert, blob)
			size += len(blob.Payload)
		}
		if len(insert) == 0 {
			return nil
		}

		// A wipe of this account may have begun, or even finished, while the
		// files were being written. Begun, it is still running; finished, it
		// took the files with it. Either way a row inserted now would name a
		// file that is gone, so the upload is refused and the device sends it
		// again. Checked in the transaction, which holds the only writer: a
		// wipe that starts after this point deletes the rows this inserts, and
		// its files only after that.
		if wipeRunning(accountID) {
			return ErrWipeRunning
		}
		for _, blob := range insert {
			if _, err := os.Stat(blobPath(app, accountID, blob.Name)); err != nil {
				return ErrWipeRunning
			}
		}

		// After the dedup check: re-uploading what is already stored adds no
		// bytes, so a full account must still be allowed to do it. Refusing
		// there would break recovery-blob refresh for the account least able
		// to spare the room.
		if err := checkQuota(tx, accountID, size); err != nil {
			return err
		}

		collection, err := tx.FindCollectionByNameOrId(collBlobs)
		if err != nil {
			return err
		}
		for _, blob := range insert {
			record := core.NewRecord(collection)
			record.Set("account", accountID)
			record.Set("name", blob.Name)
			record.Set("size", len(blob.Payload))
			if err := tx.Save(record); err != nil {
				return err
			}
		}
		return nil
	})
	// A refused upload leaves its files for the sweep rather than removing
	// them here. Another upload of the same name may be waiting behind this
	// one for the writer, about to insert a row that names this very file,
	// and removing it would leave that row with nothing behind it. Its bytes
	// are not ours either (each upload seals with a fresh nonce), but either
	// copy opens to the same picture, so whichever is on disk will do.
	return err
}

// Called between the file and the row. The tests use it to start a wipe in
// that gap.
var afterBlobFile = func() {}

// getBlob reads a picture from its file, or from its row while the move to
// files has not reached it yet.
func getBlob(app core.App, accountID, name string) (string, error) {
	record, err := app.FindFirstRecordByFilter(
		collBlobs,
		"account = {:account} && name = {:name}",
		dbx.Params{"account": accountID, "name": name},
	)
	if err != nil {
		return "", err
	}
	if payload := record.GetString("payload"); payload != "" {
		return payload, nil
	}
	payload, err := readBlobFile(app, accountID, name)
	// Found here rather than only by the daily check, so the next upload of
	// the picture is stored and not told it already is. Not when the whole
	// directory is gone: that is a volume without its pictures, which the
	// check holds back for, and one download cannot tell it from one lost
	// file any other way.
	if errors.Is(err, os.ErrNotExist) && blobAccountDirExists(app, accountID) {
		dropMissingBlob(app, record.Id, accountID, name, "missing")
	}
	return payload, err
}

// accountForToken resolves a device token to its account.
//
// A revoked device resolves to nothing, which is the whole of revocation on
// the server side. It cannot reach into the device to remove what was already
// downloaded, and the client copy says so.
func accountForToken(app core.App, token string) (string, string, error) {
	if token == "" {
		return "", "", ErrNoAccount
	}
	// Resolved by hand rather than by name below, because a collection that
	// is not there answers with the same sql.ErrNoRows an unmatched filter
	// does. Left to the lookup, a schema that failed to migrate would be
	// indistinguishable from a token nobody was ever issued. The collection
	// is held in memory, so asking for it costs no query.
	devices, err := app.FindCachedCollectionByNameOrId(collDevices)
	if err != nil {
		return "", "", fmt.Errorf("%w: %w", ErrLookupFailed, err)
	}

	record, err := app.FindFirstRecordByFilter(
		devices,
		// By the hash, which is all the collection holds — see hashToken.
		"token = {:token} && revoked = false",
		dbx.Params{"token": hashToken(token)},
	)
	switch {
	case errors.Is(err, sql.ErrNoRows):
		// The only answer that is genuinely about the caller: the filter ran
		// and matched nothing.
		return "", "", ErrNoAccount
	case err != nil:
		return "", "", fmt.Errorf("%w: %w", ErrLookupFailed, err)
	}
	return record.GetString("account"), record.Id, nil
}
