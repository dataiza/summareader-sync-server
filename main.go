// Command summareader-sync-server is the one sync implementation.
//
// There is one deployment: the one somebody runs themselves. No cloud edition,
// and no hosted service to sign up for — the app says so publicly, and this
// comment said the opposite for long enough to be worth correcting out loud.
//
// That is only sustainable because the server is deliberately incapable: it
// stores opaque ciphertext against sequence numbers and never learns what any
// of it means.
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/pocketbase/pocketbase"
	"github.com/pocketbase/pocketbase/core"
	"github.com/spf13/cobra"
)

// Set by --supervisor-pid. Zero when nobody is supervising, which is every way
// of starting this server but one: see supervise.go.
var supervisorPID int

// Set by --no-announce. Some networks would rather nothing multicast at all,
// and a hosted instance has no reason to shout on the network it happens to
// sit in.
var noAnnounce bool

// Set by --announce-ip: the address mDNS carries instead of the machine's own.
var announceIP string

// Set by --public-url: the address a pairing code names. Read by the pairing
// page, not by anything here.
var publicURL string

// Set by --tls-cert and --tls-key: a certificate to serve instead of the
// self-signed one. See newCertSource.
var tlsCert, tlsKey string

// Held for the life of the process. See the comment in OnServe.
var stopAnnouncing = func() {}

// What the config file and the environment said, read once at startup. The
// flags are still cobra's, and still win: everything here is only a default.
var settings Config

// Who is waiting to be told something arrived. See hints.go.
var waiting = newHints()

func main() {
	// Before the config file is read and before PocketBase exists, which
	// opens the database for every command it knows: see service.go.
	if len(os.Args) > 1 && os.Args[1] == "service" {
		os.Exit(runServiceCommand(os.Args[1:]))
	}
	// Asked now, while nothing has started: started by the service manager,
	// the server must answer it, or Windows ends the process as hung.
	asWindowsService := runningAsWindowsService()

	var err error
	settings, err = resolveConfig(os.Args, os.Getenv)
	if err != nil {
		// Refused, not ignored. A config file that exists and does not parse
		// is somebody's settings, and starting anyway on the defaults means a
		// server quietly listening somewhere other than where it was told to.
		log.Fatal(err)
	}

	dataDir := defaultDataDir()
	if settings.Dir != "" {
		dataDir = settings.Dir
	}
	app := pocketbase.NewWithConfig(pocketbase.Config{
		DefaultDataDir: dataDir,
		// PocketBase's banner announces http:// whatever the listener does,
		// and since card 713 that is never the whole truth. The line printed
		// in OnServe says what is actually being served, and how to check it.
		HideStartBanner: true,
	})

	app.OnBootstrap().BindFunc(func(e *core.BootstrapEvent) error {
		if err := e.Next(); err != nil {
			return err
		}
		if err := ensureSchema(e.App); err != nil {
			return err
		}
		return applyServerName(e.App)
	})

	app.OnServe().BindFunc(func(e *core.ServeEvent) error {
		if err := registerRoutes(e); err != nil {
			return err
		}

		// Which database this is, said out loud, once.
		//
		// The window asks where the library should go on its first run. A
		// server started over ssh has nobody to ask, so it takes the default
		// and says which one it took and who decided — that is the whole of
		// the headless half of the same question. Before this, "the server
		// answers perfectly and knows nothing" was a support conversation
		// rather than a line in the log.
		//
		// e.App.DataDir() rather than the variable above, so this reports
		// what PocketBase actually opened, including an explicit --dir that
		// cobra parsed after the default was computed.
		log.Printf("library in %s (%s)", e.App.DataDir(), dataDirDecidedBy())

		// Findable on a local network, so self-hosting does not begin with
		// reading an IP address off a router. Only ever a convenience: the
		// address still works, and a server that could not announce itself
		// says so and carries on.
		//
		// Kept in a variable that outlives this function rather than deferred
		// into it. OnServe fires *before* serving starts and returns straight
		// away, so a deferred shutdown here unregistered the announcement
		// about a millisecond after making it — which looked exactly like
		// success in the log and was invisible to every browser on the
		// network. The process exiting is what withdraws it.
		if !noAnnounce {
			stopAnnouncing = announce(e.Server.Addr, e.App.Settings().Meta.AppName, announceIP,
				strings.TrimRight(publicURL, "/"))
		}

		// TLS on the listener rather than through PocketBase's own https
		// support, which exists to fetch a certificate from an authority for a
		// public domain name — the one thing a server on a home network has
		// not got. PocketBase serves whatever listener it is handed, and this
		// one decrypts. Card 713.
		//
		// A configured certificate is issued for a name, and a pairing code
		// carrying no fingerprint names only publicURL. Without one the code
		// would name whatever host the request came in on, which the
		// certificate need not cover.
		source, err := newCertSource(e.App.DataDir(), tlsCert, tlsKey)
		if err != nil {
			return err
		}
		publicCertificate = configuredCertificate()
		if publicCertificate && publicURL == "" {
			return errPublicCertificateNeedsURL
		}
		if publicCertificate {
			cert, _ := source.GetCertificate(nil)
			if err := certificateCovers(cert, publicURL); err != nil {
				return err
			}
		}
		addr := e.Server.Addr
		if addr == "" {
			addr = "127.0.0.1:8090"
		}
		raw, err := net.Listen("tcp", addr)
		if err != nil {
			return err
		}
		e.Listener = secureListener(raw, source.GetCertificate, insecureHTTP)
		// No first-run link to create an administrator. PocketBase prints one
		// on every start while there is none, with a token that makes whoever
		// reads the log a superuser, and a server's log is read by more people
		// than should be. The dashboard answers only on this machine anyway;
		// `superuser create` makes the account, as RUNNING.md says.
		e.InstallerFunc = nil
		// Printed every start, because it is what somebody compares against
		// the question a device asks, and the log is where they will look.
		// A configured certificate is checked by an authority, not by eye,
		// so its line says where it came from and when it runs out instead.
		if publicCertificate {
			cert, _ := source.GetCertificate(nil)
			log.Printf("serving https on %s; certificate from %s, expires %s",
				addr, tlsCert, cert.Leaf.NotAfter.Format(time.RFC3339))
		} else {
			log.Printf("serving https on %s; certificate fingerprint (SHA-256) %s",
				addr, displayFingerprint(source.Fingerprint()))
		}
		if insecureHTTP {
			log.Printf("also answering plain http on the same port " +
				"(--insecure-http): tokens from devices still using it cross " +
				"the network readable by anyone on it")
		}

		// Here rather than in main, because only the invocation that listens
		// holds an address worth giving up: `first-device` is over in a second
		// and has no console watching it either way.
		if supervisorPID > 0 {
			go superviseParent(supervisorPID)
		}

		// Here and not at bootstrap, for the same reason: `first-device` has
		// no pictures to move and no day to sweep in.
		startBlobUpkeep(e.App)
		startInviteSweep(e.App)

		return e.Next()
	})

	registerCommands(app)

	// A persistent flag on the root, not a flag on `serve`.
	//
	// The obvious version — Find("serve") and add a flag to it — compiles,
	// runs, reports no error and does nothing: PocketBase registers `serve`
	// inside Start(), so the lookup fails here and the `if` quietly skips.
	// The flag was documented and unusable, which is worse than absent.
	app.RootCmd.PersistentFlags().BoolVar(&noAnnounce, "no-announce",
		settings.NoAnnounce,
		"do not advertise this server on the local network")

	// Both on the root for the reason above.
	app.RootCmd.PersistentFlags().StringVar(&announceIP, "announce-ip",
		settings.AnnounceIP,
		"announce this IP on the local network instead of the machine's own")
	app.RootCmd.PersistentFlags().StringVar(&publicURL, "public-url",
		settings.PublicURL,
		"the address a pairing code carries, e.g. https://sync.example:8099")

	// Both on the root for the reason above.
	app.RootCmd.PersistentFlags().StringVar(&tlsCert, "tls-cert",
		settings.TLSCert,
		"serve this PEM certificate instead of the self-signed one (with --tls-key)")
	app.RootCmd.PersistentFlags().StringVar(&tlsKey, "tls-key",
		settings.TLSKey,
		"the PEM key for --tls-cert")

	// Who to stop with. A persistent flag on the root for the reason above, and
	// passed only by a console that started this server as its own child — a
	// unit's server is meant to outlive every window.
	// Plain HTTP beside TLS, on the same port, for devices whose app cannot
	// speak TLS yet. One transition release; see secureListener. Card 713.
	app.RootCmd.PersistentFlags().BoolVar(&insecureHTTP, "insecure-http",
		settings.InsecureHTTP,
		"also answer plain http on the same port, for devices not yet updated")

	app.RootCmd.PersistentFlags().IntVar(&supervisorPID, "supervisor-pid", 0,
		"stop when this process is gone (0: nobody is supervising)")

	// What this server calls itself. Display only — the identity `/instance`
	// answers with is generated and stored, so two servers may share a name
	// without a device mistaking one for the other.
	app.RootCmd.PersistentFlags().StringVar(&settings.Name, "name",
		settings.Name,
		"what this server calls itself (default: Acme)")

	// Registered so cobra accepts it; the value was read before cobra existed,
	// by configPath, because the file has to be found before the flags it
	// supplies defaults for are parsed.
	app.RootCmd.PersistentFlags().String("config", "",
		"path to the JSON config file (default: "+configName+" beside --dir)")

	// The bind address out of the file or the environment, as a default rather
	// than an override: --http is PocketBase's own flag and is added to
	// `serve` inside Start(), so there is nowhere to set its default from
	// here. Appending is the same thing done earlier — an explicit --http is
	// already in argv, wins, and this does not run.
	if settings.HTTP != "" && isServe(os.Args) && !hasArg(os.Args, "--http") {
		os.Args = append(os.Args, "--http="+settings.HTTP)
	}

	// No web page may call this server, unless --origins says which may. Card
	// 712. PocketBase reads an empty --origins as "*", so the default has to
	// be a value no browser ever sends as an origin rather than no value at
	// all. Nothing that talks to this server is a web page — the app and the
	// console both speak HTTP directly and never ask about CORS — so the only
	// pages a wildcard served were somebody else's.
	if isServe(os.Args) && !hasArg(os.Args, "--origins") {
		os.Args = append(os.Args, "--origins=none")
	}

	start := app.Start
	if asWindowsService {
		start = func() error { return runWindowsService(app) }
	}
	if err := start(); err != nil {
		log.Fatal(err)
		os.Exit(1)
	}
}

