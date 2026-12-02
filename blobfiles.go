package main

import (
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pocketbase/dbx"
	"github.com/pocketbase/pocketbase/core"
)

// Pictures live as files on the volume, one per blob, and the database keeps
// only their names and sizes. Card 1191.
//
// About 1.5 GB of pictures inside SQLite made a database of about 2 GB, and a
// wipe then had to free every page they occupied, one at a time, long after the
// entries were gone, before compaction rewrote the whole file again. A file is
// deleted in one call and was never in the database to begin with.
//
// # What is in the file
//
// The payload exactly as the device sent it, byte for byte. It is not
// decoded: a picture arrives as three base64 parts joined by dots and the
// recovery blob as JSON, and a server that knew either shape would be a
// server with an opinion about the ciphertext. So `size` is the length of
// that text, the same number octet_length(payload) gave, and no quota a
// client was told about moves by a byte.
//
// # The order of things
//
// The two orders below allow one kind of failure, a file with no row, and
// never the other. A row with no file is a picture a device is told exists
// and cannot download, and nothing would ever tidy it.
//
//   - Writing: the file goes to a temporary name, is synced and renamed into
//     place, and only then is the row inserted, in the transaction that checks
//     the quota.
//   - Deleting: the rows first, then the files.
//
// The file with no row that either can leave behind is removed by the sweep
// below, once it is old enough not to be an upload halfway through.

// ErrBadBlobName is returned for a name that cannot be used as a file name.
var ErrBadBlobName = errors.New("that blob name is not allowed")

// The largest payload a blob may have: the limit the payload column carried
// when pictures lived in it, kept so that nothing larger is accepted now that
// the column no longer checks.
const maxBlobBytes = 20000000

// How old a file with no row must be before the sweep takes it. Far longer
// than any upload spends between its rename and its insert.
const blobOrphanAge = time.Hour

// What a blob row weighs, in SQL: its file's size, or the payload it still
// holds if the move to files has not reached it. Never both.
const blobBytesSQL = "size + octet_length(payload)"

// What the sweep has removed since the process started, for /metrics.
var blobOrphansRemoved atomic.Int64

// Rows dropped because their file was missing or the wrong size, since the
// process started, for /metrics.
var blobsMissing atomic.Int64

func blobsDir(app core.App) string {
	return filepath.Join(app.DataDir(), "blobs")
}

func blobPath(app core.App, accountID, name string) string {
	return filepath.Join(blobsDir(app), accountID, name)
}

// validBlobName says whether a name may become a file name.
//
// The names a device sends are base64url HMACs and the fixed `recovery-v1`,
// but they arrive from outside, unescaped from a URL, and a name with a
// separator or a leading dot in it would be a path somewhere else. A leading
// dot is also how the temporary files are told apart.
func validBlobName(name string) bool {
	if name == "" || len(name) > 200 || name[0] == '.' {
		return false
	}
	for _, r := range name {
		ok := r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' ||
			r == '-' || r == '_' || r == '.'
		if !ok {
			return false
		}
	}
	return true
}

// writeBlobFiles puts each blob's payload at its path, each whole or not at
// all, and returns once every file and the directory naming them are on the
// disk.
//
// The directory is synced after the renames as well as each file before its
// own: otherwise a power cut can lose a rename after the row that names the
// file has been committed. Windows cannot sync a directory and does not need
// to, so a failure there is ignored.
//
// The files are written at the same time, and the directory synced once for
// all of them. On a networked volume a sync costs about 40 ms whatever it
// carries, and syncs issued together share one journal commit: fifty in a row
// took 59 ms a picture on the cluster's volume, fifty at once 3 ms. Card 1223.
//
// A file that fails leaves the others in place, renamed or not; whichever have
// no row are the sweep's.
//
// ponytail: one goroutine per file, bounded by maxBlobBatch.
func writeBlobFiles(app core.App, accountID string, blobs []blobUpload) error {
	dir := filepath.Join(blobsDir(app), accountID)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	errs := make([]error, len(blobs))
	var wg sync.WaitGroup
	for i, blob := range blobs {
		wg.Go(func() { errs[i] = writeOneBlobFile(dir, blob.Name, blob.Payload) })
	}
	wg.Wait()
	if err := errors.Join(errs...); err != nil {
		return err
	}
	if d, err := os.Open(dir); err == nil {
		_ = d.Sync()
		d.Close()
	}
	return nil
}

