package main

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/pocketbase/pocketbase/core"
)

// started is when this process came up, for the uptime gauge and so a
// Prometheus can tell a counter reset from a rollback.
var started = time.Now()

// The token a scraper must present: SUMMAREADER_METRICS_TOKEN, or
// `metrics_token` in the config file when the environment is silent.
//
// Empty means the endpoint is off. Off by default and never derived from a
// device token: a scraper is not a device, and a monitoring system holding a
// credential that can also read the log is a monitoring system that has the
// library.
//
// Read per request rather than once, so the environment still decides at the
// moment it is asked — which is what the tests rely on and what a `docker
// compose up` with a new value gets without a rebuild.
func metricsToken() string {
	if token := strings.TrimSpace(os.Getenv("SUMMAREADER_METRICS_TOKEN")); token != "" {
		return token
	}
	return strings.TrimSpace(settings.MetricsToken)
}

// What the server can honestly say about itself.
//
// **It holds ciphertext and knows it.** Everything here is a count, a byte
// total or an age — there is nothing about what any entry contains, because
// the server cannot read one and this endpoint must not become the reason it
// starts wanting to. Per-account rows are labelled by account id, which the
// operator already has in the admin interface.
func handleMetrics(e *core.RequestEvent) error {
	want := metricsToken()
	if want == "" {
		return e.NotFoundError("", nil)
	}
	token := strings.TrimPrefix(e.Request.Header.Get("Authorization"), "Bearer ")
	if subtleCompare(strings.TrimSpace(token), want) != 1 {
		return e.UnauthorizedError("", nil)
	}

	var out strings.Builder
	metric := func(name, help, kind string, samples map[string]float64) {
		fmt.Fprintf(&out, "# HELP %s %s\n# TYPE %s %s\n", name, help, name, kind)
		for labels, value := range samples {
			fmt.Fprintf(&out, "%s%s %g\n", name, labels, value)
		}
	}

	// The database half comes from the pass in stats.go, at most a minute
	// old, so a scraper polling every 15 seconds costs no reading at all. The
	// process half below is read live, because it costs nothing.
	stats, err := statsFor(e.App)
	if err == nil {
		metric("summareader_server_accounts", "Accounts on this server.", "gauge",
			map[string]float64{"": float64(stats.Accounts)})
		metric("summareader_server_devices", "Devices enrolled, across accounts.",
			"gauge", map[string]float64{"": float64(stats.Devices)})
		metric("summareader_server_log_entries", "Entries in the sync log.",
			"gauge", map[string]float64{"": float64(stats.Entries)})
		metric("summareader_server_blobs", "Blobs held.", "gauge",
			map[string]float64{"": float64(stats.Blobs)})

		// What it all weighs. The payload is the encrypted body, so this is the
		// number that decides whether a disk is big enough — the only size
		// question the operator can answer without reading anything.
		metric("summareader_server_stored_bytes", "Ciphertext held, by kind.",
			"gauge", map[string]float64{
				`{kind="entries"}`: float64(stats.EntryBytes),
				`{kind="blobs"}`:   float64(stats.BlobBytes),
			})

		// Per account, because "the server is full" is never the useful form of
		// that question — "which library grew" is.
		entries := map[string]float64{}
		size := map[string]float64{}
		for account, n := range stats.AccountEntries {
			label := fmt.Sprintf("{account=%q}", account)
			entries[label] = float64(n)
			size[label] = float64(stats.AccountBytes[account])
		}
		metric("summareader_server_account_entries", "Log entries per account.",
			"gauge", entries)
		metric("summareader_server_account_bytes", "Ciphertext per account.",
			"gauge", size)

		// When the numbers above were taken, so a dashboard can tell a flat
		// line from a cache that stopped refreshing.
		metric("summareader_server_stats_computed_timestamp_seconds",
			"When the database counts were last computed.", "gauge",
			map[string]float64{"": float64(stats.ComputedAt.Unix())})
	}

	// The database files as they sit on disk, write-ahead log included. Not
	// the same number as stored_bytes: that is the ciphertext the devices
	// sent, this is what the volume has to hold, indexes and free pages and
	// PocketBase's own log database with it.
	onDisk := map[string]float64{}
	for _, name := range []string{"data", "auxiliary"} {
		var size int64
		for _, suffix := range []string{".db", ".db-wal", ".db-shm"} {
			if info, err := os.Stat(filepath.Join(e.App.DataDir(), name+suffix)); err == nil {
				size += info.Size()
			}
		}
		onDisk[`{file="`+name+`"}`] = float64(size)
	}
	metric("summareader_server_database_bytes",
		"Size of the database files on disk, write-ahead log included.", "gauge", onDisk)

	// The process. Standard names, because every dashboard written for a Go
	// service expects these spellings.
	var mem runtime.MemStats
	runtime.ReadMemStats(&mem)
	metric("process_resident_memory_bytes", "Memory this process is holding.",
		"gauge", map[string]float64{"": float64(mem.Sys)})
	// The filesystem the database lives on: what an alert on a filling disk
	// needs, on any host rather than only where Kubernetes reports volumes.
	if total, free, ok := diskSpace(e.App.DataDir()); ok {
		metric("summareader_server_disk_bytes",
			"The filesystem holding the database: its size, and the space still free.",
			"gauge", map[string]float64{`{kind="total"}`: total, `{kind="free"}`: free})
	}
	if cpu, ok := cpuSeconds(); ok {
		metric("process_cpu_seconds_total", "CPU time this process has used, user and system.",
			"counter", map[string]float64{"": cpu})
	}
	// Files on the volume that no row named, removed by the daily sweep. A
	// count that keeps climbing means uploads or wipes keep dying halfway.
	metric("summareader_server_blob_orphans_removed_total",
		"Picture files removed because no row named them.", "counter",
		map[string]float64{"": float64(blobOrphansRemoved.Load())})
	// Rows dropped because their file was missing or the wrong size, by the
	// daily check or a download. Anything above zero is a volume that lost
	// pictures: a disk fault, a partial restore, a hand that tidied it.
	metric("summareader_server_blobs_missing_total",
		"Picture rows dropped because their file was missing or the wrong size.", "counter",
		map[string]float64{"": float64(blobsMissing.Load())})
	// Rows the last check found faulty and did not drop, because too many of
	// an account's were at once. Above zero, the volume has lost its pictures
	// or is not the one it should be, and someone has to look.
	metric("summareader_server_blobs_missing_held",
		"Picture rows the last check found faulty and held back, too many at once to drop.", "gauge",
		map[string]float64{"": float64(blobsMissingHeld.Load())})
	metric("go_goroutines", "Goroutines currently running.", "gauge",
		map[string]float64{"": float64(runtime.NumGoroutine())})
	// Always 1; the version is the label, which is how a dashboard shows text.
	metric("summareader_server_build_info", "The version this server runs.", "gauge",
		map[string]float64{`{version="` + version + `"}`: 1})
	metric("process_start_time_seconds", "When this process started.", "gauge",
		map[string]float64{"": float64(started.Unix())})
	metric("summareader_server_uptime_seconds", "How long it has been up.",
		"gauge", map[string]float64{"": time.Since(started).Seconds()})

	e.Response.Header().Set("Content-Type",
		"text/plain; version=0.0.4; charset=utf-8")
	_, err = e.Response.Write([]byte(out.String()))
	return err
}

// Length-constant comparison, the same rule the device tokens get: comparing
// secrets with == leaks where they first differ to anybody who can time it.
func subtleCompare(a, b string) int {
	if len(a) != len(b) {
		return 0
	}
	var diff byte
	for i := 0; i < len(a); i++ {
		diff |= a[i] ^ b[i]
	}
	if diff == 0 {
		return 1
	}
	return 0
}