// Where the database goes when nothing says otherwise.
//
// PocketBase's own default is a pb_data beside the executable, which is right
// for a binary sitting in a checkout and wrong for one double-clicked: inside
// a macOS .app or under Program Files, the directory next to the executable is
// read-only, or shared between everyone who logs in. Every launch path shipped
// here — the scripts, the unit, the container — passes --dir anyway, and an
// explicit --dir still wins over this, so this only decides what a bare
// `serve` does. An empty string leaves PocketBase's own default alone rather
// than inventing a directory out of a failure.
// Whether this invocation is the one that listens. `--http` belongs to
// `serve` alone, and handing it to `first-device` is an unknown-flag error.
func isServe(args []string) bool {
	skip := false
	for _, arg := range args[1:] {
		if skip {
			skip = false
			continue
		}
		if strings.HasPrefix(arg, "-") {
			// `--dir /data serve` puts the value where the subcommand would
			// be. Only the flags that take one, and only in the separated
			// spelling — `--dir=/data` carries its own value.
			skip = !strings.Contains(arg, "=") &&
				(arg == "--dir" || arg == "--config" || arg == "--http" ||
					arg == "--encryptionEnv")
			continue
		}
		return arg == "serve"
	}
	return false
}

// Where the database goes when nobody says.
//
// The **data** directory, not the config one. This used to be
// os.UserConfigDir(), which put a SQLite database holding an account and every
// device token under ~/.config — a directory meant for small editable files
// you would happily keep in version control. Meanwhile scripts/install.sh has
// always used ~/.local/share, and run.sh and both compose files use ./pb_data,
// so the systemd install, the window and a bare binary each opened a different
// database and nothing anywhere said so.
//
// Go has no os.UserDataDir, and adding a dependency for eight lines is the
// wrong trade. Darwin and Windows have no separate data location worth the
// name — ~/Library/Application Support and %AppData% are where both belong —
// so those reuse os.UserConfigDir()'s answer, and only Linux differs. On macOS
// that makes the new default identical to the old one, which is the tidiest
// possible migration: there is not one.
//
// Empty only when there is no home directory at all, which PocketBase answers
// with ./pb_data beside the executable.
func defaultDataDir() string {
	if dir := xdgDataHome(); dir != "" {
		return filepath.Join(dir, "summareader-sync")
	}
	base, err := os.UserConfigDir()
	if err != nil {
		return ""
	}
	return filepath.Join(base, "summareader-sync")
}

// Who chose the data directory, for the line printed at startup.
//
// Not a value, a provenance: "it is here" answers half the question somebody
// asks when a library looks empty, and "because the config file says so"
// answers the other half — which is the one that tells them where to go and
// change it.
//
// --dir is not distinguished from the default here. It is on the command line
// somebody just typed, so it is the one source that needs no explaining.
func dataDirDecidedBy() string {
	switch {
	case os.Getenv("SUMMAREADER_DIR") != "":
		return "SUMMAREADER_DIR"
	case settings.Dir != "":
		return "the config file"
	default:
		return "the default"
	}
}

// XDG_DATA_HOME, or the ~/.local/share the spec says to assume, on the
// platforms where that means anything. Empty everywhere else, so the caller
// falls back.
//
// A relative XDG_DATA_HOME is ignored rather than honoured: the specification
// says it must be absolute, and resolving a relative one against the working
// directory is how a server started from two different shells ends up with two
// databases.
func xdgDataHome() string {
	if runtime.GOOS == "darwin" || runtime.GOOS == "windows" {
		return ""
	}
	if set := os.Getenv("XDG_DATA_HOME"); filepath.IsAbs(set) {
		return set
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return ""
	}
	return filepath.Join(home, ".local", "share")
}

