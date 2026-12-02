package main

import (
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/pocketbase/dbx"
	"github.com/pocketbase/pocketbase/core"
	"github.com/pocketbase/pocketbase/tests"
)

// Card 1191: a picture is a file on the volume, and the row holds its name
// and size.

func blobRow(t *testing.T, app core.App, account, name string) *core.Record {
	t.Helper()
	record, err := app.FindFirstRecordByFilter(collBlobs,
		"account = {:account} && name = {:name}",
		dbx.Params{"account": account, "name": name})
	if err != nil {
		t.Fatal(err)
	}
	return record
}

// Makes a file look as old as an hour and a minute, which is past what the
// sweep waits for.
func ageFile(t *testing.T, path string) {
	t.Helper()
	old := time.Now().Add(-blobOrphanAge - time.Minute)
	if err := os.Chtimes(path, old, old); err != nil {
		t.Fatal(err)
	}
}

func TestABlobIsAFileAndTheRowHoldsItsSize(t *testing.T) {
	app, account := newTestApp(t)
	const payload = "bm9uY2U=.Y2lwaGVy.bWFj"

	if err := putBlob(app, account, "hmac_Name-1", payload); err != nil {
		t.Fatal(err)
	}

	onDisk, err := os.ReadFile(blobPath(app, account, "hmac_Name-1"))
	if err != nil {
		t.Fatal(err)
	}
	if string(onDisk) != payload {
		t.Fatalf("file holds %q", onDisk)
	}
	row := blobRow(t, app, account, "hmac_Name-1")
	if row.GetString("payload") != "" || row.GetInt("size") != len(payload) {
		t.Fatalf("row payload %q, size %d", row.GetString("payload"), row.GetInt("size"))
	}
	got, err := getBlob(app, account, "hmac_Name-1")
	if err != nil || got != payload {
		t.Fatalf("read back %q, %v", got, err)
	}
	// No temporary file left beside it.
	files, _ := os.ReadDir(filepath.Dir(blobPath(app, account, "hmac_Name-1")))
	if len(files) != 1 {
		t.Fatalf("%d files in the account's directory, want 1", len(files))
	}
}

func TestAReuploadWritesNothingAndKeepsOneRow(t *testing.T) {
	app, account := newTestApp(t)
	if err := putBlob(app, account, "same", "first"); err != nil {
		t.Fatal(err)
	}
	if err := putBlob(app, account, "same", "first"); err != nil {
		t.Fatal(err)
	}
	n, err := app.CountRecords(collBlobs, dbx.HashExp{"account": account})
	if err != nil || n != 1 {
		t.Fatalf("%d rows, %v", n, err)
	}
}

// The name becomes a path, and it comes from outside.
func TestABlobNameThatIsNotAFileNameIsRefused(t *testing.T) {
	app, account := newTestApp(t)
	for _, name := range []string{"", ".", "..", "../data.db", "a/b", `a\b`, ".hidden", strings.Repeat("a", 201)} {
		if err := putBlob(app, account, name, "x"); !errors.Is(err, ErrBadBlobName) {
			t.Errorf("name %q: err = %v", name, err)
		}
	}
	if _, err := os.Stat(filepath.Join(app.DataDir(), "data.db.x")); err == nil {
		t.Fatal("something was written outside the pictures")
	}
}

func TestARefusedUploadLeavesNoFile(t *testing.T) {
	app, account := newTestApp(t)
	setQuota(t, app, account, 50)
	if err := putBlob(app, account, "fits", strings.Repeat("y", 40)); err != nil {
		t.Fatal(err)
	}
	if err := putBlob(app, account, "too-big", strings.Repeat("z", 20)); !errors.Is(err, ErrQuotaExceeded) {
		t.Fatalf("err = %v, want ErrQuotaExceeded", err)
	}
	if _, err := os.Stat(blobPath(app, account, "too-big")); !os.IsNotExist(err) {
		t.Fatalf("the refused picture is on disk: %v", err)
	}
	used, err := usageFor(app, account)
	if err != nil || used != 40 {
		t.Fatalf("usage %d, %v; want 40", used, err)
	}
}

