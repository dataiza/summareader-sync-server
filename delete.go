package main

import (
	"context"
	"fmt"
	"net/http"
	"sync"
	"time"

	"github.com/pocketbase/dbx"
	"github.com/pocketbase/pocketbase/core"
)

// DeletionResult is what the client gets back, after a read-back rather than
// an optimistic assumption.
type DeletionResult struct {
	EntriesRemoved int    `json:"entries_removed"`
	BlobsRemoved   int    `json:"blobs_removed"`
	DeletedAt      string `json:"deleted_at"`
	DeletedBy      string `json:"deleted_by"`
	Replacement    bool   `json:"replacement"`
	Verified       bool   `json:"verified"`
}

// wipeAccount removes an account's log and blobs in one server-side operation.
//
// Deliberately not driven from the client row by row. A client with a partial
// cursor misses entries it never saw, deletes what it knows about, and reports
// success while data remains — the worst possible outcome for an operation
// whose entire purpose is that nothing is left.
//
// The receipt survives on purpose. It holds no user content, only when and by
// which device, which turns another device's "no data found" into a sentence
// its owner can act on.
//
// The rows go in batches, each its own short statement, so that a page can
// say how far it has got (card 1189). That gives up the single transaction:
// a server stopped halfway leaves an account with fewer entries, its old
// counter and no receipt, and running the wipe again finishes it. The caller
// holds the account with beginWipe, so that uploads wait rather than land
// between batches. onBatch, when given, hears each batch as it goes.
func wipeAccount(app core.App, accountID, deviceName string, replacement bool, onBatch func(entries, blobs int)) (*DeletionResult, error) {
	result := &DeletionResult{
		DeletedAt:   time.Now().UTC().Format(time.RFC3339),
		DeletedBy:   deviceName,
		Replacement: replacement,
	}
	if onBatch == nil {
		onBatch = func(int, int) {}
	}

	n, err := deleteInBatches(app, collEntries, accountID, func(n int) { onBatch(n, 0) })
	result.EntriesRemoved = n
	if err != nil {
		return result, err
	}
	n, err = deleteInBatches(app, collBlobs, accountID, func(n int) { onBatch(0, n) })
	result.BlobsRemoved = n
	if err != nil {
		return result, err
	}

	// Drawn before the transaction so that the only thing that can fail
	// inside it is the database.
	logID, err := newLogID()
	if err != nil {
		return result, err
	}

	err = app.RunInTransaction(func(tx core.App) error {
		// Whatever an upload that was already past its check managed to write
		// after the last batch goes here, in the same transaction as the
		// counter reset: a row left behind would hold a sequence number the
		// next upload is about to be given again.
		entries, err := deleteAll(tx, collEntries, accountID)
		if err != nil {
			return err
		}
		blobs, err := deleteAll(tx, collBlobs, accountID)
		if err != nil {
			return err
		}
		result.EntriesRemoved += entries
		result.BlobsRemoved += blobs
		onBatch(entries, blobs)

		account, err := tx.FindRecordById(collAccounts, accountID)
		if err != nil {
			return err
		}
		// The counter resets with the log. Leaving it high would hand the next
		// upload sequence numbers above a cursor some device still holds, and
		// that device would never see the new entries.
		account.Set("seq", 0)
		account.Set("deleted_at", result.DeletedAt)
		account.Set("deleted_by", deviceName)
		account.Set("deleted_replacement", replacement)
		// A new log, so a new name for it: the counter restarting at 1 is
		// otherwise indistinguishable, from a device's side, from the old log
		// carrying on. Card 1217. Every path that empties a log comes through
		// here, which is why the id is replaced here and nowhere else.
		account.Set("log_id", logID)
		return tx.Save(account)
	})
	if err != nil {
		return result, err
	}

	// The pictures' files after their rows, never before: a server stopped
	// between the two leaves files nothing names, which the sweep removes,
	// rather than rows naming files that are gone. See blobfiles.go.
	if err := removeAccountBlobs(app, accountID); err != nil {
		return result, fmt.Errorf("pictures: %w", err)
	}

	// Read back rather than reporting an optimistic success. An operation that
	// says "done" without checking is exactly the one nobody trusts twice.
	// After the files went, so a picture row that appeared meanwhile, naming
	// a file just removed, fails the wipe instead of passing unseen.
	remaining, err := countForAccount(app, collEntries, accountID)
	if err != nil {
		return result, err
	}
	remainingBlobs, err := countForAccount(app, collBlobs, accountID)
	if err != nil {
		return result, err
	}
	result.Verified = remaining == 0 && remainingBlobs == 0
	if !result.Verified {
		return result, fmt.Errorf(
			"deletion incomplete: %d entries and %d blobs remain",
			remaining, remainingBlobs,
		)
	}

	return result, nil
}

// How many rows one statement deletes. A variable so the tests can watch
// several batches go by without writing thousands of rows.
var wipeBatch = 5000

// Called after each batch. The tests park a wipe here to look at it halfway.
var afterWipeBatch = func() {}