// writeOneBlobFile writes to a temporary name, syncs it and renames it into
// place. The directory is the caller's to sync.
func writeOneBlobFile(dir, name, payload string) error {
	tmp, err := os.CreateTemp(dir, ".upload-*")
	if err != nil {
		return err
	}
	_, err = tmp.WriteString(payload)
	if err == nil {
		err = tmp.Sync()
	}
	if closeErr := tmp.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Rename(tmp.Name(), filepath.Join(dir, name))
	}
	if err != nil {
		os.Remove(tmp.Name())
	}
	return err
}

func blobRowExists(app core.App, accountID, name string) (bool, error) {
	n, err := app.CountRecords(collBlobs, dbx.HashExp{"account": accountID, "name": name})
	return n > 0, err
}

func blobAccountDirExists(app core.App, accountID string) bool {
	_, err := os.Stat(filepath.Join(blobsDir(app), accountID))
	return err == nil
}

// removeAccountBlobs removes the directory of an account's pictures. Called
// after its rows are gone, never before.
func removeAccountBlobs(app core.App, accountID string) error {
	return os.RemoveAll(filepath.Join(blobsDir(app), accountID))
}

// sweepOrphanBlobs removes picture files that no row names, and says how many.
//
// Only files older than blobOrphanAge: a file younger than that may be an
// upload between its rename and its insert, and taking it would leave the row
// that is about to arrive with nothing behind it. A temporary file that old
// is an upload that died, and goes too.
//
// ponytail: one row lookup per file, daily; a library of 14,000 pictures is
// 14,000 indexed lookups.
func sweepOrphanBlobs(app core.App) int {
	removed := 0
	cutoff := time.Now().Add(-blobOrphanAge)
	accounts, err := os.ReadDir(blobsDir(app))
	if err != nil {
		if !os.IsNotExist(err) {
			app.Logger().Error("could not list the pictures", "error", err)
		}
		return 0
	}
	for _, account := range accounts {
		if !account.IsDir() {
			continue
		}
		dir := filepath.Join(blobsDir(app), account.Name())
		files, err := os.ReadDir(dir)
		if err != nil {
			app.Logger().Error("could not list the pictures", "account", account.Name(), "error", err)
			continue
		}
		for _, file := range files {
			info, err := file.Info()
			if err != nil || !info.Mode().IsRegular() || info.ModTime().After(cutoff) {
				continue
			}
			if !strings.HasPrefix(file.Name(), ".") {
				exists, err := blobRowExists(app, account.Name(), file.Name())
				if err != nil || exists {
					continue
				}
			}
			// Looked at again just before it goes: an upload of the same
			// name may have renamed a fresh file over it since the listing.
			// ponytail: still a check and then a removal, not one act; the
			// gap is now microseconds wide, and card 1192 finds a row it
			// cost a file.
			path := filepath.Join(dir, file.Name())
			if again, err := os.Lstat(path); err != nil || again.ModTime().After(cutoff) {
				continue
			}
			if err := os.Remove(path); err != nil {
				app.Logger().Error("could not remove an orphan picture", "error", err)
				continue
			}
			removed++
		}
	}
	blobOrphansRemoved.Add(int64(removed))
	log.Printf("removed %d picture files that no row names", removed)
	return removed
}