func TestAWipeRemovesTheAccountsPictures(t *testing.T) {
	app, account := newTestApp(t)
	for _, name := range []string{"a", "b"} {
		if err := putBlob(app, account, name, "x"); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := wipeAccount(app, account, "Desktop", false, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Dir(blobPath(app, account, "a"))); !os.IsNotExist(err) {
		t.Fatalf("the account's pictures survived the wipe: %v", err)
	}
}

func TestTheSweepTakesOnlyOldFilesWithNoRow(t *testing.T) {
	app, account := newTestApp(t)
	if err := putBlob(app, account, "kept", "x"); err != nil {
		t.Fatal(err)
	}
	ageFile(t, blobPath(app, account, "kept"))

	write := func(name string) string {
		path := blobPath(app, account, name)
		if err := os.WriteFile(path, []byte("orphan"), 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	old := write("old-orphan")
	ageFile(t, old)
	oldTemp := write(".upload-123")
	ageFile(t, oldTemp)
	fresh := write("fresh-orphan")

	before := blobOrphansRemoved.Load()
	if n := sweepOrphanBlobs(app); n != 2 {
		t.Fatalf("removed %d, want 2", n)
	}
	if got := blobOrphansRemoved.Load() - before; got != 2 {
		t.Fatalf("counter moved by %d, want 2", got)
	}
	for path, want := range map[string]bool{
		blobPath(app, account, "kept"): true, old: false, oldTemp: false, fresh: true,
	} {
		_, err := os.Stat(path)
		if exists := err == nil; exists != want {
			t.Errorf("%s exists = %v, want %v", filepath.Base(path), exists, want)
		}
	}
}

func TestTheSweepCountIsInTheMetrics(t *testing.T) {
	app, _ := newTestApp(t)
	t.Setenv("SUMMAREADER_METRICS_TOKEN", "sesame")
	body := scrape(t, app, "sesame").Body.String()
	if !strings.Contains(body, "# TYPE summareader_server_blob_orphans_removed_total counter") {
		t.Fatalf("no orphan counter in:\n%s", body)
	}
}

// A database written before this card: the blobs collection as it was, with
// the picture in the row.
func TestPicturesInTheDatabaseMoveToFiles(t *testing.T) {
	const acct = "acct00000000001"
	dir := t.TempDir()
	app, err := tests.NewTestApp(dir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(app.Cleanup)

	old := core.NewBaseCollection(collBlobs)
	old.Fields.Add(&core.TextField{Name: "account", Required: true, Max: 100})
	old.Fields.Add(&core.TextField{Name: "name", Required: true, Max: 200})
	old.Fields.Add(&core.TextField{Name: "payload", Required: true, Max: 20000000})
	old.AddIndex("idx_blobs_account_name", true, "account, name", "")
	if err := app.Save(old); err != nil {
		t.Fatal(err)
	}
	for _, row := range [][2]string{{"one", "first"}, {"two", "second"}, {"three", "third"}, {"bad/name", "stays"}} {
		record := core.NewRecord(old)
		record.Set("account", acct)
		record.Set("name", row[0])
		record.Set("payload", row[1])
		if err := app.Save(record); err != nil {
			t.Fatal(err)
		}
	}

	if err := ensureSchema(app); err != nil {
		t.Fatal(err)
	}
	accounts, _ := app.FindCollectionByNameOrId(collAccounts)
	account := core.NewRecord(accounts)
	account.Id = acct
	if err := app.Save(account); err != nil {
		t.Fatal(err)
	}
	// Usage is right before anything has moved.
	if used, err := usageFor(app, acct); err != nil || used != int64(len("firstsecondthirdstays")) {
		t.Fatalf("usage before the move %d, %v", used, err)
	}

	// Stopped halfway: "one" already moved by an earlier start.
	if moved := migrateBlobRow(app, blobRow(t, app, acct, "one")); !moved {
		t.Fatal("the first row did not move")
	}

	smallBatches(t, 1)
	if n := migrateBlobs(app); n != 2 {
		t.Fatalf("moved %d, want 2", n)
	}
	for name, want := range map[string]string{"one": "first", "two": "second", "three": "third"} {
		row := blobRow(t, app, acct, name)
		if row.GetString("payload") != "" || row.GetInt("size") != len(want) {
			t.Errorf("%s: payload %q, size %d", name, row.GetString("payload"), row.GetInt("size"))
		}
		if got, err := getBlob(app, acct, name); err != nil || got != want {
			t.Errorf("%s reads back %q, %v", name, got, err)
		}
	}
	// A name that cannot be a file stays where it was, and is still served.
	if got, err := getBlob(app, acct, "bad/name"); err != nil || got != "stays" {
		t.Errorf("the unmovable row reads back %q, %v", got, err)
	}
	if used, err := usageFor(app, acct); err != nil || used != int64(len("firstsecondthirdstays")) {
		t.Fatalf("usage after the move %d, %v", used, err)
	}
	// A second start finds nothing to do.
	if n := migrateBlobs(app); n != 0 {
		t.Fatalf("the second pass moved %d", n)
	}
	// And an upload works on the upgraded collection, which no longer
	// requires a payload in the row.
	if err := putBlob(app, acct, "four", "fourth"); err != nil {
		t.Fatal(err)
	}
}

// A wipe that starts while an upload's file is being written: the upload is
// refused, its row never written, and its file left for the sweep rather than
// removed under another upload of the same name.
func TestAnUploadMeetingAWipeIsRefusedAndLeavesItsFile(t *testing.T) {
	app, account := newTestApp(t)
	afterBlobFile = func() { beginWipe(account) }
	t.Cleanup(func() { afterBlobFile = func() {}; endWipe(account) })

	if err := putBlob(app, account, "late", "x"); !errors.Is(err, ErrWipeRunning) {
		t.Fatalf("err = %v, want ErrWipeRunning", err)
	}
	if exists, _ := blobRowExists(app, account, "late"); exists {
		t.Fatal("a row was written during the wipe")
	}
	if _, err := os.Stat(blobPath(app, account, "late")); err != nil {
		t.Fatalf("the file was removed rather than left for the sweep: %v", err)
	}
}

// A wipe that starts and finishes while the file is being written took the
// file with it, and the row must not follow.
func TestAnUploadWhoseFileAWipeTookIsRefused(t *testing.T) {
	app, account := newTestApp(t)
	afterBlobFile = func() { removeAccountBlobs(app, account) }
	t.Cleanup(func() { afterBlobFile = func() {} })

	if err := putBlob(app, account, "gone", "x"); !errors.Is(err, ErrWipeRunning) {
		t.Fatalf("err = %v, want ErrWipeRunning", err)
	}
	if exists, _ := blobRowExists(app, account, "gone"); exists {
		t.Fatal("a row names a file that is not there")
	}
}

// An old database whose blobs collection still holds pictures in its rows,
// with one row per payload. Returns the account the rows belong to.
func oldBlobs(t *testing.T, payloads map[string]string) (core.App, string) {
	t.Helper()
	const acct = "acct00000000002"
	app, err := tests.NewTestApp(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(app.Cleanup)
	old := core.NewBaseCollection(collBlobs)
	old.Fields.Add(&core.TextField{Name: "account", Required: true, Max: 100})
	old.Fields.Add(&core.TextField{Name: "name", Required: true, Max: 200})
	old.Fields.Add(&core.TextField{Name: "payload", Required: true, Max: 20000000})
	if err := app.Save(old); err != nil {
		t.Fatal(err)
	}
	for name, payload := range payloads {
		record := core.NewRecord(old)
		record.Set("account", acct)
		record.Set("name", name)
		record.Set("payload", payload)
		if err := app.Save(record); err != nil {
			t.Fatal(err)
		}
	}
	if err := ensureSchema(app); err != nil {
		t.Fatal(err)
	}
	return app, acct
}

func TestTheMoveWaitsForRoomOnTheVolume(t *testing.T) {
	app, acct := oldBlobs(t, map[string]string{"a": strings.Repeat("x", 1000)})
	diskSpaceOf = func(string) (float64, float64, bool) { return 1 << 30, 1000, true }
	t.Cleanup(func() { diskSpaceOf = diskSpace })

	if n := migrateBlobs(app); n != 0 {
		t.Fatalf("moved %d onto a full volume", n)
	}
	if got, err := getBlob(app, acct, "a"); err != nil || len(got) != 1000 {
		t.Fatalf("the picture is no longer served: %d bytes, %v", len(got), err)
	}
	if _, err := os.Stat(blobsDir(app)); !os.IsNotExist(err) {
		t.Fatalf("files were written anyway: %v", err)
	}
}

func TestTheMoveLeavesAnAccountBeingWiped(t *testing.T) {
	app, acct := oldBlobs(t, map[string]string{"a": "first"})
	beginWipe(acct)
	t.Cleanup(func() { endWipe(acct) })
	if n := migrateBlobs(app); n != 0 {
		t.Fatalf("moved %d from a library being emptied", n)
	}
}

func freePages(t *testing.T, app core.App) (count, free int) {
	t.Helper()
	var pages struct {
		Count int `db:"count"`
		Free  int `db:"free"`
	}
	err := app.DB().NewQuery("SELECT (SELECT page_count FROM pragma_page_count()) AS count," +
		" (SELECT freelist_count FROM pragma_freelist_count()) AS free").One(&pages)
	if err != nil {
		t.Fatal(err)
	}
	return pages.Count, pages.Free
}

// The rewrite is decided by the free pages, so a start after one that died
// mid-rewrite, with nothing left to move, still compacts.
func TestCompactionIsDecidedByTheFreePages(t *testing.T) {
	payloads := map[string]string{}
	for _, name := range []string{"a", "b", "c", "d"} {
		payloads[name] = strings.Repeat(name, 1<<20)
	}
	app, _ := oldBlobs(t, payloads)
	if _, ok := app.NonconcurrentDB().(*dbx.DB); !ok {
		t.Fatal("the writer is not a *dbx.DB, so the rewrite would build in memory")
	}
	// Moved, as if by a start that then died before compacting.
	records, err := app.FindAllRecords(collBlobs)
	if err != nil {
		t.Fatal(err)
	}
	for _, record := range records {
		migrateBlobRow(app, record)
	}
	before, free := freePages(t, app)
	if free*2 <= before {
		t.Fatalf("only %d of %d pages free after the move", free, before)
	}

	if n := migrateBlobs(app); n != 0 {
		t.Fatalf("moved %d on the second start", n)
	}
	after, free := freePages(t, app)
	if free != 0 || after*2 > before {
		t.Fatalf("not compacted: %d pages, %d free (was %d)", after, free, before)
	}
	// And a database without much free has nothing done to it.
	if compactIfMostlyFree(app) {
		t.Fatal("compacted a database with nothing free")
	}
}

// Card 1192: a row whose file is gone or the wrong size is dropped, so that a
// later upload of the picture is stored instead of being told it already is.
func TestTheCheckDropsRowsWhoseFileIsMissingOrTheWrongSize(t *testing.T) {
	app, account := newTestApp(t)
	for _, name := range []string{"kept", "missing", "short"} {
		if err := putBlob(app, account, name, "payload"); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Remove(blobPath(app, account, "missing")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(blobPath(app, account, "short"), []byte("pay"), 0o600); err != nil {
		t.Fatal(err)
	}

	before := blobsMissing.Load()
	if n := checkBlobFiles(app); n != 2 {
		t.Fatalf("dropped %d, want 2", n)
	}
	if got := blobsMissing.Load() - before; got != 2 {
		t.Fatalf("counter moved by %d, want 2", got)
	}
	for name, want := range map[string]bool{"kept": true, "missing": false, "short": false} {
		if exists, _ := blobRowExists(app, account, name); exists != want {
			t.Errorf("%s: row exists = %v, want %v", name, exists, want)
		}
	}
	// The point of dropping it: the picture can be uploaded again.
	if err := putBlob(app, account, "missing", "payload"); err != nil {
		t.Fatal(err)
	}
	if got, err := getBlob(app, account, "missing"); err != nil || got != "payload" {
		t.Fatalf("the re-upload reads back %q, %v", got, err)
	}
}

// A row the move to files has not reached yet has no file, and must not be
// taken for one that lost it.
func TestTheCheckLeavesRowsStillHoldingTheirPicture(t *testing.T) {
	app, acct := oldBlobs(t, map[string]string{"a": "first"})
	if n := checkBlobFiles(app); n != 0 {
		t.Fatalf("dropped %d rows still holding their picture", n)
	}
	if got, err := getBlob(app, acct, "a"); err != nil || got != "first" {
		t.Fatalf("the picture is no longer served: %q, %v", got, err)
	}
}

// The wipe deletes the rows and then the files; between the two, a row with
// no file is the wipe's, not a fault.
func TestTheCheckLeavesAnAccountBeingWiped(t *testing.T) {
	app, account := newTestApp(t)
	if err := putBlob(app, account, "a", "x"); err != nil {
		t.Fatal(err)
	}
	removeAccountBlobs(app, account)
	beginWipe(account)
	t.Cleanup(func() { endWipe(account) })
	if n := checkBlobFiles(app); n != 0 {
		t.Fatalf("dropped %d rows of a library being emptied", n)
	}
}

// Asked for, a picture whose file is gone answers 404 and loses its row then,
// not at the next daily check.
func TestAPictureWhoseFileIsGoneAnswers404AndLosesItsRow(t *testing.T) {
	app, account := newTestApp(t)
	pairedDevice(t, app, account, "good-token")
	if err := putBlob(app, account, "gone", "x"); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(blobPath(app, account, "gone")); err != nil {
		t.Fatal(err)
	}

	request := httptest.NewRequest(http.MethodGet, "/blob/gone", nil)
	request.SetPathValue("name", "gone")
	request.Header.Set("Authorization", "Bearer good-token")
	recorder := httptest.NewRecorder()
	event := &core.RequestEvent{}
	event.App = app
	event.Request = request
	event.Response = recorder
	before := blobsMissing.Load()
	if err := handleGetBlob(event); err != nil {
		t.Fatalf("no response written: %v", err)
	}
	if recorder.Code != http.StatusNotFound {
		t.Fatalf("answered %d, want 404", recorder.Code)
	}
	if exists, _ := blobRowExists(app, account, "gone"); exists {
		t.Fatal("the row survived its file")
	}
	if got := blobsMissing.Load() - before; got != 1 {
		t.Fatalf("counter moved by %d, want 1", got)
	}
}

func TestTheMissingCountIsInTheMetrics(t *testing.T) {
	app, _ := newTestApp(t)
	t.Setenv("SUMMAREADER_METRICS_TOKEN", "sesame")
	body := scrape(t, app, "sesame").Body.String()
	if !strings.Contains(body, "# TYPE summareader_server_blobs_missing_total counter") {
		t.Fatalf("no missing counter in:\n%s", body)
	}
}

// Puts n pictures in an account, for the guards against a volume that came
// back without its files.
func manyBlobs(t *testing.T, app core.App, account string, n int) {
	t.Helper()
	for i := 0; i < n; i++ {
		if err := putBlob(app, account, fmt.Sprintf("p-%d", i), "x"); err != nil {
			t.Fatal(err)
		}
	}
}

func rowCount(t *testing.T, app core.App, account string) int64 {
	t.Helper()
	n, err := app.CountRecords(collBlobs, dbx.HashExp{"account": account})
	if err != nil {
		t.Fatal(err)
	}
	return n
}

// A data.db restored without blobs/, or a volume mounted wrong: every file is
// absent, and dropping every row would make a later restore of the files
// match nothing.
func TestTheCheckDropsNothingWhenThePicturesDirectoryIsGone(t *testing.T) {
	app, account := newTestApp(t)
	manyBlobs(t, app, account, 3)
	if err := os.RemoveAll(blobsDir(app)); err != nil {
		t.Fatal(err)
	}
	if n := checkBlobFiles(app); n != 0 {
		t.Fatalf("dropped %d with the pictures directory gone", n)
	}
	if got := rowCount(t, app, account); got != 3 {
		t.Fatalf("%d rows left, want 3", got)
	}
	if got := blobsMissingHeld.Load(); got != 3 {
		t.Fatalf("held %d, want 3", got)
	}
}

func TestTheCheckDropsNothingWhenMostFilesAreGone(t *testing.T) {
	app, account := newTestApp(t)
	manyBlobs(t, app, account, 20)
	for i := 0; i < 11; i++ {
		if err := os.Remove(blobPath(app, account, fmt.Sprintf("p-%d", i))); err != nil {
			t.Fatal(err)
		}
	}
	if n := checkBlobFiles(app); n != 0 {
		t.Fatalf("dropped %d of a library mostly gone", n)
	}
	if got := rowCount(t, app, account); got != 20 {
		t.Fatalf("%d rows left, want 20", got)
	}
	if got := blobsMissingHeld.Load(); got != 11 {
		t.Fatalf("held %d, want 11", got)
	}
	// A run that finds the files back holds nothing any more.
	for i := 0; i < 11; i++ {
		os.WriteFile(blobPath(app, account, fmt.Sprintf("p-%d", i)), []byte("x"), 0o600)
	}
	checkBlobFiles(app)
	if got := blobsMissingHeld.Load(); got != 0 {
		t.Fatalf("held %d after the files came back", got)
	}
}

func TestTheCheckStillDropsAFewMissingFiles(t *testing.T) {
	app, account := newTestApp(t)
	manyBlobs(t, app, account, 20)
	for i := 0; i < 10; i++ {
		if err := os.Remove(blobPath(app, account, fmt.Sprintf("p-%d", i))); err != nil {
			t.Fatal(err)
		}
	}
	if n := checkBlobFiles(app); n != 10 {
		t.Fatalf("dropped %d, want 10", n)
	}
	if got := blobsMissingHeld.Load(); got != 0 {
		t.Fatalf("held %d, want 0", got)
	}
}

// A download is one picture and cannot tell one lost file from a lost
// volume, except by the account's directory.
func TestADownloadWithTheAccountDirectoryGoneKeepsTheRow(t *testing.T) {
	app, account := newTestApp(t)
	if err := putBlob(app, account, "a", "x"); err != nil {
		t.Fatal(err)
	}
	removeAccountBlobs(app, account)
	if _, err := getBlob(app, account, "a"); err == nil {
		t.Fatal("served a picture with no file")
	}
	if exists, _ := blobRowExists(app, account, "a"); !exists {
		t.Fatal("the row was dropped with its whole directory gone")
	}
}

// Card 1223: many pictures in one request, their files synced together and
// their rows committed in one transaction.

func TestABatchStoresEachPictureOnceAndSkipsTheStoredOnes(t *testing.T) {
	app, account := newTestApp(t)
	if err := putBlob(app, account, "a", "first"); err != nil {
		t.Fatal(err)
	}
	batch := []blobUpload{{"a", "again"}, {"b", "bee"}, {"c", "sea"}, {"c", "sea"}}
	if err := putBlobs(app, account, batch); err != nil {
		t.Fatal(err)
	}
	for name, want := range map[string]string{"a": "first", "b": "bee", "c": "sea"} {
		if got, err := getBlob(app, account, name); err != nil || got != want {
			t.Errorf("%s reads back %q, %v", name, got, err)
		}
		if row := blobRow(t, app, account, name); row.GetInt("size") != len(want) {
			t.Errorf("%s row size %d", name, row.GetInt("size"))
		}
	}
	if n, _ := app.CountRecords(collBlobs); n != 3 {
		t.Fatalf("%d rows, want 3", n)
	}
}

// The test the durability order is for: one file of the batch cannot be
// written, and no row of the batch is committed, so none names a file that is
// not there.
func TestAFileFailingMidBatchCommitsNoRow(t *testing.T) {
	app, account := newTestApp(t)
	// A non-empty directory where one picture's file belongs: its rename fails.
	if err := os.MkdirAll(filepath.Join(blobPath(app, account, "blocked"), "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	batch := []blobUpload{{"one", "1"}, {"blocked", "2"}, {"three", "3"}}
	if err := putBlobs(app, account, batch); err == nil {
		t.Fatal("the batch was taken")
	}
	if n, _ := app.CountRecords(collBlobs); n != 0 {
		t.Fatalf("%d rows committed", n)
	}
}

func TestABatchWhoseFileAWipeTookCommitsNoRow(t *testing.T) {
	app, account := newTestApp(t)
	afterBlobFile = func() { os.Remove(blobPath(app, account, "two")) }
	t.Cleanup(func() { afterBlobFile = func() {} })

	err := putBlobs(app, account, []blobUpload{{"one", "1"}, {"two", "2"}})
	if !errors.Is(err, ErrWipeRunning) {
		t.Fatalf("err = %v, want ErrWipeRunning", err)
	}
	if n, _ := app.CountRecords(collBlobs); n != 0 {
		t.Fatalf("%d rows committed", n)
	}
}

// Each picture fits alone; together they do not.
func TestABatchIsChargedWhole(t *testing.T) {
	app, account := newTestApp(t)
	setQuota(t, app, account, 50)
	batch := []blobUpload{{"x", strings.Repeat("x", 30)}, {"y", strings.Repeat("y", 30)}}
	if err := putBlobs(app, account, batch); !errors.Is(err, ErrQuotaExceeded) {
		t.Fatalf("err = %v, want ErrQuotaExceeded", err)
	}
	if n, _ := app.CountRecords(collBlobs); n != 0 {
		t.Fatalf("%d rows committed", n)
	}
}

func TestABatchOutsideTheLimitsWritesNothing(t *testing.T) {
	app, account := newTestApp(t)
	tooMany := make([]blobUpload, maxBlobBatch+1)
	for i := range tooMany {
		tooMany[i] = blobUpload{fmt.Sprintf("p%d", i), "x"}
	}
	half := strings.Repeat("h", maxBlobBytes/2+1)
	for _, c := range []struct {
		batch []blobUpload
		want  error
	}{
		{tooMany, ErrBatchTooLarge},
		{[]blobUpload{{"h1", half}, {"h2", half}}, ErrBatchTooLarge},
		{[]blobUpload{{"fine", "x"}, {"../up", "x"}}, ErrBadBlobName},
	} {
		if err := putBlobs(app, account, c.batch); !errors.Is(err, c.want) {
			t.Errorf("err = %v, want %v", err, c.want)
		}
	}
	if _, err := os.Stat(blobsDir(app)); !os.IsNotExist(err) {
		t.Fatalf("something was written: %v", err)
	}
}