// pbSkipSuccessLogKey is the request-event key PocketBase's activity logger
// checks before writing a row. The package keeps it unexported, so it is
// spelled out here; TestBlobsAndBatchesLogOnlyFailures notices if an upgrade
// renames it.
const pbSkipSuccessLogKey = "__skipSuccessActivityLogger"

// logOnlyFailures keeps a request out of PocketBase's request log unless it
// was refused or failed.
//
// A first sync sends tens of thousands of blobs and batches, and a row for
// each one made the log database the larger of the two and added a write to
// every upload. apis.SkipSuccessActivityLog is not used because it counts as
// failed only a handler that returns an error, and ours answer a refusal with
// a written 4xx or 5xx and no error, so it would have dropped those as well.
func logOnlyFailures(e *core.RequestEvent) error {
	err := e.Next()
	if err == nil && e.Status() < http.StatusBadRequest {
		e.Set(pbSkipSuccessLogKey, true)
	}
	return err
}

// The five operations, frozen.
//
// append, readFrom, putBlob, getBlob, subscribe. Nothing else is offered, and
// that is the point: "query by tag" or "count unread" would double the work
// permanently and mean building a database twice, once per backend. Anything
// the client needs beyond these five, it computes locally from what it has
// already decrypted.
func registerRoutes(e *core.ServeEvent) error {
	// Not one of ours: PocketBase's own routes, kept to this machine. See
	// lockdown.go. None of the routes below live under /api/ or /_/, so none
	// of them is affected.
	bindLocalOnly(e)

	e.Router.POST("/append", handleAppend)
	// The same operation, many at a time. A first sync is thousands of
	// records and one POST each was the whole of its cost: the work per
	// record is a third of a millisecond, the round-trip to reach it is
	// twenty or more.
	e.Router.POST("/append-batch", handleAppendBatch).BindFunc(logOnlyFailures)
	e.Router.GET("/from/{seq}", handleReadFrom)
	e.Router.PUT("/blob/{name}", handlePutBlob).BindFunc(logOnlyFailures)
	e.Router.GET("/blob/{name}", handleGetBlob).BindFunc(logOnlyFailures)
	// putBlob many at a time, as /append-batch is append. On a networked
	// volume each picture's file sync costs about 40 ms, and syncs made
	// together share it; one request per picture could only ever have six in
	// flight. Card 1223.
	e.Router.POST("/blob-batch", handlePutBlobBatch).BindFunc(logOnlyFailures)
	e.Router.GET("/subscribe", handleSubscribe)

	// Deletion is a separate, deliberate operation — never folded into
	// switching servers and never into closing an account.
	e.Router.POST("/wipe", handleWipe)

	// Provisioning. Not part of the five-operation sync contract — these are
	// about who may sync at all, not about moving data.
	e.Router.POST("/enroll", handleEnroll)
	e.Router.POST("/accounts", handleCreateAccount)
	// What a typed recovery code must later prove. Set by a device that
	// already has a token, at the moment it mints the code.
	e.Router.POST("/recovery", handleSetJoinVerifier)
	// The one route with no token. It cannot have one: this is a device
	// holding nothing but a server address and a code someone typed, and
	// requiring a credential to obtain a credential is the gap it exists to
	// close. What it takes instead is proof of the code — see provision.go.
	e.Router.POST("/join", handleJoin)
	// What a signed join signs: issued to anybody, good once, for two
	// minutes. Card 713; see join.go.
	e.Router.GET("/join/nonce", handleJoinNonce)
	// What happened to the account that its devices should hear about —
	// a new device, a new recovery code, a wipe. Card 715; see events.go.
	e.Router.GET("/events", handleEvents)
	e.Router.GET("/devices", handleListDevices)
	e.Router.POST("/revoke", handleRevoke)
	e.Router.POST("/rename", handleRename)
	// What the caller's library is called, for the operator's screens.
	e.Router.POST("/library", handleRenameLibrary)
	// Deleting it, by one of its own devices. Card 1209.
	e.Router.DELETE("/library", handleDeleteLibrary)

	// The operator's own routes, on the operator's own credential. Renaming
	// and revoking exist on /rename and /revoke already, but those answer a
	// *device* token and act on the caller — which the terminal and the
	// console window do not have and are not. Somebody running the server had
	// no way to do either, on a box they own.
	e.Router.POST("/operator/rename", handleOperatorRename)
	e.Router.POST("/operator/revoke", handleOperatorRevoke)
	e.Router.POST("/operator/resume", handleOperatorResume)
	e.Router.POST("/operator/remove", handleOperatorRemove)
	e.Router.POST("/operator/wipe", handleOperatorWipe)
	e.Router.GET("/operator/wipe", handleOperatorWipeProgress)
	// One library, with its devices; the other libraries stay. Card 1203.
	e.Router.DELETE("/operator/libraries/{id}", handleOperatorDeleteLibrary)

	// The web page, where there is no console; see webpage.go. Its files:
	// no auth of their own, off when no operator token is set. "{$}" makes
	// the root alone the page: a plain "/" would be the fallback for every
	// path nothing else claims. A bundle that would take one of the routes
	// here is refused, and the server with it.
	if err := registerWebRoutes(e); err != nil {
		return fmt.Errorf("web page: %w", err)
	}
	// The page's old address.
	e.Router.GET("/pair", handlePairRedirect)
	// The fingerprint to compare with the log, and the idle limit.
	e.Router.GET("/operator/pairing", handlePairingState)
	// A one-time code a device spends on /accounts to make its library, and
	// every unspent one cancelled. Card 1199; see invites.go.
	e.Router.POST("/operator/invites", handleIssueInvite)
	e.Router.DELETE("/operator/invites", handleCancelInvites)
	// Every device, for the page's list; its buttons use the routes above.
	e.Router.GET("/operator/devices", handleOperatorDevices)
	// Each setting with the layer that decided it, and the safe ones writable.
	e.Router.GET("/operator/config", handleConfigGet)
	e.Router.PUT("/operator/config", handleConfigPut)

	// Not part of the contract — it exists so a client can tell "wrong URL"
	// from "right URL, no data", which §9.3 turns into four different prompts.
	e.Router.GET("/instance", handleInstance)

	// Also not part of the contract, and off unless SUMMAREADER_METRICS_TOKEN
	// is set. A monitoring system is not a device and does not get a device
	// token: one credential that can both scrape and read the log is a
	// monitoring system that has the library.
	e.Router.GET("/metrics", handleMetrics)

	// The desktop window's one request, on the same credential and under the
	// same rule: counts, names and timestamps, nothing about what is in an
	// entry. See overview.go for why it is neither /metrics nor /devices.
	e.Router.GET("/overview", handleOverview)
	return nil
}