// migrateBlobs moves pictures still held in their rows out to files, and says
// how many it moved.
//
// A batch of ids at a time, then one row at a time: the ids are found by
// octet_length, which reads the record header and not the picture, and only
// one picture is in memory at once. A pod limited to 512 MiB holding a batch
// of a few thousand pictures is the failure the wipe already met.
//
// Each row is its own statement, so a server stopped halfway resumes where it
// was: a row with an empty payload is done, and the next start looks only at
// the rest. A row whose name cannot be a file stays as it is, and so does a
// row of an account being wiped, which the wipe is about to delete anyway;
// getBlob still serves either from the row.
//
// Not started at all when the volume cannot take the files. Until the
// database is compacted the pictures are on the disk twice, in the files and
// in the pages they left behind, and a volume filled halfway through a move
// is a server that can write nothing, not even the move's own progress. The
// pictures stay in their rows, served as before, and the next start tries
// again.
func migrateBlobs(app core.App) int {
	var remaining struct {
		Bytes int64 `db:"bytes"`
	}
	err := app.DB().NewQuery(
		"SELECT COALESCE(SUM(octet_length(payload)), 0) AS bytes FROM " + collBlobs,
	).One(&remaining)
	if err != nil {
		app.Logger().Error("could not look for pictures to move", "error", err)
		return 0
	}
	if remaining.Bytes == 0 {
		compactIfMostlyFree(app)
		return 0
	}
	if _, free, ok := diskSpaceOf(app.DataDir()); ok && free < float64(remaining.Bytes+diskMargin) {
		log.Printf("not moving pictures out of the database: they need %d bytes "+
			"and the volume has %.0f free; they stay where they are", remaining.Bytes, free)
		return 0
	}

	moved := 0
	var after int64
	for {
		var rows []struct {
			Rowid int64  `db:"rowid"`
			Id    string `db:"id"`
		}
		err := app.DB().NewQuery(
			"SELECT rowid, id FROM " + collBlobs +
				" WHERE octet_length(payload) > 0 AND rowid > {:after} ORDER BY rowid LIMIT {:n}",
		).Bind(dbx.Params{"after": after, "n": wipeBatch}).All(&rows)
		if err != nil {
			app.Logger().Error("could not look for pictures to move", "error", err)
			break
		}
		if len(rows) == 0 {
			break
		}
		for _, row := range rows {
			after = row.Rowid
			record, err := app.FindRecordById(collBlobs, row.Id)
			if err != nil {
				continue
			}
			if migrateBlobRow(app, record) {
				moved++
			}
		}
	}
	if moved > 0 {
		log.Printf("moved %d pictures out of the database into %s", moved, blobsDir(app))
	}
	compactIfMostlyFree(app)
	return moved
}

// The room kept free beyond what a move or a compaction is about to write,
// for everything else that writes to the volume meanwhile.
const diskMargin = 64 << 20

// diskSpace, through a variable so the tests can offer a full disk.
var diskSpaceOf = diskSpace

// compactIfMostlyFree rewrites the database when more than half of it is free
// pages, and says whether it did.
//
// Asked of the database rather than remembered from the move. A server
// stopped during the rewrite comes back with nothing left to move, and a
// decision taken from "did this start move anything" would then never
// compact at all; the free pages are still there to say it should.
//
// The rewrite passes the live pages through the write-ahead log, so it is
// skipped, and said so, when the volume has not got room for them.
func compactIfMostlyFree(app core.App) bool {
	var pages struct {
		Count int64 `db:"count"`
		Free  int64 `db:"free"`
		Size  int64 `db:"size"`
	}
	err := app.DB().NewQuery(
		"SELECT (SELECT page_count FROM pragma_page_count()) AS count," +
			" (SELECT freelist_count FROM pragma_freelist_count()) AS free," +
			" (SELECT page_size FROM pragma_page_size()) AS size",
	).One(&pages)
	if err != nil {
		app.Logger().Error("could not measure the database", "error", err)
		return false
	}
	if pages.Free*2 <= pages.Count {
		return false
	}
	live := (pages.Count - pages.Free) * pages.Size
	if _, free, ok := diskSpaceOf(app.DataDir()); ok && free < float64(live+diskMargin) {
		log.Printf("not compacting the database: it needs %d bytes and the volume has %.0f free",
			live, free)
		return false
	}
	log.Printf("compacting the database: %d of its %d pages are free", pages.Free, pages.Count)
	compactAfterWipe(app)
	return true
}