// deleteInBatches deletes an account's rows from table a batch at a time.
//
// By rowid in SQL rather than by loading records: a library of 96,000 entries
// loaded at once was 77 MB of ciphertext held in memory, and the pod's
// 256 MiB limit killed the server halfway, every time. Nothing hooks a
// record's deletion here, so going past the record layer skips nothing.
func deleteInBatches(app core.App, table, accountID string, onBatch func(int)) (int, error) {
	total := 0
	for {
		res, err := app.DB().NewQuery(
			"DELETE FROM {{" + table + "}} WHERE rowid IN " +
				"(SELECT rowid FROM {{" + table + "}} WHERE [[account]] = {:account} LIMIT {:n})",
		).Bind(dbx.Params{"account": accountID, "n": wipeBatch}).Execute()
		if err != nil {
			return total, err
		}
		n, _ := res.RowsAffected()
		if n == 0 {
			return total, nil
		}
		total += int(n)
		onBatch(int(n))
		afterWipeBatch()
	}
}

func deleteAll(tx core.App, table, accountID string) (int, error) {
	res, err := tx.DB().Delete(table, dbx.HashExp{"account": accountID}).Execute()
	if err != nil {
		return 0, err
	}
	n, _ := res.RowsAffected()
	return int(n), nil
}

// The accounts being wiped right now. In memory, so a restart forgets it,
// which is right: the wipe did not survive the restart either.
var (
	wipingMu sync.Mutex
	wiping   = map[string]bool{}
)

// beginWipe holds an account for a wipe, or says it is already held.
func beginWipe(accountID string) bool {
	wipingMu.Lock()
	defer wipingMu.Unlock()
	if wiping[accountID] {
		return false
	}
	wiping[accountID] = true
	return true
}

func endWipe(accountID string) {
	wipingMu.Lock()
	defer wipingMu.Unlock()
	delete(wiping, accountID)
}

func wipeRunning(accountID string) bool {
	wipingMu.Lock()
	defer wipingMu.Unlock()
	return wiping[accountID]
}

// What an upload is told while its account is being emptied. 503 because the
// app reads it as a failed sync and tries again later with its records still
// unsent, which is exactly what should happen; 409 it would take as a
// standing refusal.
func wipeInProgress(e *core.RequestEvent) error {
	return e.JSON(http.StatusServiceUnavailable, map[string]string{
		"error": "this library is being emptied; try again shortly",
	})
}

func countForAccount(app core.App, collection, accountID string) (int, error) {
	records := []*core.Record{}
	err := app.RecordQuery(collection).
		AndWhere(dbx.HashExp{"account": accountID}).
		Limit(1).
		All(&records)
	if err != nil {
		return 0, err
	}
	return len(records), nil
}

// receiptFor returns what a device should be told about an empty log.
//
// Nil when the log was never deliberately emptied — which keeps "we do not
// know why this is empty" distinguishable from "someone deleted it", and those
// deserve different words.
func receiptFor(app core.App, accountID string) (map[string]any, error) {
	account, err := app.FindRecordById(collAccounts, accountID)
	if err != nil {
		return nil, err
	}
	deletedAt := account.GetString("deleted_at")
	if deletedAt == "" {
		return nil, nil
	}
	return map[string]any{
		"deleted_at":  deletedAt,
		"deleted_by":  account.GetString("deleted_by"),
		"replacement": account.GetBool("deleted_replacement"),
	}, nil
}

// logIDFor is the account's log id, or empty when it cannot be read.
func logIDFor(app core.App, accountID string) string {
	account, err := app.FindRecordById(collAccounts, accountID)
	if err != nil {
		return ""
	}
	return account.GetString("log_id")
}

// compactAfterWipe gives the deleted pages back to the disk.
//
// SQLite keeps a deleted page in the file for reuse, so a wiped library left
// data.db at the size it had full (400 MB on the cluster, with nothing in
// it), and the dashboard's On disk said so. VACUUM rewrites the file with
// only what is left, which straight after a wipe is next to nothing, so it is
// quick and needs little room; the checkpoint then cuts the write-ahead log,
// which the delete itself had grown. Called while the wipe still refuses
// uploads, so nothing queues behind the rewrite's lock.
//
// A failure is logged, not returned: the data is gone either way, and only
// the file's size is at stake.
func compactAfterWipe(app core.App) {
	if err := vacuumOnDisk(app); err != nil {
		app.Logger().Error("could not compact after a wipe", "error", err)
		return
	}
	if _, err := app.DB().NewQuery("PRAGMA wal_checkpoint(TRUNCATE)").Execute(); err != nil {
		app.Logger().Error("could not trim the log after a wipe", "error", err)
	}
}

// vacuumOnDisk is VACUUM with its working copy in a temporary file.
//
// PocketBase opens every connection with temp_store(MEMORY), and VACUUM builds
// the whole new database in the temporary store before it writes it back: on
// a library of a few hundred megabytes that is a few hundred megabytes of
// memory in a pod allowed 512 MiB. So the one writer connection is taken for
// the purpose, switched to a file, and switched back before it is returned.
// The file goes where SQLite keeps temporary files, /tmp, which the chart
// mounts as a volume.
func vacuumOnDisk(app core.App) error {
	db, ok := app.NonconcurrentDB().(*dbx.DB)
	if !ok {
		return app.Vacuum()
	}
	ctx := context.Background()
	conn, err := db.DB().Conn(ctx)
	if err != nil {
		return err
	}
	defer conn.Close()
	if _, err := conn.ExecContext(ctx, "PRAGMA temp_store = FILE"); err != nil {
		return err
	}
	defer conn.ExecContext(ctx, "PRAGMA temp_store = MEMORY")
	_, err = conn.ExecContext(ctx, "VACUUM")
	return err
}