// authenticate resolves the caller's token, or says why it could not.
//
// It returns an error rather than a bare false because there are two ways to
// fail and they are not the caller's fault in equal measure: a token that
// matches nothing is theirs, a lookup that could not run is ours. Every
// handler wants the same pair, so the split lives here and authFailed turns
// it into the response.
func authenticate(e *core.RequestEvent) (accountID, deviceID string, err error) {
	token := e.Request.Header.Get("Authorization")
	const prefix = "Bearer "
	if len(token) > len(prefix) && token[:len(prefix)] == prefix {
		token = token[len(prefix):]
	}

	accountID, deviceID, err = accountForToken(e.App, token)
	if err != nil {
		return "", "", err
	}

	// Every authenticated request, and only after the token resolved: a
	// rejected one must leave no trace, or the column becomes a log of who has
	// been guessing tokens. Coarse and best-effort — see seen.go. Both ways of
	// failing above return before reaching here, so a broken lookup writes no
	// more than a guessed token does.
	touchDevice(e.App, deviceID, time.Now(), e.Request.UserAgent())

	return accountID, deviceID, nil
}

// What a device is told when its token could not be checked.
//
// It says the server failed and stops. The error underneath names the
// collection and the filter it was running, which is the shape of our
// database and no business of a caller holding a token we could not read.
// The wording is what a person can act on: waiting is the right thing to do,
// and re-pairing — what a 401 makes a device suggest — is not.
var lookupError = map[string]string{
	"error": "the server could not check this device right now — it is a " +
		"fault on the server, not a problem with this device; try again " +
		"shortly, and tell whoever runs this server if it persists",
}

// authFailed is the one place a failed authenticate becomes a response.
//
// 401 keeps the wording it has always had, to the byte: a device matches on
// it to tell a real refusal from the one a proxy in front of the server
// invents, and a reworded refusal would read as the proxy's.
func authFailed(e *core.RequestEvent, err error) error {
	if errors.Is(err, ErrLookupFailed) {
		return lookupFailed(e, "device token", err)
	}
	return e.JSON(http.StatusUnauthorized, map[string]string{
		"error": "unknown or revoked device",
	})
}

// lookupFailed is the one place a lookup the server could not run becomes a
// response, wherever in a request it happened.
//
// Only here, and to our log: the error underneath names the collection, the
// filter and the id it was asking for, which is the shape of our database
// and no business of a caller. What crosses the wire is the same wording
// whichever lookup broke, because the answer is the same either way.
func lookupFailed(e *core.RequestEvent, what string, err error) error {
	e.App.Logger().Error(what+" lookup failed", "error", err)
	return e.JSON(http.StatusInternalServerError, lookupError)
}

// What a device is told when the account is at its ceiling.
//
// 507 rather than 403 or 429: the request was allowed and well-formed, and
// there is nowhere to put it. The wording is what a person can act on — a
// device that reports "the server refused the request" has told them nothing
// they can do anything about.
var quotaError = map[string]string{
	"error": "this account is full — remove some of the synced copy, or ask " +
		"whoever runs this server for more room",
}

type appendRequest struct {
	Payload string `json:"payload"`
}

type appendResponse struct {
	Seq int64 `json:"seq"`
}

func handleAppend(e *core.RequestEvent) error {
	accountID, deviceID, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}

	// Not between a wipe's batches; see wipeInProgress.
	if wipeRunning(accountID) {
		return wipeInProgress(e)
	}

	var body appendRequest
	if err := e.BindBody(&body); err != nil || body.Payload == "" {
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "payload required",
		})
	}

	seq, err := appendEntry(e.App, accountID, deviceID, body.Payload)
	if err != nil {
		if errors.Is(err, ErrLookupFailed) {
			// The quota check reads the account again, and a read that could
			// not run is not an account that is gone. Answered as one, a
			// database that was merely busy told a working device it was no
			// longer paired.
			return lookupFailed(e, "account quota", err)
		}
		if errors.Is(err, ErrNoAccount) {
			return e.JSON(http.StatusUnauthorized, map[string]string{
				"error": "unknown account",
			})
		}
		if errors.Is(err, ErrQuotaExceeded) {
			return e.JSON(http.StatusInsufficientStorage, quotaError)
		}
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "append failed",
		})
	}

	// Everyone else on this account, but never the device that just wrote:
	// it knows, and telling it would sync in response to itself for ever.
	// After the write and before the response, so a device already waiting is
	// on its way back before this one has finished being answered.
	waiting.post(accountID, deviceID)

	return e.JSON(http.StatusOK, appendResponse{Seq: seq})
}

type appendBatchRequest struct {
	Payloads []string `json:"payloads"`
}

// The last sequence number, and how many were written.
//
// The client needs the count to know the batch was taken whole: seq alone
// cannot distinguish "all 200 written" from a server that wrote fewer.
type appendBatchResponse struct {
	Seq   int64 `json:"seq"`
	Count int   `json:"count"`
}

func handleAppendBatch(e *core.RequestEvent) error {
	accountID, deviceID, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}

	// Not between a wipe's batches; see wipeInProgress.
	if wipeRunning(accountID) {
		return wipeInProgress(e)
	}

	var body appendBatchRequest
	if err := e.BindBody(&body); err != nil || len(body.Payloads) == 0 {
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "payloads required",
		})
	}
	for _, payload := range body.Payloads {
		if payload == "" {
			return e.JSON(http.StatusBadRequest, map[string]string{
				"error": "empty payload in batch",
			})
		}
	}

	seq, err := appendBatch(e.App, accountID, deviceID, body.Payloads)
	if err != nil {
		if errors.Is(err, ErrBatchTooLarge) {
			return e.JSON(http.StatusRequestEntityTooLarge, map[string]any{
				"error": "batch too large",
				"max":   maxBatch,
			})
		}
		if errors.Is(err, ErrLookupFailed) {
			// As in the single append: a read that could not run is not an
			// account that is gone.
			return lookupFailed(e, "account quota", err)
		}
		if errors.Is(err, ErrNoAccount) {
			return e.JSON(http.StatusUnauthorized, map[string]string{
				"error": "unknown account",
			})
		}
		if errors.Is(err, ErrQuotaExceeded) {
			return e.JSON(http.StatusInsufficientStorage, quotaError)
		}
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "append failed",
		})
	}

	// Everyone else on this account, but never the device that just wrote:
	// it knows, and telling it would sync in response to itself for ever.
	// After the write and before the response, so a device already waiting is
	// on its way back before this one has finished being answered.
	waiting.post(accountID, deviceID)

	return e.JSON(http.StatusOK, appendBatchResponse{
		Seq:   seq,
		Count: len(body.Payloads),
	})
}

type readResponse struct {
	Entries []LogEntry `json:"entries"`
}

func handleReadFrom(e *core.RequestEvent) error {
	accountID, _, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}

	after := parseInt(e.Request.PathValue("seq"))
	entries, err := readFrom(e.App, accountID, after, 500)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "read failed",
		})
	}

	// An empty list is a completely ordinary answer and must never read as an
	// error — a client that treats "nothing new" as a failure would either
	// spin or, far worse, conclude the account was wiped.
	return e.JSON(http.StatusOK, readResponse{Entries: entries})
}

type blobRequest struct {
	Payload string `json:"payload"`
}