// migrateBlobRow moves one row's payload to its file, and says whether it did.
//
// By SQL rather than by saving the record, and only while the payload is still
// there: a wipe that took the row meanwhile leaves the update matching
// nothing, and the file it wrote to the sweep.
func migrateBlobRow(app core.App, record *core.Record) bool {
	payload := record.GetString("payload")
	account, name := record.GetString("account"), record.GetString("name")
	if payload == "" || wipeRunning(account) {
		return false
	}
	if !validBlobName(name) {
		app.Logger().Warn("a picture's name cannot be a file name; it stays in the database",
			"account", account, "id", record.Id)
		return false
	}
	if err := writeBlobFiles(app, account, []blobUpload{{name, payload}}); err != nil {
		app.Logger().Error("could not move a picture to its file", "id", record.Id, "error", err)
		return false
	}
	_, err := app.DB().NewQuery(
		"UPDATE " + collBlobs + " SET [[payload]] = '', [[size]] = {:size} WHERE [[id]] = {:id}",
	).Bind(dbx.Params{"size": len(payload), "id": record.Id}).Execute()
	if err != nil {
		app.Logger().Error("could not move a picture to its file", "id", record.Id, "error", err)
		return false
	}
	return true
}

// startBlobUpkeep moves any pictures left in the database and sweeps the
// orphans, in the background, then sweeps again every day.
//
// In the background because a first start with a large library has gigabytes
// to write, and a server that is not listening by then is killed by its
// liveness probe and starts the move again from the top. getBlob serves a
// picture from its row until the move reaches it.
//
// The check of rows against their files runs after the move, so that it meets
// every picture already moved; the rows the move has not reached it leaves
// alone either way.
func startBlobUpkeep(app core.App) {
	go func() {
		migrateBlobs(app)
		checkBlobFiles(app)
		sweepOrphanBlobs(app)
	}()
	app.Cron().MustAdd("summareader_blob_sweep", "@daily", func() {
		checkBlobFiles(app)
		sweepOrphanBlobs(app)
	})
}

// checkBlobFiles drops the rows whose file is missing or the wrong size, and
// says how many. Card 1192.
//
// Such a row cannot be repaired here, because the server holds no key, and
// left alone it does harm: putBlob takes the row for a picture already stored,
// so no device could ever put the picture back, and every download of it
// fails. Dropped, it answers 404 and the next upload stores it again.
//
// One account at a time, its rows a batch at a time by rowid, as the move
// does, so a large library is never in memory at once. Rows still holding
// their payload are not asked about: they have no file yet and are served from
// the row. Nor are the rows of an account being wiped, whose files go after
// its rows by design.
//
// Only a file that is not there, or is there at another size, counts. Any
// other error reading it may pass, and the row is kept for the next check.
//
// A volume that lost one picture and a volume that came back without its
// pictures look alike file by file, and dropping the rows in the second case
// turns a restore that could still be finished into a loss: the files put back
// later would match no row. So an account whose directory is gone, or whose
// faulty rows are more than blobMissingShare of its rows and more than
// blobMissingFloor, has nothing dropped; the run says so in the log, and
// /metrics counts the rows held back until a run finds them fine again.
func checkBlobFiles(app core.App) int {
	var accounts []struct {
		Account string `db:"account"`
		Rows    int    `db:"rows"`
	}
	err := app.DB().NewQuery(
		"SELECT [[account]], COUNT(*) AS rows FROM " + collBlobs +
			" WHERE octet_length([[payload]]) = 0 GROUP BY [[account]]",
	).All(&accounts)
	if err != nil {
		app.Logger().Error("could not check the pictures against their files", "error", err)
		return 0
	}
	dropped, held := 0, 0
	for _, account := range accounts {
		if wipeRunning(account.Account) {
			continue
		}
		if !blobAccountDirExists(app, account.Account) {
			log.Printf("NOT dropping any of the %d picture rows of account %s: its directory %s "+
				"is gone, which is a volume restored or mounted without its pictures, not lost files",
				account.Rows, account.Account, filepath.Join(blobsDir(app), account.Account))
			held += account.Rows
			continue
		}
		faulty, complete := faultyBlobRows(app, account.Account, account.Rows)
		if !complete {
			log.Printf("NOT dropping picture rows of account %s: more than %d of its %d rows "+
				"have a missing or wrong-sized file, which is a volume problem, not lost files",
				account.Account, len(faulty)-1, account.Rows)
			held += len(faulty)
			continue
		}
		for _, row := range faulty {
			if dropMissingBlob(app, row.id, account.Account, row.name, row.why) {
				dropped++
			}
		}
	}
	blobsMissingHeld.Store(int64(held))
	log.Printf("dropped %d picture rows whose file was missing or the wrong size", dropped)
	return dropped
}

