# Running it

Three ways into the same server: the binary in a terminal, a desktop console
that supervises that binary, or a container. All three serve the same
`pb_data`, so the choice is about how you like to start things, not about which
server you end up with.

Building any of them is [BUILD.md](BUILD.md).

- [The first device, and every one after it](#the-first-device-and-every-one-after-it)
- [Command line](#command-line)
- [Encryption, and the fingerprint](#encryption-and-the-fingerprint)
- [What the devices hear](#what-the-devices-hear)
- [Configuration](#configuration)
- [The desktop console](#the-desktop-console)
- [The web page](#the-web-page)
- [Docker](#docker)
- [Leaving it running](#leaving-it-running)
- [Finding it on a local network](#finding-it-on-a-local-network)
- [Administration](#administration)
- [Ceilings, if you are hosting for somebody else](#ceilings-if-you-are-hosting-for-somebody-else)
- [Checking a deployment](#checking-a-deployment)

## The first device, and every one after it

**These are two different operations**, and confusing them is the one way to
end up with a server that answers perfectly and syncs nothing.

**A library's first device** spends a one-time server code. Press **Connect a
library** in the desktop window or on the [web page](#the-web-page):
it shows a code as a QR and as text (`ABCD-EFGH`), good once for 15 minutes.
Scan it, or paste it, in SummaReader on the device whose library should sync
here; the app spends it on `POST /accounts` with `{"invite": …, "library":
…, "label": …}`, which makes the library under the app's name for it and
pairs that device in the same step. The code carries the server's address,
its certificate fingerprint and itself —
`{"version":3,"server":…,"invite":…,"server_fingerprint":…}` — and never a
token, a key or the page's password. Each code makes one library; several
devices may each spend their own. Issuing another does not cancel the ones
before it, and *Cancel unused codes* cancels them all. Only SummaReader
versions that spend server codes can start syncing with this server.

Without a code, or with a wrong, used or expired one, `POST /accounts` with no
token answers 403 `{"error":"code_required"}`, the same on an empty server as
on a full one. Ten wrong codes from one address (on IPv6, one /64) in ten
minutes are answered 429 until the ten minutes pass; a request with no code
at all is refused without being counted. Behind a reverse proxy without trusted proxy
headers (see [Administration](#administration)) the address is the proxy's,
so wrong codes from anyone lock everybody out for those ten minutes. A device
that already syncs with this server makes further libraries with `POST
/accounts` on its own token, no code needed.

On a server with no screens, `first-device` still makes a library and its
first device straight in the database:

```sh
./summareader-sync first-device "My library" "Desktop" --dir=./pb_data
```

It prints a token once, and it is not recoverable — the server keeps only its
SHA-256, to compare against, so neither the database nor a backup of it holds
a token anybody could use. Paste it into SummaReader on that device, with the
address starting `https://`. It prints the server's certificate fingerprint
too, and the app shows one on first contact: they should be the same. Add
`--json` for scripting, which carries the fingerprint as `fingerprint`.

**Every device after the first joins from a device that is already paired**, by
scanning that app's pairing code. That code carries the library's *master key*,
which is what makes the library readable — and the server has never held it,
cannot hold it, and so cannot issue one. What the server issues is the new
device's own *server* token, which the app asks for over the network while you
scan:

```sh
curl -k -X POST https://127.0.0.1:8099/enroll \
  -H "Authorization: Bearer <existing-token>" \
  -d '{"label":"Phone"}'
```

(`-k` because no authority vouches for the server's own certificate; on this
machine, against loopback, that costs nothing. From anywhere else, let the app
do it — it checks the fingerprint, and curl cannot.)

Separate tokens per device are what make revoking one device possible at all.

**A library's name** is the app's. It sends it as `library` beside the
device's `label` when it makes a library (`POST /accounts`), and again with
`POST /library` and `{"label": "…"}` on a device's token when it changes,
which renames the caller's own library and no other; an empty name clears it.
Both are trimmed and refused past 200 characters, as device names are. The
server shows the name on the operator's screens and does nothing else with it.

Running `first-device` a second time does not add a device. It creates a
second, unrelated library on the same server, with its own account and its own
token, sharing nothing with the first — as does a second server code.

## Command line

```sh
./scripts/run.sh                  # builds, then serves ./pb_data in the foreground
```

or, spelled out:

```sh
./summareader-sync serve --http=127.0.0.1:8099 --dir=./pb_data
```

`--http` is the address it binds; `--dir` is where the database lives. The
flag keeps PocketBase's name, but what it serves is HTTPS — see below. Bound to
localhost by default all the same: a server holding everybody's ciphertext is
not something to put on an interface by accident. `SYNC_ADDR` and `SYNC_DIR`
are what `run.sh` reads.

## Encryption, and the fingerprint

Every connection is TLS. On its first start the server makes an ECDSA P-256
key and a self-signed certificate valid for a hundred years, and keeps them
beside the database as `tls-key.pem` and `tls-cert.pem`, readable by their
owner alone. It prints the certificate's SHA-256 fingerprint at every start:

```
serving https on 10.10.20.1:8099; certificate fingerprint (SHA-256) 66:40:05:…:18:E5
```

No authority vouches for that certificate, and none needs to. A device trusts
the one certificate whose fingerprint it was given — in a pairing code, which
carries it, or by its owner comparing what the app shows with what the console
or the log shows — and nothing else, not even a certificate an authority
signed for the same address. That is a stronger promise than an authority
makes, and it needs no domain name, which a server on a home network has not
got.

**The two files are the server's identity.** Back them up with the database;
PocketBase's own backups include them. If they are lost, the server makes a
new pair on its next start, and every paired device then stops and asks,
loudly, whether to trust a certificate it has never seen — which is exactly
what it would ask if something else were answering in the server's place. A
server finding one of the two files without the other refuses to start rather
than replacing them.

### Moving an existing server to HTTPS

A server from before this answered plain HTTP, and the devices paired with it
know it by an `http://` address. After updating:

1. **The server** starts serving HTTPS on the same address and port, and makes
   its certificate. Plain HTTP is refused — unless it was started with
   `--insecure-http` (or `"insecure_http": true` in the config file, or
   `SUMMAREADER_INSECURE_HTTP=1`), which answers both on the one port. Set
   that *before* updating if some device's app cannot be updated at the same
   time, so it keeps syncing in the meantime. A device left on an older app
   without it is not unpaired: its syncs fail with a refusal until its app is
   updated, and it keeps everything it holds.
2. **The console**, once updated, reads the certificate out of the data
   directory, shows the fingerprint under the status line, and talks to the
   server over HTTPS pinned to it. An older console against a server that
   refuses plain HTTP shows no counts and cannot work the device controls.
   An installed unit needs no change: neither its command line nor its tokens
   are any different.
3. **Each app**, once updated, finds the server offering a certificate it has
   not agreed to, stops before sending anything, and shows the fingerprint.
   Compare it with the console's; if they match, the app trusts it, moves its
   address to `https://`, and carries on with the pairing it already had. It
   asks once per device.
4. When every device has moved, take `--insecure-http` off again. It is for
   one release: the next one does not have it.

A recovery code made before this still works, but the first join with it
sends the proof it was made with as it is, and an old proof may have been
captured while it crossed the network in the clear. The app replaces it with a
signed one the moment such a join lets it in; making a new recovery code in
the app does the same straight away. The server also clears the old proof's
verifier in that same join, so it opens the account once and never again. An
app too old to put a signed one in its place leaves the code unable to join
until a paired device makes a new one.

## What the devices hear

Any device's token can add another device, replace the recovery code, or wipe
the library. So each of those writes a line the server keeps for the account,
and every other device reads it after its next sync and shows it as a notice —
"A new device, iPad, joined on 6 October" — with a button that stops that
device. What a device did itself it is not told about.

A device token can add at most ten devices to its library in an hour; the
eleventh is refused with 429 and a sentence saying to wait.

## Configuration

Every option is a flag, an environment variable and a key in one JSON file, and
they win in that order:

**command-line flag → environment variable → config file → default.**

That order is the one people expect, and it is the one that keeps every
existing deployment working: `docker compose` and the systemd unit both pass
environment, so neither has to learn about a file to keep doing what it does.
A server with no config file behaves exactly as it did before there was one.

| flag | environment | key | what it is |
|---|---|---|---|
| `--http` | `SUMMAREADER_HTTP` | `http` | host:port to bind |
| `--dir` | `SUMMAREADER_DIR` | `dir` | where the database lives |
| — | `SUMMAREADER_METRICS_TOKEN` | `metrics_token` | the credential `/metrics` wants; empty means the endpoint is off |
| `--no-announce` | `SUMMAREADER_NO_ANNOUNCE` | `no_announce` | do not advertise on the local network |
| `--announce-ip` | `SUMMAREADER_ANNOUNCE_IP` | `announce_ip` | announce this IP instead of the machine's own (behind a load balancer) |
| `--public-url` | `SUMMAREADER_PUBLIC_URL` | `public_url` | the address a pairing code carries, e.g. `https://sync.example:8099` |
| — | `SUMMAREADER_PAIR_IDLE_MINUTES` | `pair_idle_minutes` | how long the web page stays logged in unused, in minutes; default 60 |
| `--insecure-http` | `SUMMAREADER_INSECURE_HTTP` | `insecure_http` | also answer plain HTTP beside HTTPS on the same port, for apps not yet updated; one transition release |
| `--supervisor-pid` | — | — | stop when that process is gone; the console passes its own pid so a killed window does not leave a server behind |
| `--config` | `SUMMAREADER_CONFIG` | — | where the file itself is |

The file lives **inside the data directory**, as `summareader-sync.json`, so
one directory is the whole installation: the database and the settings that
decide where it is served, backed up together and moved together.
[`summareader-sync.example.json`](summareader-sync.example.json) is a copy to
start from — every key with a note above it saying what it is for.

Which means `dir` in the file is a little circular: the file is looked for
inside the data directory, so the directory has to be settled *before* the file
is read, from the flag, the environment or the built-in default only. A `dir`
key still works — it is read from the default location and then moves the
database — but `--dir` or `SUMMAREADER_DIR` is what you want unless you know
why you want the other. `--config` names the file outright and skips all of it.

A file that exists and does not parse **stops the server**, with the parse
error and the path. A config somebody wrote and the server quietly ignored is
the bug that takes an afternoon to find; a server that will not start says so
in the first line of the log.

**The console writes this file.** Changing the address or port in the window
writes `http` back, which is the whole reason the file exists — before it,
settings changed in that window were gone as soon as it closed. Only the keys
that changed are written; everything else in the file is kept, including keys
this version has never heard of, so a comment or a newer server's setting
survives a port change. The write is a temporary file and a rename, and a
malformed existing file is refused rather than replaced.

**The console keeps its tokens in this file.** It holds two, and they are
different values: a metrics token for its status pane and an operator token for
the device controls, so a metrics token handed to a scraper cannot enrol or
remove a device. The operator token is also the [web page](#the-web-page)'s
password. Before it starts a server — its own or the unit's — the console
writes whatever of `http`, `dir` (also when the database is beside the file: a
server handed only `--config` reads a file without `dir` as the default
library), `operator_token` and `metrics_token` the file does not already say,
and then starts the server with `serve --config=<this file>` and nothing else:
no address or directory flag, and no token in the process's environment or in
the unit (a `docker compose` unit still passes them as variables, since the
container reads its own file). A value already in the file is kept, so a token you set there is the
one the console uses. A unit an older console wrote with the tokens in
`Environment=` lines keeps them: the console reads them back and writes the same
values into the file. The file is written readable by you alone (mode 0600).

## The desktop console

```sh
./scripts/run.sh gui                  # the short way, from a checkout
cd console && flutter run -d linux    # from source
./scripts/build.sh --console          # or built, into console/build/
```

On Windows the release is an installer, `summareader-sync-console-windows-x64-setup.exe`,
which puts the console and its server in `Program Files\SummaReader Sync` (or
your own programs folder when installed for you alone). It is not signed, so
Windows shows "Windows protected your PC": choose **More info**, then **Run
anyway**; that is expected, and antivirus may ask too. The installer sets up no
service; do that from the window (*Run from boot*). Uninstalling removes the
program and runs `service uninstall --user` and `--system`, and keeps the
library. The system one needs administrator rights, which an uninstaller
installed for you alone does not have: remove a system service first, from the
window or with `summareader-sync service uninstall --system` as administrator.
An upgrade over a running user service starts it again once the files are in
place.

`run.sh gui` is a convenience rather than a subcommand — the console is a
separate program, and the server binary has no `gui` in it any more. It runs
the release build when one exists and falls back to `flutter run` when it does
not; it builds the server first if Go is here, so Start has something to
start; and it passes `SYNC_DIR` so the window opens this checkout's library
rather than the one in `~/.config`.

**`SYNC_ADDR` is passed only if you set it.** A flag beats the config file, so
passing an address every time meant the one chosen in the window was written
to the file, ignored at the next launch, and looked like a console that
forgets what it was told. Left unset, the address comes from the config inside
the data directory — which is the point of keeping one directory per
installation. That last part is the point: a console opening
`~/.local/share/summareader-sync` while `run.sh` serves `./pb_data` would report an
empty server and be right about the wrong database.

The console is a Flutter desktop app, a separate program from the server rather
than a window inside it — [BUILD.md](BUILD.md) says why, and how it finds the
server binary to run.

`--http` and `--dir` work here too, spelled as the server spells them, and so
does the [config file](#configuration) and the same precedence — without any of
them it opens on `127.0.0.1:8099` and `~/.local/share/summareader-sync`. If a
service is already installed, it opens on *that* service's address instead,
because that is where the server actually is.

![The console: status, counts, the library list, the configuration panel and the three buttons](docs/desktop-window.png)

What it shows and what each control does:

| | |
|---|---|
| **status line** | whether the server is up, on which address, and — when a unit is installed — that systemd is the one running it. Also when there is no server binary to be found, which is the one failure that would otherwise look like a button that does nothing |
| **counts** | devices, log entries and what the database weighs |
| **Libraries** | every library on the server, also when there is only one: the name the app gave it (*Unnamed* until it has sent one), its short ID (the first eight characters of its id, as `abcd·efgh`, which the app shows for the same library) and its devices, entries and size. A library with no devices left is still listed, since it still holds entries. The name is the app's and cannot be changed here. Pressing a library opens its own view: its short ID, its devices with what each is called, when it was last heard from and how many entries it has sent, and *Back* to the list. Revoked devices stay on that list and say so — a device someone stopped is one they should still be able to see. A device the server has never heard from is not listed or counted: a code that was shown and closed pairs nothing. Those codes are counted in their library's view (*N codes shown but not used yet*), and server codes not spent yet under the library list (*N server codes not used yet*); *Cancel unused codes* there forgets both |
| **Web page password** | under *How it is reached*: the [web page](#the-web-page)'s password, which is the operator token in the config file. Hidden until *Show*; *Copy* puts it on the clipboard for a minute; *Change* writes a new one to the file and restarts a server the window runs (its own, or the unit), so a browser logged in with the old one is asked again. *Copy web page address* and *Open web page* sit on the same row (on a system service's page, on a row of their own): the address is `https://` and the bind host, or the first LAN address when bound to `0.0.0.0`; they are hidden while the server is stopped or has no certificate |
| **Address** | the bind address and port. Loopback and `0.0.0.0` are offered first because they are the two *decisions*; after them, every address this machine actually answers on, labelled with its interface. Changing either restarts the server, writes the [config file](#configuration), and rewrites the unit when there is one — both, because a unit and a config that disagree are worse than either |
| **Data directory** | where the database is. Set with `--dir` at launch; not editable here |
| **Start at login** | runs `summareader-sync service install --user` (below): a systemd user unit on Linux, a launchd agent on macOS, the Run key on Windows, so the server comes back after a reboot without the console. Unchecking runs `service uninstall --user`. A unit an older console wrote, with the tokens in it, is rewritten this way when the window opens, its address, data directory and tokens moved into the config file first. The container choice is Linux only, and the window still writes that unit itself |
| **running** | what that unit runs: this binary, or `docker compose`. The container choice appears only when there is a `docker-compose.yml` next to the binary or beside the data directory |
| **Start / Stop** | the server. With a user service installed this runs `summareader-sync service start\|stop --user`, on every system; without one it starts a child process |
| **Run from boot (advanced)** | under *When it starts*: installs the [system service](#a-system-service-started-at-boot) with administrator rights, which the system asks for — pkexec on Linux, an administrator prompt on macOS and Windows. Asks for the address (`0.0.0.0:8099`) and whether to copy this library to it, and stops the window's own server first; a user service is removed once the system one runs. The password is shown once with *Copy*, and the window keeps the address, password and certificate fingerprint in `system-service.json`, readable by you alone, beside its config file. From then on the window manages that server like a remote one: its status, no *Start* or *Stop* (the system starts it at boot), and its own settings in place of *How it is reached*. A window that finds a system service without that file asks once for the address and password, and shows the certificate it is presented before keeping it. *Uninstall* asks for administrator rights too; the library is kept |
| **Open PocketBase dashboard** | PocketBase's admin interface, which is the real one — see [Administration](#administration) |
| **Delete synced data** | at the bottom of the Status page, the same control as on the [web page](#the-web-page), and *Delete this library from the server* at the bottom of a library's view, for the server the window shows: its own, or the system service at its link. Not drawn while the server is stopped or has no certificate yet, because the server does not serve it over plain http |
| **Settings** | under *How it is reached*, for the window's own server: what it runs with and which of it may change, as on the web page. The address and port are left out, because the *Address* control above edits them and restarts the server. Changes take effect at the next restart. Not drawn while the server is stopped or has no certificate yet, for the same reason as *Delete synced data* |
| **Connect a library** | asks the server for a one-time code and shows it as a QR code and as text, with when it runs out and a menu of which address to put in the QR. A device spends it to bring one of its libraries here; it always makes a new library. Off while the window's own server is stopped, which says *Start the server to connect a library.* See [the first device](#the-first-device-and-every-one-after-it) |

**The console supervises the server as a child process rather than embedding
it.** It runs the same argv the systemd unit runs — one function produces both,
and a test asserts they match — so the console path and the service path cannot
drift into two different servers, and the server's own `log.Fatal` cannot take
the console down with it. The counts come from that process's `/metrics` and
`/overview`, rather than from a second connection to the SQLite file it is
writing.

**One owner at a time.** With a unit installed, systemd owns the server and the
console is a remote control for it: Start and Stop drive `systemctl`, and the
console never starts a child of its own. Two processes writing one SQLite file
is how a sync server corrupts itself, and neither of them would notice. Closing
the console stops a child it started, for the same reason — an unsupervised
child leaves the next Start finding the port taken with nothing to say why —
and never stops a server systemd owns, since being left running is the whole
point of having installed one.

**Closing the window hides it in the tray.** Where the desktop shows tray
icons — macOS and Windows always, Linux when the panel collects status icons
(an `org.kde.StatusNotifierWatcher` on the session bus) — the console puts its
icon there, and the close button only hides the window: the process stays, and
so does the server it started. The icon's menu has *Open*, which brings the
window back, and *Quit*, which stops a server the window started and ends the
console. Launching the console again also brings the hidden window back, and
on macOS so does clicking its Dock icon.
Without a tray, closing ends the console and its server as before, and *When
it starts* says so.

The tokens come from the config file, and when it has none from an installed
unit, before a fresh one is minted. A new token against a full server reads as zero
devices, which looks exactly like a server nobody has ever paired with.

Click the QR code, or Tab to it and press Enter, to enlarge it for a camera that is further away; a click anywhere or Escape closes it.

The QR code carries the address, the certificate's fingerprint and the code,
and deliberately **no key and no token**, unlike the app's own pairing code: a
device joining a library already on the server scans a code from SummaReader
on a device that has it.

## The web page

A server with no console beside it — in a container, in Kubernetes, on a box
in a cupboard — serves the console's own screens at its bare address, built
for the browser: the server's status and counts, pairing, the libraries and
their devices, and **Delete synced data**. `/pair`, the old address, redirects there.

```
https://<server>:8099/
```

The login screen and the page carry the console's header, with the server's
version beside its name, and the browser tab is named with the version too.

It is there only when an operator token is set (`SUMMAREADER_OPERATOR_TOKEN`
or `operator_token`), and that token is the password the page asks for. A
server the desktop window started always has one: the web page password is in
the window under *Configuration › How it is reached*. It is the only thing guarding
the page and `/operator/*` on the LAN, so make it a long random token
(`openssl rand -hex 24`), not a memorable password. The
page holds nothing until it is typed, and loads nothing from anywhere but
the server itself: no fonts or engine files from elsewhere, and no service
worker, so no copy of it outlives the server. Nothing it serves is cached.
Once typed, the password is kept in that browser, so a
reload does not ask again, until **Log out** or until the page has gone unused
for an hour (`SUMMAREADER_PAIR_IDLE_MINUTES` or `pair_idle_minutes`; the
chart's `operatorToken.idleMinutes`). A click or a key press is use; the page
refreshing itself is not. A tab left open logs itself out when
the hour passes. Use a private window on a machine other people use.

The window's own controls for running the server — start and stop, the
configuration, the dashboard link — are not on the page: a page served by the
server cannot start it, and its settings belong to whoever installed it.

**Delete synced data**, at the bottom of the page, empties the whole server
after you type `delete` (`POST /operator/wipe` with `{"confirm":"delete"}`
and the operator token): every library, every account, paired device and
recovery code, and the pictures' files. The server is then as it was when new,
except that it keeps its instance id. Each device keeps its own library; its
token is refused afterwards, so the app shows it as unpaired. Unspent server
codes go too, so the next library comes from a new code, and the others join
it with a code from the app. This is not the wipe a device asks for (`POST /wipe`), which
empties its own library and keeps the account and devices. When the rows are gone the server compacts its database (`VACUUM`, then trims the write-ahead log), so the space goes back to the disk rather than staying in the file for reuse; the page says *Compacting the database…* meanwhile, and everything stays refused until it ends. The browser warns once about the
certificate: compare the fingerprint the page shows with the one in the
server log before going on.

**Delete this library from the server**, at the bottom of a library's own
view (in the window too), deletes that library alone after you type its short
ID (`DELETE /operator/libraries/{id}` with `{"confirm":"abcd·efgh"}` and the
operator token; the dot may be left out or typed as `-`, in either case): its
entries and pictures, its paired devices, its events and its recovery code,
and the library itself. The other libraries are untouched. Its devices keep
their own copies; their tokens are refused afterwards with 401, so the app
shows them as unpaired, and the library list says *Deleted <name> (N
entries).* The database is compacted afterwards only when more than half of
it is free space, as after a move, since the other libraries are in use
meanwhile. It is followed on the same progress as *Delete synced data* (`GET /operator/wipe`, which then carries the
library's `id` as `library`), and only one deletion of either kind runs at a
time: the other is answered 409 until it ends.

The deletion runs on the server, a few thousand rows at a time, and the page
shows how far it has got; a reload
picks the progress up again, and a second press while it runs starts nothing
(`GET /operator/wipe` gives the same figures, on the same token). Uploads, and new
accounts and devices, are refused with 503 while *Delete synced data* runs;
while one library is deleted, only that library's uploads, new devices and
renames are, and the others carry on; afterwards a device's
token is refused too. If the server stops halfway, the libraries are left partly emptied: delete again to finish it.

**A device can delete its own library** the same way, on its own token
(`DELETE /library` with `{"confirm":"abcd·efgh"}`, its library's short ID,
over TLS only; plain HTTP answers 404). There is no id in the path, so a
device can delete the library it syncs and no other. The deletion is the one
above, but it answers when done rather than in the background, since the
device has no progress to poll afterwards: `200` with `{"entries": N,
"blobs": N}`, what went. A short ID that is not the library's answers `400`
with `{"error":"not confirmed"}`, and while any deletion or wipe of the
library, or *Delete synced data*, runs it answers `409` with `{"error":"a
deletion is already running"}`. The server log says *library deleted by one of
its own devices*. Afterwards every token of that library is refused with 401,
as after the operator's deletion.

The page is off while `--insecure-http` is on. It answers only over TLS, so the
token is never typed into a page that might have arrived in the clear, and
under `--insecure-http` the server cannot tell the two apart. With no token, or
over plain HTTP, `/`, `/pair` and every file of the page answer 404, and so
do both deletions, even from this machine.
The other `/operator/` routes (renaming, stopping and removing devices) answer
plain HTTP only from this machine, which is how `summareader-sync devices` and
the console reach a local server under `--insecure-http`; from anywhere else
they answer 404 as well, so the operator token never crosses the network in
the clear.

**Connect a library** shows a one-time server code and the
fingerprint, as the window does: a device spends it to make its library here
(see [the first device](#the-first-device-and-every-one-after-it)). Like the
window's, the code carries no key and no token: a device that should join a
library already here scans a code in SummaReader on a device that has it.

A server built without the page (`scripts/build-web.sh` was not run before
`go build`) serves a short note at `/` instead. Without the page, a library's
first device is paired with `summareader-sync first-device`, or with a code
from `POST /operator/invites` below, and later ones with a code from an app
that is already paired; devices are managed with
`summareader-sync devices` or the desktop console.

The address in the code is `--public-url` when set, trimmed of a trailing
`/`, and otherwise the address the browser used to reach the page. Behind a
load balancer or a port forward that may not be one the phone can reach, so
set `--public-url` there.

The page calls these routes, which a script can call as well;
`GET /operator/devices` gives the overview's counts and the device rows, each
with the `account` it syncs, and `libraries`, each library in the order it was
made as `{id, label, devices, entries, bytes}`; `label` is the app's name for
it and is absent until the app sends one:

```sh
curl -k https://127.0.0.1:8099/operator/pairing -H "Authorization: Bearer <operator-token>"
# {"fingerprint":"…","idle_minutes":60,"libraries":1}
curl -k -X POST https://127.0.0.1:8099/operator/invites -H "Authorization: Bearer <operator-token>"
# {"code":"ABCDEFGH","expires_at":"…","payload":"…","qr_svg":"<svg…","fingerprint":"…"}
curl -k -X DELETE https://127.0.0.1:8099/operator/invites -H "Authorization: Bearer <operator-token>"
# {"ok":true}
```

`/operator/devices` and `/overview` carry `invites`, the number of server
codes that could still be spent. The codes themselves are kept only as their
SHA-256 with their expiry, swept once spent or expired at start and daily, and
never logged or counted in `/metrics`. `POST /operator/pairing` and
`POST /operator/enroll`, which made a library or a keyless token from the old
buttons, are gone.

`GET /operator/config` lists each setting with its `value`, its `source`
(`default`, `file`, `env` or `flag`) and whether it is `editable`; the two
tokens are shown only as `set`. `PUT /operator/config` with a JSON object
saves `http`, `public_url` and `pair_idle_minutes` to the config file and
answers `{"saved":[…],"restart":true}`: the change takes effect when the
server restarts. A key set by the environment or a flag, or not one of those
three, is refused with 409 and nothing is written; an invalid value is 400.
`"public_url":""` (or `null`) removes it from the file, which is how the page
clears it.

```sh
curl -k -X PUT https://127.0.0.1:8099/operator/config \
  -H "Authorization: Bearer <operator-token>" -d '{"pair_idle_minutes":30}'
```

## Docker

```sh
./scripts/run.sh --docker         # foreground, Ctrl-C — needs no Go toolchain
./scripts/install.sh --docker     # or left running, restarted after a reboot
```

```sh
docker compose up -d
docker compose exec sync summareader-sync first-device "My library" "Desktop" --dir=/data
```

Compose offers the port on `127.0.0.1` and on one named address. `SYNC_BIND` is
the address other devices reach this machine by and `SYNC_PORT` the port both
mappings use; delete the second line for a machine that syncs only with itself.
Anywhere less private than a network you control wants a TLS terminator in
front of it exposed instead.

It serves the database that is already here — `./pb_data`, the same directory
the native path uses, bind-mounted rather than a named volume. A volume would
mean two databases, one empty, and a server that answers correctly while
knowing nothing: every device unenrolled, with no error to say why. Set
`SYNC_UID`/`SYNC_GID` if that directory is not owned by uid 1000, or a bind
mount the container cannot write reports `attempt to write a readonly
database`, which is a permission error wearing a misleading sentence.

`SUMMAREADER_METRICS_TOKEN` is passed through when set, which is how the
console reads the counts out of a container it started. The container reads the
same [config file](#configuration) as everything else — it is in `/data`, which
is `./pb_data` — but the compose file passes `--http` and `--dir` on the command
line, so those two are the image's and not the file's.

Losing `pb_data` does not lose anybody's library — those live on the devices —
but it does lose every device's token and the account they share, so every
device would have to be paired again.

## Leaving it running

One command, from the binary itself, on Linux, macOS and Windows:

```sh
summareader-sync service install --user --http=0.0.0.0:8099   # installs and starts it
summareader-sync service status --user                       # installed? running? what it runs
summareader-sync service stop --user                         # and start
summareader-sync service uninstall --user                    # the library and config file are kept
```

It runs `serve --config=<file>`, the config file beside the default data
directory unless `--config` names another; `--http` is written into that file,
which otherwise keeps its own address or gets `127.0.0.1:8099`. On Linux that
is a systemd user unit, on macOS a launchd agent in `~/Library/LaunchAgents`,
on Windows a `SummaReader Sync` entry in the user's Run key
(`HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, listed under Startup
apps), started without a console window and needing no administrator rights. Installing again updates it and restarts it. A
binary inside a running AppImage is refused, because its mount is gone when it
closes: pass `--exe` with a copy of the server outside it. On a NAS or any
other box nobody logs in to, a Linux user service also needs
`sudo loginctl enable-linger "$USER"`, below, or is better as a system
service, next. Install prints the address and the web page's password, which
it makes when the config file has none; the file keeps it.

### A system service, started at boot

For a machine the server should be on whoever is logged in, or nobody:

```sh
sudo summareader-sync service install --system                # installs, starts, prints the password
sudo summareader-sync service install --system --copy-from ~/.local/share/summareader-sync
summareader-sync service status --system                      # no administrator needed
sudo summareader-sync service stop --system                   # and start
sudo summareader-sync service uninstall --system              # the library and config file are kept
```

On Windows, run them from a terminal opened as administrator, without `sudo`.
Install copies the server binary to a place of the service's own, so an
AppImage or a home directory never backs it, and installing again replaces
that copy. It listens on `0.0.0.0:8099` unless `--http` says otherwise, makes
the web page's password and the metrics token when the config file has none,
waits for the certificate, and prints the address, the password and the
certificate's fingerprint (`--password-out FILE` writes them as JSON instead,
for the desktop window). `--copy-from DIR` copies an existing library, all but
its config file, and is refused when the service already has one; the original
is left where it was. Stop the server that uses it first.
The desktop window does all of this from *Run from boot (advanced)*; see
[The desktop console](#the-desktop-console). On Linux it hands pkexec a copy of
the server in `~/.cache/summareader-sync/`, since root cannot read inside an
AppImage.

| | Library and config file | Binary | Runs as |
|---|---|---|---|
| Linux | `/var/lib/summareader-sync/` | `/usr/local/lib/summareader-sync/summareader-sync` | `summareader-sync`, an account made for it; unit `/etc/systemd/system/summareader-sync.service` |
| macOS | `/Library/Application Support/summareader-sync/` | `…/bin/summareader-sync` there | root; daemon `/Library/LaunchDaemons/sk.dataiza.summareader-sync.plist` |
| Windows | `%ProgramData%\summareader-sync\`, readable by administrators only | `…\bin\summareader-sync.exe` there | LocalSystem; the service `SummaReaderSync` (*SummaReader Sync*), started automatically |

The config file is `summareader-sync.json` in the library. To read the
password again: `sudo cat /var/lib/summareader-sync/summareader-sync.json` on
Linux, `sudo cat "/Library/Application Support/summareader-sync/summareader-sync.json"`
on macOS, and on Windows `type %ProgramData%\summareader-sync\summareader-sync.json`
as administrator. Its log: `journalctl -u summareader-sync` on Linux. The
macOS daemon and the Windows service keep no log of their own yet; `status
--system` says whether they run.

From a copy of the repository the script does the same, and builds it first:

```sh
./scripts/install.sh              # builds it, installs a systemd user service
./scripts/install.sh --uninstall  # reversed; the database is kept
```

The console's "Start at login" switch runs the same `service install --user`,
for somebody who has the binaries and not the repository. Either way it is a
*user* service, on Linux under `~/.config/systemd/user`: this holds one person's ciphertext on one
person's machine, and a unit there needs no root to install, inspect or remove.
For a shared box, the system service above is the one to use.

```sh
systemctl --user status summareader-sync
journalctl --user -u summareader-sync -f
sudo loginctl enable-linger "$USER"    # or it stops when you log out
```

The script installs the binary and then runs `service install --user`, with
the library it chose written into the config file beside it, so the unit it
leaves is the same one the command and the console write. Edit the config file
rather than the unit, which is overwritten on the next install; `service
uninstall` and turning the switch off remove it.

The Docker path installed by `install.sh --docker` has no unit at all:
`restart: unless-stopped` and an enabled `docker.service` already bring the
container back, and a unit beside compose is a second thing to keep in step.
The console's switch is the exception — there, one checkbox covers both, and
one place to look when it did not come back.

## Finding it on a local network

The server advertises itself over mDNS as `_summareader-sync._tcp`, with
`scheme=https` in its text record, so a client
on the same network can offer it rather than asking somebody to read an IP
address off a router. `serve --no-announce` turns it off, for networks that
would rather nothing multicast and for hosted instances that have no reason to
shout on whatever network they sit in.

**Two things it does not survive, both worth knowing before relying on it.**

Docker's default bridge network does not carry multicast to the LAN, so a
container started by the compose file here is not discoverable. That needs
`network_mode: host`, which also gives up the port mapping — a deliberate
trade, not an oversight.

And on a host already running a responder of its own, discovery is uneven:
verified working between processes with avahi-daemon running, and
`avahi-browse` on that same host still does not list it. A client on another
machine is the case that matters and is the case least affected, but this is a
convenience that can fail quietly, which is why the address always works and
nothing depends on this.

## Kubernetes

A Helm chart is in `helm/summareader-sync/`; its `version` and `appVersion` are
the server's version, and the image tag is the same number. Build and push the
image with `scripts/push-image.sh` (`REGISTRY` overrides the default
`10.34.1.1:30095`). TLS is the server's own, so sync has no ingress or proxy in
front: the Service is a `LoadBalancer` on port 443 (`service.port`) and 8099, and the probes use HTTPS.

The chart never creates a Secret. Make one holding the pairing password
(`openssl rand -hex 24`) under the key `operator-token`, and pass its name:

```sh
helm install sync helm/summareader-sync \
  --set operatorToken.secretName=summareader-sync \
  --set service.loadBalancerIP=10.39.20.12 \
  --set publicURL=https://summareader-sync.example
```

| value | default | meaning |
|---|---|---|
| `image.repository`, `image.tag` | `10.34.1.1:30095/summareader-sync`, appVersion | the image |
| `hostNetwork` | `true` | share the node's network so the mDNS announcement leaves the pod; see below |
| `service.loadBalancerIP` | empty | the Cilium LB-IPAM address (`lbipam.cilium.io/ips`), and the address announced |
| `service.port` | `443` | the port devices use, so the address has none; 8099 is exposed too, for the mDNS announcement |
| `service.labels` | `{}` | extra Service labels; a Cilium LB-IPAM pool selects Services by label, so `loadBalancerIP` stays pending unless the Service carries the pool's label |
| `service.annotations` | `{}` | extra Service annotations |
| `tls.certManager.enabled` | `false` | a public certificate from cert-manager for the host in `publicURL` (below) |
| `tls.certManager.clusterIssuer`, `.secretName` | empty, `<chart name>-tls` | the `ClusterIssuer` (required when enabled) and the Secret it writes |
| `service.hostname` | `summareader-sync` | DNS name for k8s-gateway (`coredns.io/hostname`) |
| `publicURL` | empty | `SUMMAREADER_PUBLIC_URL`: the address a pairing QR carries; empty falls back to the request's `Host`; required with `tls.certManager` |
| `name` | empty | `SUMMAREADER_NAME`: the name devices discover; empty leaves PocketBase's default, "Acme" |
| `operatorToken.secretName` | required | Secret, key `operator-token`: the [web page's password](#the-web-page) |
| `operatorToken.idleMinutes` | `60` | `SUMMAREADER_PAIR_IDLE_MINUTES`: minutes the web page stays logged in unused |
| `alerts.enabled` | `false` | a PrometheusRule, `SummaReaderSyncDiskFilling`: a warning when the database's filesystem is fuller than `alerts.diskUsedRatio` (`0.9`) for `alerts.for` (`10m`). Needs the Prometheus Operator and a scrape of `/metrics`; `alerts.labels` adds labels for a `ruleSelector`. With it, unless `alerts.picturesMissing` is `false`, `SummaReaderSyncPicturesMissing`, a warning when the server drops picture rows whose file is gone, and `SummaReaderSyncPicturesHeld`, critical, when it kept them because too many were at once |
| `metricsToken.secretName` | empty | Secret, key `metrics-token`; empty leaves `/metrics` off |
| `persistence.size`, `.storageClass` | `5Gi`, cluster default | the data volume, kept on uninstall: the database and, under `blobs/`, the pictures. Pictures are most of it: one library of 90,000 articles holds about 1.5 GB of them. Raising it grows a bound volume in place where the storage class allows expansion; it cannot be lowered |
| `resources` | requests 20m CPU and 64Mi, limit 512Mi | the server idles near 40 MB; the limit is headroom for deleting or receiving a large library at once |

**`hostNetwork`.** Discovery is mDNS, which does not leave a pod network (see
[Finding it on a local network](#finding-it-on-a-local-network)). With
`hostNetwork: true` the pod shares its node's network, announces
`service.loadBalancerIP` (`SUMMAREADER_ANNOUNCE_IP`) rather than the node's own
address (with no `service.loadBalancerIP` set, the node's own address), and gets `dnsPolicy: ClusterFirstWithHostNet` so cluster DNS still
works. Kubernetes' `baseline` pod-security level forbids `hostNetwork`, so the
namespace must be labelled `pod-security.kubernetes.io/enforce: privileged`.
With `hostNetwork: false` the announcement is switched off
(`SUMMAREADER_NO_ANNOUNCE=1`); devices then need the address typed or scanned.

With `hostNetwork` the server is also reachable on its node's own `IP:8099`, not only the LB IP; firewall accordingly.

**Across networks.** The announcement reaches the server's own network only.
For devices on another VLAN, the router must repeat mDNS between the two; on an
EdgeRouter:

```
set service mdns repeater interface <LAN VLAN interface>
set service mdns repeater interface <cluster VLAN interface>
commit ; save
```

and the firewall must allow TCP 443 and 8099 from the device networks to the
LoadBalancer IP. Other routers are in the
[README](README.md#server-and-devices-on-different-networks).

**A public certificate.** The server's own certificate is self-signed, so a
browser warns once at the web page and every device pins its fingerprint. With a
certificate from a public authority neither is needed: the browser shows a
padlock, and a pairing code carries no fingerprint, because the device checks
the certificate the way a browser does. The server takes two settings, a
certificate file and a key file (`tls_cert`/`tls_key`, `--tls-cert`/`--tls-key`,
`SUMMAREADER_TLS_CERT`/`SUMMAREADER_TLS_KEY`), both or neither. It then refuses
to start without `publicURL`, since the certificate is for that host and the
QR must name it. It re-reads the files when they change, so a renewal needs no
restart. Use it on Kubernetes or a headless server, not under the desktop
console, which pins the certificate in its own data directory and names the LAN
address.

On Kubernetes, cert-manager makes and renews the certificate:

```yaml
publicURL: https://summareader-sync.example
tls:
  certManager:
    enabled: true
    clusterIssuer: letsencrypt-production
```

The chart adds a `Certificate` for the host in `publicURL`, mounts the Secret
read-only at `/tls` and sets the two variables. The host must resolve to the
server's address (`service.loadBalancerIP`) for the devices and the browser;
DNS-01 issues for a name nobody outside the network can reach, so the server
need not be public. A bare Ingress for the pairing page is gone: the page is served by
the server itself, at the one address.

SummaReader 0.151.0 or later drops a stored pin when the address it was paired
with answers as a sync server with a certificate the system trusts for that
name, so devices already paired follow the server onto the public certificate
without a new code. A device stored by a private IP address cannot get that
trust, keeps asking about the fingerprint, and needs a new pairing code.

**First device.** Open `https://<address>/`, type the operator token
and press *Connect a library*; scan the QR from the app. See
[The web page](#the-web-page).

## Administration

PocketBase's own dashboard is at `/_/`, and it is where backups, restores and
raw inspection live. Create a superuser to reach it:

```sh
./summareader-sync superuser create you@example.com --dir=./pb_data
docker compose exec sync summareader-sync superuser create you@example.com
```

**The dashboard and PocketBase's API under `/api/` answer only on the machine
the server runs on.** Anybody else gets a 403, whatever address the server is
bound to; the sync routes a device uses are not affected. From another machine,
tunnel to it:

```sh
ssh -L 8099:127.0.0.1:8099 you@sync-host    # then open https://127.0.0.1:8099/_/
```

The browser will warn about the certificate, because no authority signed it.
The fingerprint it shows in its certificate details is the one the server
printed at start.

A request that arrives through a reverse proxy counts as remote even when the
proxy runs on the same machine — the proxy's forwarding header gives it away —
so putting one in front does not open the dashboard to whoever it serves. In
the container the host is not "this machine" either: Docker relays the
connection from its bridge, so the dashboard is out of reach there, and the
`superuser` and backup commands through `docker compose exec` are what is left.

A relay on the same machine that adds no forwarding header does open it.
`ssh -R`, socat, stunnel or any layer-4 proxy hands the server a connection
from 127.0.0.1 with nothing to say whom it carries, so the dashboard and
`/api/` answer whoever reaches the relay. The superuser login, at five tries a
minute, is then all that stands in the way. Put an HTTP reverse proxy there
instead, or keep such a relay off any port the network can reach.

Logging in to the dashboard is limited to five attempts a minute per address,
asking for a join nonce to ten, and the users collection PocketBase creates for itself is closed: nothing here
signs anybody up, and left open it let anyone create accounts until the disk
was full. Both are put back on every start. No web page may call the server
either — CORS is off unless `serve --origins` names the pages that may.

**Behind a reverse proxy those limits are per proxy, not per client.**
PocketBase counts by the connection's address unless its trusted proxy
headers are set, and through a proxy every connection is the proxy's, so ten
joins a minute is ten for everybody together. Set them in the dashboard under
Settings › Application › IP proxy headers › Trusted IP proxy headers, to the
header the proxy writes (`X-Forwarded-For` or `X-Real-IP`), with IP priority
at "Use rightmost IP" so the address the proxy appended is the one used. Only with a proxy in front: set
on a server the network reaches directly, the header is whatever a client
writes, and the limits stop applying.

**What an admin interface here can and cannot do is decided by the encryption,
not by effort.** The server holds opaque ciphertext and no keys. So it can:

- list, enrol and revoke devices, and see when each last synced
- back up and restore the whole store
- delete an account's data outright, which is what `/wipe` is
- report how much space an account is using

And it cannot, ever:

- delete a feed, or show you one — it does not know what a feed is
- apply retention by content, age of an article, or read state
- search anything

Those belong in the app, which has the keys. An admin screen offering them
would either be lying or would mean giving the server the keys, which is the
one thing this design exists to avoid.

**Pictures are files, not rows.** They live in `blobs/` in the data directory,
one file per picture, and the database holds only their names and sizes.
PocketBase's own backups and a copy of the whole data directory include them;
a backup or restore of `data.db` alone does not, and restores a library whose
pictures are missing. Back up and restore the directory, not the file.

At start, once any pictures still in the database have moved, and then daily,
the server checks every row against its file. A row whose file is missing or
the wrong size is dropped, and the log names its account and picture: the
server holds no key and cannot rebuild it, but without the row the picture
answers 404 rather than failing, and the next upload of it is stored again. A
download that finds the file gone drops the row the same way. `/metrics`
counts both as `summareader_server_blobs_missing_total`, and anything above
zero means the volume lost files.

The check drops nothing for an account whose `blobs/<account>/` directory is
gone, or whose faulty rows are more than 1% of its rows and more than 10: that
is a volume restored or mounted without its pictures, and dropping the rows
would leave the files, once put back, matching nothing. It says so in the log
instead, and `summareader_server_blobs_missing_held` counts the rows it kept
until a run finds them fine. Restore the files and restart, or wait for the
daily check. A download whose account directory is gone answers 404 and keeps
the row too.

The first start of a version that keeps pictures as files moves them out of
the database, and there is no way back: an older version finds the rows
empty and cannot read the files. Back up the whole data directory before
upgrading.

A backup taken here is safe to keep anywhere, and **useless without the
recovery code** — it is ciphertext. That is a feature, and it is also the thing
to remember before relying on the backup as your only copy.

## Ceilings, if you are hosting for somebody else

Both of these are **off**, and stay off unless you set a number. If you
self-host, the disk is yours and you can already see it — there is nothing here
for you. They exist for the case where somebody else's growth is your bill.

**Storage.** Each account has a `quota_bytes` field, editable in the dashboard.
Zero means no ceiling. Set it and the account is refused an append or a new
blob once its stored payload would exceed it — answered as `507` with a
sentence the app shows the person, not a status code they can do nothing with.

Usage is summed at the check rather than kept in a counter column, so it cannot
drift out of step with wipes and deletions. Payload bytes only: row overhead
and indexes are real disk too, but a ceiling somebody can reason about is worth
more than one that is exactly right.

**Request rate.** PocketBase ships its own rate limiter, under Settings → Rate
limits in the dashboard. It is on — the server turns it on at every start, for
the dashboard's login — but none of its rules reach a sync route until you add
one. Rules match by path prefix, so
`/append` and `/blob` can be limited without any code here. It is per-client,
not per-account, which is the right shape for abuse and the wrong shape for
billing — if you ever need a ceiling per paying account, that is a different
mechanism and this is not it.

**Neither of these prunes anything.** The log is append-only: read state and
highlights append to it forever, so an account grows with use, not with the
size of the library. A quota over a log nothing prunes is a ceiling an active
account eventually reaches whatever it stores, and today the only remedy the
server can offer is a wipe.

## Metrics

`GET /overview` answers the same token with the console's version of the same
question: totals, plus every device with its label, last-seen and how much it
has appended, and each library's devices, entries and bytes by its id. Not
the library's name: that is only on `/operator/devices`, on the operator
token, since this one is the token handed to a dashboard. It exists because `/metrics` is counts-only by design — a
per-device table there would mean Prometheus labels carrying people's device
names — and because `/devices` answers a *device* token and is scoped to that
device's account, which an operator's console does not have. Nothing in it
describes the contents of an entry, for the same reason nothing in `/metrics`
does: the server cannot read one.

`GET /metrics` answers in the Prometheus text format when
`SUMMAREADER_METRICS_TOKEN` — or `metrics_token` in the
[config file](#configuration) — is set, and 404s when it is not. The scraper
sends it as a bearer token.

```sh
SUMMAREADER_METRICS_TOKEN=$(openssl rand -hex 24) ./summareader-sync serve
```

Accounts, devices, log entries, blobs, bytes held — in total and per account,
because "the server is full" is never the useful form of that question. Plus
the version (`summareader_server_build_info`, a label on a constant 1), the filesystem's size and free space (`summareader_server_disk_bytes`,
`kind="total"|"free"`; not on Windows), the database files' size on disk (`summareader_server_database_bytes`, by
file, write-ahead log included), the picture files the daily sweep removed because no row named them
(`summareader_server_blob_orphans_removed_total`), the picture rows dropped because their file was missing or the wrong size
(`summareader_server_blobs_missing_total`) and those the last check held back because too many were at once
(`summareader_server_blobs_missing_held`), CPU, memory, goroutines and uptime.

`docs/grafana/sync-server.json` is a Grafana dashboard for them: what
the server holds, how fast the log grows, which account grew, and whether the
process is up. It expects the job name `summareader-sync`, and the job is a
dashboard variable, so a scrape that calls it something else picks its own
from the dropdown.

**The database counts are at most a minute old.** Counting reads the log, so
the server does it in one pass at most once a minute, never two at once, and
both `/overview` and `/metrics` answer from the last pass: a scraper polling
every 15 seconds and an open console cost no extra reading. The first request
after start waits for the first pass; after that a request that finds the
counts older than a minute gets them at once and starts the next pass behind
itself. `/overview` says when they were taken in `computed_at` (RFC 3339, UTC)
and `/metrics` in `summareader_server_stats_computed_timestamp_seconds`. The
device rows in `/overview` (label, revoked, last seen) are read on every
request, so a rename or a revoke shows at once; only each device's entry count
comes from the pass. The console asks every 30 seconds while its window is on
screen, not while it is minimised or hidden, and its counts line ends with
"counts as of" the time of the pass.

**A monitoring system does not get a device token.** One credential that can
both scrape and read the log is a monitoring system that has the library, so
this is its own secret. Everything reported is a count, a byte total or an age:
the server holds ciphertext and cannot read an entry, and a test asserts that
no payload ever appears in the output.

## Checking a deployment

```sh
./scripts/smoke.sh          # build, start, exercise the contract
./scripts/smoke.sh --clean  # and remove the container and its volume
```

Twelve checks: that the image builds and starts, that all five operations
answer, that an unauthenticated request is refused, that a second device can
enrol without a shell, that listed devices do not carry their tokens, and that
the log and the blobs survive a restart. The unit tests cover the handlers;
this covers everything around them that can be broken while every test passes.