func handlePutBlob(e *core.RequestEvent) error {
	accountID, _, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}

	// Not between a wipe's batches; see wipeInProgress.
	if wipeRunning(accountID) {
		return wipeInProgress(e)
	}

	name := e.Request.PathValue("name")
	if name == "" {
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "name required",
		})
	}

	var body blobRequest
	if err := e.BindBody(&body); err != nil || body.Payload == "" {
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "payload required",
		})
	}

	if err := putBlob(e.App, accountID, name, body.Payload); err != nil {
		if errors.Is(err, ErrQuotaExceeded) {
			return e.JSON(http.StatusInsufficientStorage, quotaError)
		}
		if errors.Is(err, ErrWipeRunning) {
			return wipeInProgress(e)
		}
		if errors.Is(err, ErrBadBlobName) {
			return e.JSON(http.StatusBadRequest, map[string]string{
				"error": "name not allowed",
			})
		}
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "store failed",
		})
	}
	return e.JSON(http.StatusOK, map[string]string{"name": name})
}

type blobBatchRequest struct {
	Blobs []blobUpload `json:"blobs"`
}

// handlePutBlobBatch is handlePutBlob for many pictures, answered as it is,
// with the count of pictures taken in place of the name.
//
// Optional, as /append-batch is: a server that predates it answers 404, and a
// device takes that as "send them one at a time".
func handlePutBlobBatch(e *core.RequestEvent) error {
	accountID, _, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}

	// Not between a wipe's batches; see wipeInProgress.
	if wipeRunning(accountID) {
		return wipeInProgress(e)
	}

	var body blobBatchRequest
	if err := e.BindBody(&body); err != nil || len(body.Blobs) == 0 {
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "blobs required",
		})
	}
	for _, blob := range body.Blobs {
		if blob.Name == "" || blob.Payload == "" {
			return e.JSON(http.StatusBadRequest, map[string]string{
				"error": "name and payload required",
			})
		}
	}

	if err := putBlobs(e.App, accountID, body.Blobs); err != nil {
		if errors.Is(err, ErrBatchTooLarge) {
			return e.JSON(http.StatusRequestEntityTooLarge, map[string]any{
				"error":     "batch too large",
				"max":       maxBlobBatch,
				"max_bytes": maxBlobBytes,
			})
		}
		if errors.Is(err, ErrQuotaExceeded) {
			return e.JSON(http.StatusInsufficientStorage, quotaError)
		}
		if errors.Is(err, ErrWipeRunning) {
			return wipeInProgress(e)
		}
		if errors.Is(err, ErrBadBlobName) {
			return e.JSON(http.StatusBadRequest, map[string]string{
				"error": "name not allowed",
			})
		}
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "store failed",
		})
	}
	return e.JSON(http.StatusOK, map[string]int{"count": len(body.Blobs)})
}

func handleGetBlob(e *core.RequestEvent) error {
	accountID, _, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}

	payload, err := getBlob(e.App, accountID, e.Request.PathValue("name"))
	if err != nil {
		return e.JSON(http.StatusNotFound, map[string]string{
			"error": "no such blob",
		})
	}
	return e.JSON(http.StatusOK, map[string]string{"payload": payload})
}

// handleSubscribe is a change *hint*, nothing more.
//
// It says "there is something new, come and get it" and carries no payload and
// no count. A count would tell whoever carries the message how much this user
// reads and when, which is exactly what the encryption is for.
//
// # Why it waits
//
// It used to answer at once, and the comment here said "long-polling rather
// than a websocket for now" while doing neither. The cost was a device finding
// out on its own timer: a phone marking something read and a desktop hearing
// about it were fifteen minutes apart.
//
// So a caller that says where it has got to — `?since=N` — is held until the
// log passes N or the hold expires, whichever comes first. **A hold that
// expires and a log that has not moved are the same answer**, which is what
// keeps this a hint rather than a protocol: there is no event, no error case,
// and a caller that ignores the wait entirely still works.
//
// Without `since` it answers immediately, exactly as it always did. That is
// not a fallback, it is what the first call of a sync wants — it is asking
// where the log is, not waiting for it to move.
func handleSubscribe(e *core.RequestEvent) error {
	accountID, deviceID, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}

	head, err := headSeq(e.App, accountID)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "unavailable",
		})
	}

	// Parked before the second read of the head, never after. A hint posted
	// in the gap between reading and waiting would be missed, and the device
	// would then sit out the whole hold over a change that had already
	// happened — the classic lost wakeup, and the reason the order here is
	// not an accident.
	if since, waitFor := subscribeHold(e, head); waitFor > 0 {
		hinted, done := waiting.wait(accountID, deviceID)
		defer done()

		if head, err = headSeq(e.App, accountID); err != nil {
			return e.JSON(http.StatusInternalServerError, map[string]string{
				"error": "unavailable",
			})
		}
		if head <= since {
			timer := time.NewTimer(waitFor)
			defer timer.Stop()
			select {
			case <-hinted:
				// Re-read rather than trust the hint, which carries no number.
				if head, err = headSeq(e.App, accountID); err != nil {
					return e.JSON(http.StatusInternalServerError, map[string]string{
						"error": "unavailable",
					})
				}
			case <-timer.C:
			case <-e.Request.Context().Done():
				// The device went away — backgrounded, or the network moved.
				// Nothing to answer, and answering a dead connection is the
				// one thing a held request must not spend time on.
				return nil
			}
		}
	}

	// The receipt rides along, so a device that finds an empty log learns why
	// in the same round trip that told it the log is empty.
	receipt, _ := receiptFor(e.App, accountID)

	// Which log the head counts in. A head on its own cannot say that the
	// log was emptied and has since grown past where a device left off; a
	// changed log id can. Card 1217.
	return e.JSON(http.StatusOK, map[string]any{
		"head":    head,
		"log":     logIDFor(e.App, accountID),
		"receipt": receipt,
	})
}

// subscribeHold reads `?since=N` and says how long to wait for it.
//
// Zero means answer now: no `since`, an unreadable one, one the log has
// already passed, or a server configured not to hold at all.
func subscribeHold(e *core.RequestEvent, head int64) (int64, time.Duration) {
	raw := e.Request.URL.Query().Get("since")
	if raw == "" {
		return 0, 0
	}
	since, err := strconv.ParseInt(raw, 10, 64)
	if err != nil || since < 0 {
		return 0, 0
	}
	if head > since {
		return since, 0
	}
	return since, holdFor(settings.HoldSeconds)
}

type wipeRequest struct {
	DeviceName  string `json:"device_name"`
	Replacement bool   `json:"replacement"`
}