// The most of an account's rows one check drops: a share of them, but never
// fewer than the floor, so a small library can still lose a picture or two.
const (
	blobMissingShare = 0.01
	blobMissingFloor = 10
)

// Rows held back by the last check, for /metrics.
var blobsMissingHeld atomic.Int64

type faultyBlob struct{ id, name, why string }

// faultyBlobRows lists an account's rows whose file is missing or the wrong
// size. It stops one past the most the check may drop, and then says the list
// is not complete, so a library whose files are all gone is never listed
// whole.
func faultyBlobRows(app core.App, account string, total int) ([]faultyBlob, bool) {
	limit := max(blobMissingFloor, int(float64(total)*blobMissingShare))
	var faulty []faultyBlob
	var after int64
	for {
		var rows []struct {
			Rowid int64  `db:"rowid"`
			Id    string `db:"id"`
			Name  string `db:"name"`
			Size  int64  `db:"size"`
		}
		err := app.DB().NewQuery(
			"SELECT rowid, [[id]], [[name]], [[size]] FROM " + collBlobs +
				" WHERE [[account]] = {:account} AND octet_length([[payload]]) = 0" +
				" AND rowid > {:after} ORDER BY rowid LIMIT {:n}",
		).Bind(dbx.Params{"account": account, "after": after, "n": wipeBatch}).All(&rows)
		if err != nil {
			app.Logger().Error("could not check the pictures against their files", "error", err)
			// Nothing is dropped from a list the database cut short.
			return nil, false
		}
		if len(rows) == 0 {
			return faulty, true
		}
		for _, row := range rows {
			after = row.Rowid
			if !validBlobName(row.Name) {
				continue
			}
			info, err := os.Stat(blobPath(app, account, row.Name))
			var why string
			switch {
			case errors.Is(err, os.ErrNotExist):
				why = "missing"
			case err != nil:
				app.Logger().Error("could not check a picture's file", "account", account,
					"name", row.Name, "error", err)
				continue
			case info.Size() != row.Size:
				why = fmt.Sprintf("%d bytes, not %d", info.Size(), row.Size)
			default:
				continue
			}
			faulty = append(faulty, faultyBlob{row.Id, row.Name, why})
			if len(faulty) > limit {
				return faulty, false
			}
		}
	}
}

// dropMissingBlob deletes the row of a picture whose file is gone, logs it,
// counts it, and says whether it did.
//
// By SQL and only while the row holds no payload: a wipe that took the row
// meanwhile leaves the delete matching nothing, and that is not counted. The
// wipe is asked about again here, since it may have begun since the file was
// looked at.
func dropMissingBlob(app core.App, id, account, name, why string) bool {
	if wipeRunning(account) {
		return false
	}
	result, err := app.DB().NewQuery(
		"DELETE FROM " + collBlobs + " WHERE [[id]] = {:id} AND octet_length([[payload]]) = 0",
	).Bind(dbx.Params{"id": id}).Execute()
	if err != nil {
		app.Logger().Error("could not drop a picture whose file is gone", "id", id, "error", err)
		return false
	}
	if n, err := result.RowsAffected(); err != nil || n == 0 {
		return false
	}
	blobsMissing.Add(1)
	log.Printf("dropped the picture %s of account %s: its file is %s", name, account, why)
	return true
}

// readBlobFile is getBlob's half for a picture that has moved.
func readBlobFile(app core.App, accountID, name string) (string, error) {
	if !validBlobName(name) {
		return "", ErrBadBlobName
	}
	data, err := os.ReadFile(blobPath(app, accountID, name))
	if err != nil {
		return "", fmt.Errorf("picture file: %w", err)
	}
	return string(data), nil
}