func handleWipe(e *core.RequestEvent) error {
	accountID, deviceID, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}

	var body wipeRequest
	_ = e.BindBody(&body)
	if body.DeviceName == "" {
		body.DeviceName = "another device"
	}
	// The cap a label has, checked before anything is deleted: a name past
	// what the receipt can hold failed the wipe halfway. Card 1031.
	if len([]rune(body.DeviceName)) > 200 {
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "that device name is too long",
		})
	}

	// One wipe of an account at a time, whoever asked for it. 503 for the
	// same reason uploads get it: try again shortly, not never.
	if !beginWipe(accountID) {
		return wipeInProgress(e)
	}
	result, err := wipeAccount(e.App, accountID, body.DeviceName, body.Replacement, nil)
	if err == nil {
		compactAfterWipe(e.App)
	}
	endWipe(accountID)
	if err != nil {
		// Reports the partial result alongside the failure rather than a bare
		// error: "we removed some of it" is actionable, "it failed" is not.
		// The error itself goes to the log, since it can carry database text
		// a device has no use for. Card 1031.
		e.App.Logger().Error("could not wipe", "account", accountID, "error", err)
		return e.JSON(http.StatusInternalServerError, map[string]any{
			"error":  "could not wipe everything",
			"result": result,
		})
	}
	// After the wipe and outside its transaction, unlike an enrolment's line:
	// a wipe already leaves a receipt every device reads, so a line that
	// failed to write costs a notice and not the only trace. Card 715.
	if err := recordEvent(e.App, accountID, eventWiped, deviceID,
		deviceLabel(e.App, deviceID), ""); err != nil {
		e.App.Logger().Error("could not record a wipe", "error", err)
	}
	return e.JSON(http.StatusOK, result)
}

// handleInstance identifies this server so a client can distinguish an empty
// account from a different server. Without it, pointing at a fresh instance
// looks identical to "everything was deleted".
// applyServerName puts the configured name where PocketBase keeps its own.
//
// Display only. It is what the dashboard shows and what the network
// advertisement carries, and it is deliberately *not* what `/instance`
// answers with any more — that used to be this value, which meant a server
// nobody had renamed claimed the identity "Acme" along with every other one.
// Naming two servers the same thing is now a cosmetic decision rather than a
// way to make a device mistake one for the other.
func applyServerName(app core.App) error {
	want := strings.TrimSpace(settings.Name)
	if want == "" {
		return nil
	}
	current := app.Settings()
	if current.Meta.AppName == want {
		return nil
	}
	current.Meta.AppName = want
	return app.Save(current)
}

func handleInstance(e *core.RequestEvent) error {
	// The stored identity, not the display name. See ensureInstanceId: the
	// display name is "Acme" on every install nobody has renamed, which made
	// every server claim to be the same one as every other.
	return e.JSON(http.StatusOK, map[string]string{
		"instance": instanceId(e.App),
		"software": "summareader-sync-server",
	})
}

func parseInt(raw string) int64 {
	var n int64
	for _, c := range raw {
		if c < '0' || c > '9' {
			return 0
		}
		n = n*10 + int64(c-'0')
	}
	return n
}

// registerCommands adds the provisioning CLI.
//
// The first device has to be created from a shell, because until one exists
// there is nobody to authorise the request. Everything after that is enrolled
// by a device that is already paired.
func registerCommands(app *pocketbase.PocketBase) {
	var asJSON bool

	// Named for which device it is about, because the old name invited the
	// question it should have answered. This command and the app's "pairing
	// code" are different things: this one issues a token, which is
	// permission to append and to read ciphertext; a code from an app carries
	// a token *and* the key that makes the library readable, which the server
	// has never held and must not. So the first device is set up from here,
	// and every device after it from an app.
	pair := &cobra.Command{
		Use:     "first-device [account-label] [device-label]",
		Aliases: []string{"pair"},
		Short:   "Create a library and issue a token for its first device",
		Run: func(cmd *cobra.Command, args []string) {
			// Said once, on the way past, rather than by refusing: this is a
			// published command that is in scripts, and breaking those to make
			// a point about a name would cost more than the name does.
			if cmd.CalledAs() == "pair" {
				cmd.PrintErrln("Note: `pair` is now `first-device`. The old " +
					"name still works.")
				cmd.PrintErrln()
			}

			accountLabel := "My library"
			deviceLabel := "First device"
			if len(args) > 0 {
				accountLabel = args[0]
			}
			if len(args) > 1 {
				deviceLabel = args[1]
			}

			// Before the library is made, so a refusal leaves nothing behind.
			if err := checkCertificateSettings(); err != nil {
				log.Fatal(err)
			}
			if configuredCertificate() && publicURL == "" {
				log.Fatal(errPublicCertificateNeedsURL)
			}

			if err := ensureSchema(app); err != nil {
				log.Fatal(err)
			}

			device, err := createAccount(app, accountLabel, deviceLabel)
			if err != nil {
				log.Fatal(err)
			}

			// Made here if the server has never started, so the first device
			// is told the fingerprint it will meet rather than finding out on
			// first contact. The same file serve reads. Card 713.
			// With a configured certificate there is none to make: a self-signed
			// pair beside it would only be a second identity nobody asked for.
			fp := ""
			if !configuredCertificate() {
				var err error
				if _, fp, err = loadOrCreateCertificate(app.DataDir()); err != nil {
					log.Fatal(err)
				}
			}

			if asJSON {
				encoded, _ := json.Marshal(struct {
					*Device
					Fingerprint string `json:"fingerprint,omitempty"`
				}{device, fp})
				// Straight to stdout, not through cobra: PocketBase points the
				// command's writer at stderr, so `$(... --json)` in a script
				// would capture nothing at all. --json exists for scripts, so
				// it has to land where a script looks.
				fmt.Println(string(encoded))
				return
			}

			// Labelled lines rather than a JSON blob, because bootstrapping
			// prints a wall of migration DDL first and a person has to find
			// their token in it. `--json` is there for scripts.
			cmd.Println()
			cmd.Println("──────────────────────────────────────────────")
			cmd.Println("Account: " + device.AccountID)
			cmd.Println("Device:  " + device.DeviceID + "  (" + device.Label + ")")
			cmd.Println("Token:   " + device.Token)
			if fp == "" {
				cmd.Println("Certificate: issued by an authority for " + publicHost())
			} else {
				cmd.Println("Certificate fingerprint (SHA-256):")
				cmd.Println("  " + displayFingerprint(fp))
			}
			cmd.Println("──────────────────────────────────────────────")
			cmd.Println()
			cmd.Println("Paste the token into SummaReader on this device, with")
			cmd.Println("the server's address starting https://.")
			if fp != "" {
				cmd.Println("When the app shows a fingerprint, check it against")
				cmd.Println("the one above.")
			}
			// True since card 714: the devices collection holds the token's
			// hash, so not even this server can show it again.
			cmd.Println("It is shown once and is not recoverable — the server")
			cmd.Println("keeps only a hash of it, to compare against.")
			cmd.Println()
			cmd.Println("This is only for the first device. Every one after")
			cmd.Println("it takes a code from an app that is already set up —")
			cmd.Println("that code carries the key, which this server does not")
			cmd.Println("have and is not supposed to.")
		},
	}

	// RootCmd is a field, not a method — an interface assertion for it
	// compiles and then silently never fires, which is exactly what happened
	// the first time and why this is wired concretely.
	pair.Flags().BoolVar(&asJSON, "json", false, "print the result as JSON")

	app.RootCmd.AddCommand(pair)
	app.RootCmd.AddCommand(versionCommand())
	// For --help to list. main runs `service` itself, without PocketBase.
	app.RootCmd.AddCommand(serviceCommand())

	registerDeviceCommands(app)
}

type enrollRequest struct {
	Label string `json:"label"`
}

func handleEnroll(e *core.RequestEvent) error {
	accountID, callerID, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}
	// Only the library being emptied waits; a whole-server wipe holds every
	// one. A device enrolled into a library deleted meanwhile would be gone
	// with it anyway.
	if wipeRunning(accountID) {
		return wipeInProgress(e)
	}
	// Per account, so a stolen token cannot mint siblings faster than the
	// owner's devices hear about them. Card 715.
	if !enrolLimit.allow(accountID) {
		return e.JSON(http.StatusTooManyRequests, rateLimitError)
	}

	var body enrollRequest
	_ = e.BindBody(&body)
	if body.Label == "" {
		body.Label = "A new device"
	}

	// Numbered rather than refused — see freeLabel. The app sends "A new
	// device" whenever nobody typed a name, so refusing here would break the
	// second unnamed pairing rather than teach anybody anything.
	label, err := freeLabel(e.App, accountID, body.Label)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "could not enrol",
		})
	}

	device, err := enrollAndTell(e.App, accountID, label, eventEnrolled, callerID)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "could not enrol",
		})
	}
	return e.JSON(http.StatusOK, device)
}

type createAccountRequest struct {
	// The device's own name, as on /enroll.
	Label string `json:"label"`
	// The app's name for the library, which the operator's screens head its
	// devices with. Optional; card 1197.
	Library string `json:"library"`
	// A one-time server code, for a device with no token yet. Card 1199.
	Invite string `json:"invite"`
}

// handleCreateAccount makes a new account (a space) and its first device.
//
// The rule is "a one-time server code, or any device token of this server":
// it stops strangers filling the disk with accounts, and still lets an
// invited person make a space of their own. It used to be "no account yet",
// which gave an empty server to whoever asked first. Card 1199.
//
// Without a bearer every refusal is the same 403, so it says nothing about
// whether the server is empty or the code ever existed, and failures are
// counted per address before the code is looked at. The account label is the library's name when
// the app sends one, so the operator can tell the libraries apart; what the
// library holds stays encrypted, and the name is never logged.
func handleCreateAccount(e *core.RequestEvent) error {
	// A new library waits for a whole-server wipe, which would otherwise
	// leave it behind half made; deleting one library is no reason to.
	if progress := operatorWipeNow(); progress.Running && progress.Library == "" {
		return wipeInProgress(e)
	}
	var body createAccountRequest
	_ = e.BindBody(&body)
	if e.Request.Header.Get("Authorization") == "" {
		return spendInviteFor(e, body)
	}
	account, _, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}
	// A token of the library being deleted is about to be refused for good.
	if wipeRunning(account) {
		return wipeInProgress(e)
	}
	if !enrolLimit.allow(account) {
		return e.JSON(http.StatusTooManyRequests, rateLimitError)
	}

	label, okLabel := trimLabel(body.Label)
	library, okLibrary := trimLabel(body.Library)
	if !okLabel || !okLibrary {
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "that label is too long",
		})
	}
	if label == "" {
		label = "A new device"
	}

	device, err := createAccount(e.App, library, label)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "could not create the account",
		})
	}
	return e.JSON(http.StatusOK, device)
}

// spendInviteFor is POST /accounts with no token: a stranger with a server
// code. Card 1199.
//
// A request with no code at all is refused without being counted: it is not
// a guess, and an older app asking once per start behind a shared address
// would otherwise use up the budget of a device holding a real code. A code
// takes a slot before it is looked up, and gets it back when it was good.
func spendInviteFor(e *core.RequestEvent, body createAccountRequest) error {
	if strings.TrimSpace(body.Invite) == "" {
		return e.JSON(http.StatusForbidden, codeRequired)
	}
	sender := inviteSender(e.RealIP())
	if !inviteFailures.allow(sender) {
		return e.JSON(http.StatusTooManyRequests, map[string]string{
			"error": "too many wrong codes from this address — try again in ten minutes",
		})
	}
	device, err := spendInvite(e.App, body.Invite, body.Library, body.Label)
	if errors.Is(err, errNoInvite) {
		return e.JSON(http.StatusForbidden, codeRequired)
	}
	inviteFailures.forget(sender)
	if errors.Is(err, errLabelTooLong) {
		return e.JSON(http.StatusBadRequest, map[string]string{"error": err.Error()})
	}
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "could not create the account",
		})
	}
	return e.JSON(http.StatusOK, device)
}

type joinVerifierRequest struct {
	Verifier string `json:"verifier"`
}

func handleSetJoinVerifier(e *core.RequestEvent) error {
	accountID, callerID, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}

	var body joinVerifierRequest
	_ = e.BindBody(&body)
	verifier := strings.TrimSpace(body.Verifier)
	if verifier == "" {
		// Refused rather than stored. An empty verifier is the value every
		// account that has never made a code already holds, and writing one
		// deliberately would be indistinguishable from never having tried.
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "a verifier is required",
		})
	}

	// With its line, in one transaction: a new code is a new way in, and a
	// stolen token replacing it is exactly what the other devices should
	// hear about. Card 715.
	err = e.App.RunInTransaction(func(tx core.App) error {
		if err := setJoinVerifier(tx, accountID, verifier); err != nil {
			return err
		}
		return recordEvent(tx, accountID, eventRecovery, callerID,
			deviceLabel(tx, callerID), "")
	})
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "could not store",
		})
	}
	return e.JSON(http.StatusOK, map[string]bool{"ok": true})
}

// Either a signed join — nonce, key, signature, and "v2" in sign when the
// signature names this server (card 1034) — or, for a code made before card
// 713, the proof alone. See join.go.
type joinRequest struct {
	Proof     string `json:"proof"`
	Sign      string `json:"sign"`
	Nonce     string `json:"nonce"`
	Key       string `json:"key"`
	Signature string `json:"signature"`
	Label     string `json:"label"`
}

func handleJoin(e *core.RequestEvent) error {
	var body joinRequest
	_ = e.BindBody(&body)
	if body.Label == "" {
		body.Label = "A new device"
	}

	var device *Device
	var err error
	if body.Key != "" {
		device, err = joinDeviceSigned(e.App, body.Sign, body.Nonce, body.Key, body.Signature, body.Label)
	} else {
		device, err = joinDevice(e.App, body.Proof, body.Label)
	}
	if errors.Is(err, ErrRateLimited) {
		// Only ever after the code was proved, so saying so tells a guesser
		// nothing.
		return e.JSON(http.StatusTooManyRequests, rateLimitError)
	}
	if errors.Is(err, ErrWipeRunning) {
		// Likewise only after the code was proved.
		return wipeInProgress(e)
	}
	if err != nil {
		// The same wording a bad token gets, and no touchDevice: a refused
		// attempt must leave nothing behind, or the server keeps a record of
		// who has been guessing at codes.
		return e.JSON(http.StatusUnauthorized, map[string]string{
			"error": "unknown or revoked device",
		})
	}
	return e.JSON(http.StatusOK, device)
}

type operatorRenameRequest struct {
	Device string `json:"device"`
	Label  string `json:"label"`
}

// The account comes from the device record rather than from the caller: an
// operator is paired with nobody, so there is no account to scope them to.
// The scope checks inside renameDevice and revokeDevice stay meaningful
// because they are handed the account the device itself says it is on.
func handleOperatorRename(e *core.RequestEvent) error {
	if ok, err := operatorOK(e); !ok {
		return err
	}

	var body operatorRenameRequest
	_ = e.BindBody(&body)
	label := strings.TrimSpace(body.Label)
	if label == "" {
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "a label is required",
		})
	}
	if len([]rune(label)) > 200 {
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "that label is too long",
		})
	}

	record, err := e.App.FindRecordById(collDevices, strings.TrimSpace(body.Device))
	if err != nil || record == nil {
		return e.JSON(http.StatusNotFound, map[string]string{
			"error": "no such device",
		})
	}

	err = renameDevice(e.App, record.GetString("account"), record.Id, label)
	if errors.Is(err, ErrLabelTaken) {
		return e.JSON(http.StatusConflict, map[string]string{
			"error": "another device on this library is already called that",
		})
	}
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "could not rename",
		})
	}
	return e.JSON(http.StatusOK, map[string]string{"label": label})
}

type operatorRevokeRequest struct {
	Device string `json:"device"`
}

func handleOperatorRevoke(e *core.RequestEvent) error {
	return operatorOnDevice(e, "could not stop that device", revokeDevice)
}

// One shape for the three that take a device and do one thing to it.
func operatorOnDevice(
	e *core.RequestEvent,
	wrong string,
	act func(app core.App, accountID, deviceID string) error,
) error {
	if ok, err := operatorOK(e); !ok {
		return err
	}

	var body operatorRevokeRequest
	_ = e.BindBody(&body)
	record, err := e.App.FindRecordById(collDevices, strings.TrimSpace(body.Device))
	if err != nil || record == nil {
		return e.JSON(http.StatusNotFound, map[string]string{
			"error": "no such device",
		})
	}

	if err := act(e.App, record.GetString("account"), record.Id); err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": wrong,
		})
	}
	return e.JSON(http.StatusOK, map[string]bool{"ok": true})
}

func handleOperatorResume(e *core.RequestEvent) error {
	return operatorOnDevice(e, "could not resume that device", resumeDevice)
}

func handleOperatorRemove(e *core.RequestEvent) error {
	return operatorOnDevice(e, "could not remove that device", removeDevice)
}

func handleListDevices(e *core.RequestEvent) error {
	accountID, callerID, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}
	devices, err := listDevices(e.App, accountID)
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "unavailable",
		})
	}
	// Which of them is asking. The caller cannot work this out from its own
	// token — it never learns the id that token belongs to — and a list where
	// "this device" is a guess is a list somebody revokes themselves from.
	// And which library it is on, which the app shows as the library's short
	// ID so a person can match it to the server's own pages (card 1202): a
	// library that synced before /accounts said so learns it here.
	return e.JSON(http.StatusOK, map[string]any{
		"devices":    devices,
		"self":       callerID,
		"account_id": accountID,
	})
}

type renameRequest struct {
	Label string `json:"label"`
}

// handleRename lets a device say what it is called.
//
// The label is set at enrolment and was never changeable, which is fine for a
// device a person is holding when the token is minted and wrong for one that
// is not: a mirror running in a container has a name in its config and no way
// to say it, so every such device appears in the app's list as whatever the
// phone that enrolled it happened to type — in practice "A new device", for
// all of them.
//
// It renames the caller, always. There is no device id in the body, so a
// stolen token can rename the device it was stolen from and nothing else.
func handleRename(e *core.RequestEvent) error {
	accountID, callerID, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}

	var body renameRequest
	_ = e.BindBody(&body)
	label := strings.TrimSpace(body.Label)
	if label == "" {
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "a label is required",
		})
	}
	if len([]rune(label)) > 200 {
		// The column's own limit. Refused rather than truncated: a device
		// listed under half its name is worse than one that said no.
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "that label is too long",
		})
	}

	if err := renameDevice(e.App, accountID, callerID, label); err != nil {
		// A name somebody else is using is the one failure here a person can
		// do something about, so it says so instead of reading as a fault.
		if errors.Is(err, ErrLabelTaken) {
			return e.JSON(http.StatusConflict, map[string]string{
				"error": "another device on this library is already called that",
			})
		}
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "could not rename",
		})
	}
	return e.JSON(http.StatusOK, map[string]string{"label": label})
}

// trimLabel trims a name somebody typed and says whether it fits the
// column's 200 characters. Refused rather than truncated, as handleRename
// explains.
func trimLabel(raw string) (string, bool) {
	label := strings.TrimSpace(raw)
	return label, len([]rune(label)) <= 200
}

// handleRenameLibrary lets a device say what its library is called, as the
// app names it. Card 1197.
//
// The caller's own library, always: there is no account in the body, so a
// token renames the library it syncs and nothing else. An empty name clears
// it, and the screens fall back to numbering it.
func handleRenameLibrary(e *core.RequestEvent) error {
	accountID, _, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}
	if wipeRunning(accountID) {
		return wipeInProgress(e)
	}
	var body renameRequest
	_ = e.BindBody(&body)
	label, ok := trimLabel(body.Label)
	if !ok {
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "that label is too long",
		})
	}
	record, err := e.App.FindRecordById(collAccounts, accountID)
	if err == nil {
		record.Set("label", label)
		err = e.App.Save(record)
	}
	if err != nil {
		return e.JSON(http.StatusInternalServerError, map[string]string{
			"error": "could not rename",
		})
	}
	return e.JSON(http.StatusOK, map[string]string{"label": label})
}

type revokeRequest struct {
	DeviceID string `json:"device_id"`
}

func handleRevoke(e *core.RequestEvent) error {
	accountID, callerID, err := authenticate(e)
	if err != nil {
		return authFailed(e, err)
	}

	var body revokeRequest
	if err := e.BindBody(&body); err != nil || body.DeviceID == "" {
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "device_id required",
		})
	}

	// Revoking the device you are holding would lock you out of the account
	// with no way back except the CLI. Refuse, and say why.
	if body.DeviceID == callerID {
		return e.JSON(http.StatusBadRequest, map[string]string{
			"error": "that is this device — remove the account here instead",
		})
	}

	if err := revokeDevice(e.App, accountID, body.DeviceID); err != nil {
		return e.JSON(http.StatusNotFound, map[string]string{
			"error": "no such device on this account",
		})
	}
	return e.JSON(http.StatusOK, map[string]string{"revoked": body.DeviceID})
}

// The host of public_url, for the line that says whom the certificate was
// issued to. Without a public_url, which serve refuses with a configured
// certificate, there is nothing to name.
func publicHost() string {
	if u, err := url.Parse(publicURL); err == nil && u.Hostname() != "" {
		return u.Hostname()
	}
	return publicURL
}

var errPublicCertificateNeedsURL = errors.New("tls_cert needs public_url: a " +
	"pairing code then names that address, and the certificate has to cover it")
