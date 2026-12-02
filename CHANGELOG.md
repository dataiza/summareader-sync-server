# Changelog

The version a release is tagged with is the one in `version.go`, and the
release workflow refuses to publish without a section here that names it.

## 4.4.0

- **Configuration › Bind address folds back.** *Fewer addresses* follows *Other addresses* once the full list is open.
- `POST /blob-batch` takes up to 100 pictures (20 MB together) as `{"blobs":[{"name","payload"}]}` and answers `{"count": N}`, syncing their files together and committing their rows in one transaction; on a networked volume that measured 3 ms a picture against 18 ms for six single uploads at once. `PUT /blob/{name}` is unchanged.

## 4.3.0

- **Configuration › Bind address shows the usual choices.** This machine's address, `127.0.0.1`, `0.0.0.0` and the first address on a real interface, with *Other addresses* for the rest, instead of every address the machine has.
- **Copy buttons say so.** *Copy*, *Copy code* and *Copy web page address* change to *Copied* with a tick for two seconds when pressed.
- Picture uploads and downloads and batched appends (`PUT`/`GET /blob/{name}`, `POST /append-batch`) leave a row in the request log only when they are refused or fail. A first sync used to write one per picture and batch, which made the log database the larger of the two and added a write to every upload. Every other route is logged as before.
- `GET /subscribe` answers `"log"` beside `"head"`: an id for the library's log, made with the library and replaced whenever its log is emptied (a device's wipe, *Delete synced data*, deleting the library). A wiped library counts from 1 again, so once its new log grew past where a device left off, the head alone could not tell the device it was reading a different log; a changed `log` can. Libraries that exist before the upgrade are given one on the first start. Appends leave it alone, and older apps ignore it.

## 4.2.0

- **The pairing dialog offers one address.** Where the machine has several, the window shows the one a phone should use, selected, with *Other addresses* to show the rest as before: the bound address when one is set, otherwise the first that is not a virtual interface's. Kubernetes interfaces (`k8s-`, `cni`, `flannel`, `cali`) now count as virtual and go to the back, as Docker's and libvirt's already did. The bind *Address* menu still lists every address.
- **A device can delete its own library from the server.** `DELETE /library` with `{"confirm": "<short ID>"}`, on the device's token and over TLS only, deletes the caller's library as *Delete this library from the server* does, with its entries, pictures, devices, events and recovery code, and answers when done with `{"entries": N, "blobs": N}`. A wrong short ID answers 400 `{"error":"not confirmed"}`, and while another deletion or a wipe runs it answers 409 `{"error":"a deletion is already running"}`. Every token of the library is refused (401) afterwards.

## 4.1.0

- The container image builds again. Its web stage installs Flutter 3.47.0, the version CI uses, from the official archive (checked against its SHA-256), in place of an image published only up to 3.44.0, whose Dart was too old for the console since 3.4.0; and it copies the tray icon the console bundles as an asset, without which the page has not built since 3.5.0.
- The web page's title is no longer cut to *SummaR…* on a phone or a browser window narrower than about 660 pixels: it breaks between words, and on a narrow page *Log out* goes under it. The login screen draws the same header as the page, with the version and the tagline, and the browser tab is named *SummaReader Sync Server* and the version.
- A library's view in the window and on the web page has *Delete this library from the server*: after you type the library's short ID it deletes that library alone, with its entries, pictures, paired devices, events and recovery code, and compacts the database when more than half of it is then free; the other libraries stay, and keep syncing, enrolling and joining while it runs. Its devices keep their own copies and are refused afterwards (401), so the app shows them as unpaired. The route is `DELETE /operator/libraries/{id}` with `{"confirm": "<short ID>"}`, on the operator token and over TLS only. It shares `GET /operator/wipe` with *Delete synced data*, which names the library while one is being deleted, and only one deletion of either kind runs at a time; that library's uploads, new devices and renames wait (503) meanwhile. When it ends the library list says *Deleted <name> (N entries).*
- *Delete synced data* no longer says the first device reconnects with only the address: since 4.0.0 it needs a server code.
- The window and the web page list every library on the server, also when there is only one: its name (*Unnamed* until the app sends one), its short ID (the first eight characters of its id, as `abcd·efgh`, the same the app shows) and its devices, entries and size. Pressing a library opens its own view with its devices and its unused codes, and *Back* returns to the list. The page-wide device list is gone; *Cancel unused codes* stays under the list.
- *Add this server to a device* is now *Connect a library*, with a line under it saying what the code does: a device spends it to bring one of its libraries to the server.
- `GET /devices` carries `account_id`, the library the calling device syncs, so the app can show the library's short ID for a library that started syncing before `POST /accounts` said so.

## 4.0.0

**Breaking: a library is made from a one-time code.** A server of this version refuses an app that claims it with the address alone; SummaReader 0.158.0 or later spends the code from *Add this server to a device*. Devices already paired keep syncing with their tokens.

- A library's first device spends a one-time server code. *Add this server to a device*, in the window and on the web page, shows a code (`ABCD-EFGH`) as a QR and as text, good once for 15 minutes; the device spends it on `POST /accounts` with `invite`, which makes its library under the app's name and pairs it in the same step. The code carries the server's address, its fingerprint and itself, never a token or a key, and the server keeps only its SHA-256. `POST /operator/invites` issues one and `DELETE /operator/invites` cancels the unspent ones; expired and spent codes are swept at start and daily, and *Delete synced data* clears them.
- `POST /accounts` with no token and no valid code answers 403 `{"error":"code_required"}`, the same on an empty server as on a full one; it used to make the first library on an empty server for whoever asked, and answer 401 otherwise. Ten wrong codes from one address (on IPv6, one /64) in ten minutes are answered 429; a request with no code is not counted. A device that already has a token makes further libraries as before. Only SummaReader 0.158.0 or later can start syncing with this server.
- *Create first device* and *Add a device* are gone from the window and the web page, with `POST /operator/pairing` and `POST /operator/enroll` behind them: another device joins an existing library with the app's own code. The window's button is off while its own server is stopped. Unspent server codes are counted under the device list (*N server codes not used yet*), and *Cancel unused codes* cancels them with the unused device tokens. `/operator/devices` and `/overview` carry `invites`. `summareader-sync first-device` is unchanged, for a server with no screens.
- The window and the web page group the device list by library when the server holds more than one: each library is headed by its name and its devices, entries and size, and a library with no name yet is *Library 1*, *Library 2* in the order it was made. Unused codes are counted under the library they belong to. With one library the list looks as before.
- `GET /operator/devices` and `/overview` list `libraries` (`id`, `devices`, `entries`, `bytes`, in the order they were made); only `/operator/devices`, on the operator token, carries each library's `label`. The window lists its own server from `/operator/devices` when it has the certificate.
- `POST /accounts` takes an optional `library`, the app's name for the library it makes, and `POST /library` with `{"label": …}` on a device's token renames the caller's own library; an empty name clears it. Both names, and the device's `label` on `POST /accounts`, are trimmed and refused with 400 past 200 characters, where a long device name used to fail with 500.
- Under `--insecure-http`, the operator routes that rename, stop, resume and remove devices answer 404 over plain HTTP from anywhere but the server's own machine, as the web page's routes already did, so the operator token is not sent across the network in the clear. `summareader-sync devices` against `http://127.0.0.1` keeps working.
- The pairing QR code is drawn black on white in the dark theme too. It was drawn light on dark there, and phone cameras did not recognise it. Clicked, it opens at 0.4 of the screen's shorter side rather than 0.8.

## 3.5.0

- The pairing QR code can be clicked, or reached with Tab and opened with Enter or Space, to show it large over the dialog, in the window and on the web page. A click anywhere or Escape closes it again.
- In *Delete synced data*, Enter after typing the word deletes, and Tab moves from the field to the *Delete* button, which shows a focus ring and answers Enter and Space. The dialog no longer trips over its text field while closing.
- The console window has *Copy web page address* and *Open web page* under *How it is reached*, beside the web page's password. A server bound to every interface gives the first LAN address, so the copied address works from another machine.
- The console window has *Delete synced data* and the server's settings, as the web page does; the address stays with the window's own address control. The window's dashboard button is now *Open PocketBase dashboard*.
- The console window pairs through the server like the web page does. A library whose devices were all removed is offered *Add a device* in both, and the window no longer makes a second library there.
- A device is listed and counted as paired only once the server has heard from it; closing the code dialog pairs nothing. Codes shown and not used are counted under the list, with *Cancel unused codes* in the window and the web page.

## 3.4.1

- The Mac console is built again. Since 3.3.0 the web page's build log went to the same output the packaging script read the app's path from, so both Mac builds (the download and TestFlight) failed with "File name too long" and 3.3.0 and 3.4.0 shipped without them.

## 3.4.0

- Updating the desktop window works again. GitHub now serves release downloads from `release-assets.githubusercontent.com`, which the update refused as "not GitHub over https"; any `githubusercontent.com` host is now accepted, and the download must still match the signed checksum list.
- The Windows download is an installer, `summareader-sync-console-windows-x64-setup.exe` (Inno Setup), in place of the zip: a Start menu entry, an optional desktop icon, per user or for all users, and an uninstaller that removes the server's user and system service entries and keeps the library (the system one only when it has administrator rights). An upgrade over a running user service starts it again. It is not signed, so Windows shows "Windows protected your PC" (*More info*, *Run anyway*), which is expected.
- `GET /operator/config` lists every setting with its value, the layer that decided it (`default`, `file`, `env` or `flag`) and whether the page may change it; tokens are reported only as set or not. `PUT /operator/config` saves `http`, `public_url` and `pair_idle_minutes` to the config file when neither the environment nor a flag sets them, and answers that a restart is needed. An empty or null `public_url` removes it from the file. Both are on the operator token.
- The server page shows the server's settings and saves the three it may change (address and port, public address, log-out time), saying that they take effect when the server restarts and what it runs with until then; emptying the public address clears it. Anything the environment or a command-line flag sets is shown as read-only with its owner named, and tokens only as set or not set.
- The desktop window starts its server with `serve --config=<file>` alone, and keeps the address, the library's directory (even when it is the config file's own) and both tokens in that config file (written 0600) rather than in the server's environment or in the unit's `Environment=` lines. Tokens an older unit carries are copied into the file, so devices, scrapers and the page keep working. The web page password is shown in the window under *How it is reached*, masked, with *Copy* and *Change*; *Change* restarts a server the window runs.
- The desktop window has a tray icon (a menu-bar icon on macOS) with *Open* and *Quit*, and closing the window hides it there: the window's server keeps running until *Quit*, which stops a server the window started and never a service's. Launching the console again brings a hidden window back. On a Linux desktop without a tray, closing still stops the server, and *When it starts* says so.
- `summareader-sync service install --user` installs the server as a service of the user running it and starts it: a systemd user unit on Linux (the same `~/.config/systemd/user/summareader-sync.service` the window writes), a launchd agent on macOS (`~/Library/LaunchAgents/sk.dataiza.summareader-sync.plist`) and an entry in the user's Run key on Windows (`SummaReader Sync`, run without a console window, and needing no administrator rights). The service runs `serve --config=<file>`; `--http` is written to that file, which otherwise keeps its address or gets `127.0.0.1:8099`. `service uninstall|start|stop|status --user` do the rest, and `status --json` prints `installed`, `running`, and the `config` and `exe` the installed service runs. A binary inside an AppImage's mount is refused: pass `--exe`. So is one macOS runs from a temporary copy (AppTranslocation): move the app to Applications first. Installing a user service while a system service is installed, or the other way round, warns that both would start and contend for the port.
- The desktop window's *Start at login* is that command, so it is there on macOS and Windows too, not only on Linux. A Linux unit an older window wrote, with the address, data directory and tokens on its own command line and in `Environment=` lines, is rewritten when the window opens — also when it only finds that server already running: those settings go into the config file with the values the server was using, so devices, scrapers and the page keep their passwords, and the new unit runs the file. The *docker compose* unit is Linux only and still written by the window.
- `summareader-sync service install --system` installs the server as a service of the machine, started at boot, and needs an administrator (sudo on Linux and macOS): a systemd system unit run by a `summareader-sync` account made for it, with the library in `/var/lib/summareader-sync`; a launchd daemon in `/Library/LaunchDaemons` with the library in `/Library/Application Support/summareader-sync`; a Windows service `SummaReaderSync` run as LocalSystem, with the library in `%ProgramData%\summareader-sync`, readable by administrators only. The binary is copied beside it, the address defaults to `0.0.0.0:8099`, and install prints the address, the web page password and the certificate fingerprint, or writes them as JSON to `--password-out`. `--copy-from DIR` copies an existing library into it, never over one that is there. `uninstall`, `start`, `stop` and `status --system` do the rest; `status` needs no administrator. `service install --user` now also makes the web page password and the metrics token when the config file has none, and prints the address and the password.
- The desktop window installs the system service too: *Run from boot (advanced)* under *When it starts* asks for the address (`0.0.0.0:8099` unless changed) and whether to copy this library to it, stops the window's own server, and runs `service install --system` with the administrator rights the system asks for (pkexec on Linux, from a copy of the server in `~/.cache/summareader-sync` because root cannot read an AppImage's mount; an administrator prompt on macOS and Windows). It then shows the web page password with *Copy*, keeps the address, password and certificate fingerprint in `system-service.json` (0600) beside its config file, removes a user service that would come back into the same port, and manages the server like a remote one: its status, no *Start* or *Stop*, and the server's own settings under *How it is reached*. A window that finds a system service it has no link to asks once for the address and password, and shows the certificate it learns before keeping it. The window's own *Start* is refused while the system service answers on the same port. *Uninstall* is elevated too, keeps the library, and is confirmed with `service status --system` before the window lets go of the link. A pairing code for the system service offers this machine's network addresses, as for the window's own server, unless the service binds to loopback alone. When the service runs and stops answering at the address the window has, because it was changed in its settings, the window offers to connect again.
- `scripts/install.sh` installs the user service with `service install --user`, so its unit runs `serve --config=<file>` like the window's, with the address, the library and both passwords in the config file beside the library; it prints the web page password. `scripts/summareader-sync.service`, the template it used to fill in, is gone, and the Linux headless bundle no longer carries it. A unit an earlier script installed is rewritten by the window when it opens, which now also takes the passwords the command made for it.

## 3.3.0

- **The server page's *Delete synced data* now empties the whole server**: every library, account, device, recovery code and picture file, keeping only the instance id. Devices keep their own libraries and are refused until connected again, the first one with only the address, since a server with no accounts provisions "My devices" for the first caller. A device's own wipe (`/wipe`) is unchanged.
- **The page at `/` is now the console's own screens**, built for the browser: the server's status, pairing, the device list and *Delete synced data*, in place of the separate pairing page. `/pair` redirects there. The password is still the operator token, kept in that browser until *Log out* or the same idle logout (`pair_idle_minutes`). A new device is named "A new device" and renamed in the list. The page still loads nothing from anywhere but the server and registers no service worker. `GET /operator/devices` now also carries the overview's counts (`accounts`, `entries`, `blobs`, `bytes`, `computed_at`) beside `devices`. A server built without the page serves a short note at `/` saying how to build it.

## 3.2.0

- Each device records which device enrolled it (`enrolled_by` in `/devices`). Nothing acts on it yet.
- `POST /accounts` makes a new account (a space) and its first device token. It needs no token while the server has no account, and any device's token afterwards, so strangers cannot fill the disk and an invited person can still make a space of their own. The account label stays empty, because the name is kept encrypted by the devices.

## 3.1.0

- **No administrator-setup link in the log.** PocketBase printed a link with a token on every start while no superuser existed, and anyone who could read the log could use it to become one. It is no longer printed; `summareader-sync superuser create` makes the account, as RUNNING.md already says.
- **A picture whose file is gone no longer blocks its own upload.** At start, after any move of pictures out of the database, and then daily, the server checks each picture's row against its file, and drops a row whose file is missing or the wrong size, naming the account and picture in the log. Until now such a row made every download of the picture fail and every upload of it a no-op, so no device could put it back. A download that finds the file gone drops the row too and answers 404. `/metrics` counts them as `summareader_server_blobs_missing_total`, the Grafana dashboard shows it as *Pictures missing*, and with `alerts.enabled` the chart's PrometheusRule warns when it rises (`SummaReaderSyncPicturesMissing`; `alerts.picturesMissing: false` leaves it out). A volume that came back without its pictures is not taken for lost files: an account whose `blobs/<account>/` directory is gone, or with more than 1% and more than 10 of its rows faulty, has nothing dropped, the log says so, `summareader_server_blobs_missing_held` counts the rows kept, and the alert `SummaReaderSyncPicturesHeld` fires on it. A download whose account directory is gone answers 404 and keeps the row.

## 3.0.0

- **Pictures are files on the volume, not rows in the database.** Each picture is kept under `blobs/<account>/` in the data directory, as the ciphertext the device sent, and the `blobs` table holds only its name and size. A delete removes the pictures in one go instead of freeing their pages one at a time, and the database stays the size of the log. The API and the quota are unchanged: `size` counts the same bytes the payload did. The first start moves existing pictures out to files in the background, pictures still being served meanwhile, and a server stopped halfway carries on where it was. It does not start while the volume lacks room for the files plus 64 MB, and says so in the log. Once more than half the database is free pages, the server compacts it, with the working copy in a temporary file rather than in memory, and skips that too when the volume is short. **There is no way back:** the previous version cannot read a picture that has moved, so back up the whole volume before deploying this one. A sweep at start and daily removes picture files no row names once they are an hour old, and `/metrics` counts them as `summareader_server_blob_orphans_removed_total`. An upload that meets a wipe of its library answers 503, like an append. A blob name that is not a plain file name (letters, digits, `-`, `_`, `.`, not starting with a dot) is refused with 400. **Back up the data directory, not `data.db` alone:** a database-only backup no longer holds the pictures.
- **The device table keeps itself current.** The pairing page reads the devices again every five seconds while it is open and in view, so a device that is syncing shows its entries climb without a reload. The refresh does not count as activity, so the idle logout still comes.

## 2.6.1

- **A delete gives the disk space back.** SQLite keeps deleted pages in the file for reuse, so after Delete synced data `data.db` stayed the size it had full (400 MB with nothing in it). The server now compacts the database at the end of a delete, from the page or a device, while uploads are still refused; the page says *Compacting the database…* meanwhile.

## 2.6.0

- **Delete synced data shows its progress.** The server page's wipe runs in the background and deletes a few thousand rows at a time, so the page shows a bar and "Deleted N of M entries, K of L pictures" instead of one long "Deleting…", and a reload finds it again. `POST /operator/wipe` now answers 202 with the totals, a second one while it runs answers 409, and `GET /operator/wipe` gives the progress. Uploads to a library being emptied answer 503 until it is done; a device's own `/wipe` deletes in batches too. A server stopped halfway leaves the library partly emptied with no receipt, and deleting again finishes it.

## 2.5.1

- **The disk alert and the Disk used gauge work.** Their query divided free by total across a label the two sides differ in, so it matched nothing: the gauge stayed empty and the alert could never fire. Both now divide `ignoring(kind)`.
- **Two first pairing presses at once both get a code.** One of them could answer 500: both found no certificate yet, both made one, and the second write failed on the first's file. Creating the server's certificate is now one at a time.

## 2.5.0

- **How full the disk is**: `/metrics` reports the database filesystem's size and free space (`summareader_server_disk_bytes`), the Grafana dashboard shows it as a *Disk used* gauge, and the chart can install a PrometheusRule that warns at 90% (`alerts.enabled`).
- **Chart: volume 5Gi by default**, up from 1Gi. A library of about 90,000 articles holds some 1.5 GB of pictures, which a 1Gi volume cannot take.

## 2.4.0

- **The version in `/metrics`** as `summareader_server_build_info{version="…"} 1`, and a *Version* figure first on the Grafana dashboard.
- **The database's size on disk** in `/metrics` (`summareader_server_database_bytes`, by file, write-ahead log included), and on the Grafana dashboard: an *On disk* figure beside *Ciphertext held*, and a *Size* panel with both over time.
- **Add another device** under a shown pairing code goes back to the form, so pairing several devices needs no reload. The shown code is cleared from the page.
- **Delete synced data is folded away** until its heading is clicked.
- **`process_cpu_seconds_total` in `/metrics`**, so the Grafana dashboard's CPU panel has data. CPU time is read from the system (getrusage, or GetProcessTimes on Windows).

## 2.3.1

- **Chart: memory limit 512Mi**, up from 256Mi. The request stays at 64Mi; the server idles near 40 MB, and the limit is headroom for a wipe or a large library arriving at once.
- **Deleting synced data no longer runs the server out of memory.** The wipe loaded every entry to delete it one at a time; on a library of 96,000 entries that passed the chart's 256 MiB limit, the server was killed halfway, the page said the server did not answer, and nothing was deleted. It is now one SQL delete per table: a 60,000-entry library peaks at 101 MB instead of 327 MB. The same wipe serves a device's own Delete everything.
- **The page's tab is called "SummaReader Sync"**, not "Pair a device".

## 2.3.0

- **Delete synced data from the pairing page.** A button at the bottom empties the library on the server after you type `delete`: every entry and picture goes, devices stay paired and are told who emptied it, and any device that still syncs uploads its library again. Also `POST /operator/wipe` with `{"confirm":"delete"}`.

## 2.2.0

- **The pairing page stays logged in across reloads.** The operator password is kept in the browser until **Log out** or until the page has gone unused for an hour; a tab left open logs itself out when the hour passes. `pair_idle_minutes` (`SUMMAREADER_PAIR_IDLE_MINUTES`, chart value `operatorToken.idleMinutes`) changes the hour.
- **Devices as a table.** The page uses the width of the window, and the device list has columns: name, status, last seen, build, entries, and the actions.

## 2.1.0

- **The pairing page at the bare address.** `https://<server>/` opens the same page as `/pair`, which keeps working. Only the root itself: an unknown path is still a 404.

## 2.0.0

- **A public certificate.** `tls_cert` and `tls_key` (`--tls-cert`/`--tls-key`, `SUMMAREADER_TLS_CERT`/`SUMMAREADER_TLS_KEY`) make the server serve a certificate from a public authority instead of its own. It refuses to start with one and no `publicURL`, re-reads the files when they change so a renewal needs no restart, and keeps the loaded certificate if a re-read fails. With it, pairing codes, `first-device` and the `/pair` page carry no fingerprint, and `devices` pins the configured file's. SummaReader 0.151.0 or later drops a stored pin when the address it was paired with answers as a sync server with a certificate the system trusts for that name; a device stored by a private IP address keeps asking and needs a new pairing code.
- **The announcement names the public address**: mDNS gains `url=<publicURL>` when `publicURL` is set.
- **`/pair` lists and removes devices**, through the new `GET /operator/devices` (operator token).
- **Breaking: the Helm chart's `pairIngress` is removed**, with its Ingress and the Traefik `ServersTransport` it needed. The server's own certificate now makes `/pair` trusted by a browser at the one address. Use `tls.certManager.enabled`, `tls.certManager.clusterIssuer` and `publicURL` instead; `pairIngress` values left in place are ignored.
- **A configured certificate has to cover `publicURL`.** The server refuses to start when it does not, rather than hand out codes every device would refuse. `first-device` and `devices` refuse half a pair (only `tls_cert` or only `tls_key`), as serve does. The desktop console does not support `tls_cert`: it pins its own certificate and names the LAN address, so use it on Kubernetes or a headless server.

## 1.7.0

- **The Helm chart can put the pairing page behind an Ingress with a public certificate.** `pairIngress.enabled` adds an Ingress carrying only `/pair` and `/operator/pairing`, with a certificate from cert-manager (`pairIngress.clusterIssuer`), so a browser shows no warning. Sync never goes through it: devices keep the server's own pinned certificate, and the QR the page draws names `publicURL`, which the chart requires with it. `service.annotations` tells the ingress controller to reach the pod over HTTPS; RUNNING.md has the Traefik example. Keep that host on the LAN. Docker and the binary are unchanged.

## 1.6.0

- **Pair a device from a browser.** `/pair` shows the pairing QR code a phone scans: *Create first device* while the server has no library, *Add a device* after. Its password is the operator token (`SUMMAREADER_OPERATOR_TOKEN`); without one the page is off. It answers only over TLS, keeps the password in memory, loads nothing from elsewhere, and is never cached. It cannot make a second library: with more than one it refuses.
- **A Helm chart**, in `helm/summareader-sync/`: one replica on a ReadWriteOnce volume, a LoadBalancer Service on 443 and 8099, `hostNetwork` (on by default) so the server can announce itself, and `service.labels` for LB-IPAM pools that select by label. `scripts/push-image.sh` builds and pushes the image at the chart's version.
- **`announce_ip`** (`--announce-ip`, `SUMMAREADER_ANNOUNCE_IP`): the address announced on the local network. Set it to a LoadBalancer IP so discovery names an address that does not move with the pod.
- **`public_url`** (`--public-url`, `SUMMAREADER_PUBLIC_URL`): the address a pairing code carries, for a server that cannot know how devices reach it. Unset, it is the address the browser used.
- **README: server and devices on different networks.** mDNS stays on one network segment; the section says how to repeat it on EdgeOS, UniFi, OPNsense/pfSense and Avahi, and which ports to open.

## 1.5.1

**The console builds again.** The AppImage build now uses the appimagetool that the app has used since 2026-11-06; upstream rebuilt it, and 1.5.0 stopped at the checksum before anything was published. This release carries everything listed under 1.5.0.

## 1.5.0

- **A join signature can name the server.** The `/join/nonce` reply now says `"sign": "v2"`, and a join that sends `"sign": "v2"` is checked against a signature over this server's instance id and the nonce, so a signature a hostile server or a man in the middle relays from elsewhere opens nothing. A join without the field is checked as before, for apps that do not send it yet.
- **A legacy recovery proof joins once.** A code made before signed joins still lets a device in, but the server clears its verifier in the same join, and the app sets a signed one straight after. An app too old to do that leaves the code unable to join until a paired device makes a new one.
- **Join nonces are limited to ten a minute per address**, and a full store drops the nonce nearest its end instead of refusing every join for two minutes. Behind a reverse proxy, set PocketBase's trusted proxy headers; RUNNING.md says how.
- **`/wipe` no longer sends database error text back**, keeps the partial result beside a fixed message, and refuses a device name over 200 characters before deleting anything.
- **The longest `/subscribe` hold is four minutes**, under PocketBase's write timeout of five, so a full hold ends in an answer rather than a reset.
- **Parallel blob uploads cannot overshoot an account's ceiling**: the check and the save are one transaction, as appends already were.
- **The Docker build sees only the Go module.** A `.dockerignore` keeps `pb_data/`, with its database and TLS key, out of the build context and cache.
- **`devices` refuses plain http to anything but this machine**, and warns on stderr when the token is passed as `--token` rather than through `SUMMAREADER_OPERATOR_TOKEN`.
- **The console checks an update before it installs it.** Each release now carries `SHA256SUMS`, a checksum of every file in it, and `SHA256SUMS.sig`, its Ed25519 signature. The Linux console installs an update only when the signature matches the key built into it and the downloaded AppImage matches its checksum. It also refuses a download that is not https from GitHub, or that stopped before its full length. A refused update changes nothing. **Releases before this one carry no signature**, so a console from before this change updates to it as before, and from then on refuses an unsigned release.
- **The config file is private.** A setting saved in the console leaves `summareader-sync.json` readable by its owner alone (0600), as the server already wrote it. The file can hold the operator and metrics tokens.
- **Three smaller gaps closed in the console.** A release build no longer runs a server binary or compose file found in the folder it was started from; it looks beside itself and on PATH. A server with no certificate yet gets no pairing code for the network, because the code would send the token unencrypted; the dialog says to start the server once. A copied pairing code or token is taken off the clipboard after a minute, unless something else was copied since.

## 1.4.1

**The console AppImage no longer breaks the systemd unit.** A change of name, address, data directory or binary/container in the AppImage console rewrote the unit with the server inside the image, a path that is gone once the console closes, so the service did not come back at the next login. The rewrite now keeps the server the unit already names. A unit an older AppImage console broke this way gets the server on PATH or in `~/.local/bin`, and with neither the console says so and leaves the unit as it is.

## 1.4.0

**A second Linux console hands itself to the running one.** Starting the console AppImage while another console runs no longer opens a second window, which could start a second server on the same address and library. The same file at the same version brings the running window forward. Another file or version asks "SummaReader Sync <version> was started. Close this version and switch to it?": **Switch** stops the server the console supervises, as closing the window does, and starts the other file; a server run by the systemd unit is left running. The new console then offers the applications menu as before. **A console older than this change cannot take the hand-over**, so the first move to it still starts beside the old console: close the old one by hand first. *Restart now* after an update now waits for the old console to exit before it starts the new one.

**`--install`.** `./SummaReaderSync-<version>-x86_64.AppImage --install` puts the console in the applications menu without asking, also after an earlier "Not now". It survives the switch above.

## 1.3.1

**The Linux console is built again.** 1.3.0 was never published: the tool that packs the AppImage was rebuilt upstream on the day, and the new build refuses an image whose top folder only its owner can read. Ours was such an image. Everything in 1.3.0 is in this release.

## 1.3.0

**Each device shows which build of the app it runs.** The console's device row and `summareader-sync devices list` add a line such as `SummaReader 0.138.0 · Android · premium`, from app 0.138.0 on. The server keeps it in a new `client` field on the devices collection, added on start with nothing to do; a device on an older app shows no line. A request whose User-Agent is not the app's leaves the field as it was.

## 1.2.0

**A Windows console.** The release now has the console for Windows, as `summareader-sync-console-windows-x64.zip`, with the server and the C++ runtime inside it: unzip it and open `summareader_sync_console.exe`. It is not signed, so Windows may warn about an unknown publisher first.

**The TestFlight build is packaged again.** Its upload stopped before packaging on an entitlement key that was written wrongly, and the wait for Apple's notary is longer.

## 1.1.0

**The console reads the database once a minute, not all the time.** It asked the server for its statistics every 2 seconds, and each answer read the whole database: on a large library, gigabytes of disk reads, and devices syncing behind them. The server now computes the numbers at most once a minute and answers from them; the console asks every 30 seconds while its window is visible and says when the counts were taken. `/overview` gains `computed_at`, and `/metrics` a gauge for the same time.

**Mac downloads.** The release now has the console as a signed and notarized `.dmg`, with the server inside it, and the headless Mac servers signed with a Developer ID, so a Mac opens them without a warning.

**The console on TestFlight.** Each release also uploads the console to TestFlight for Mac. That build is sandboxed, and keeps its library in its own container.

## 1.0.2

**The console can copy the whole pairing code.** Its pairing window showed the
full code only as a QR image and copied just the token, so a desktop had
nothing to paste into the app. *Copy code* copies the address, the token and
the certificate fingerprint together; paste it into the app's pairing-code
box.

## 1.0.1

The first 1.0 to go out: 1.0.0 stopped while its console was being packaged,
because the AppImage tool upstream had been rebuilt, and it was never
published — everything listed under 1.0.0 arrives with this release. The
console's AppImage is now also built on a runtime pinned by hash, rather than
whichever one upstream published that day.

## 1.0.0

**Sync is encrypted, and the app must be 0.87.0 or later.** On first start
the server makes its own certificate in its data folder and serves HTTPS with
it; the start-up line, `first-device` and the console show its fingerprint,
which the app pins. An app older than 0.87.0 cannot connect. To move an
existing server, update the app on every device first; if one device must
wait, set `"insecure_http": true` in `summareader-sync.json` to answer plain
HTTP as well until it is updated, then remove it. RUNNING.md walks through it.
After the move, making a new recovery code in the app retires the old one,
whose proof travelled unencrypted.

**Joining with a recovery code cannot be replayed.** The app signs a
single-use nonce instead of sending a proof; a code made before this joins
once the old way and is then replaced.

**Devices are told about each other.** Enrolment, recovery-code joins, a new
recovery code and a wipe are recorded, and the app shows them; enrolment and
joining are limited per account.

**PocketBase's own admin page and API answer only the machine itself.** Its
user sign-up is closed, logins are rate-limited, and no web page can call it
from a browser. Under Docker the admin page is no longer reachable from the
host; see RUNNING.md.

**Device tokens are stored as hashes.** Existing devices keep working; their
tokens are rehashed on the first start.

**The console keeps the metrics and operator tokens apart** and writes the
service file readable only by you. A service file from an older console keeps
one token for both until *Start at login* is turned off and on again.

`devices list` works when the metrics and operator tokens differ. A Windows
binary committed by mistake is gone from the repository.

## 0.8.1

A lookup that failed is no longer reported as a device the server has never
heard of. Two places collapsed *the query could not run* into *no such token*
and *no such account*, and both answered 401 — so a locked database, a
statement timeout or a collection missing after a half-finished migration told
a perfectly good device that it was not paired, and its owner to set it up
again. Those now answer 500, which says what is true: the server failed, and
waiting is the right thing to do.

The refusals themselves are untouched, to the byte. An unknown token still
gets `unknown or revoked device` and an unknown account still gets `unknown
account` — the app matches on the first of those to tell a real refusal from
one invented by a proxy in front of this server, so it must not move. A
rejected request still writes nothing about itself either, or the column
recording when a device was last seen would become a log of who has been
guessing tokens.

## 0.8.0

The server dies with the console that started it. Closing the window already
stopped it, but only through the tidy exit — so a console that was killed,
crashed or lost its session left a server running with nothing supervising it.
That happened on a real machine: a window was gone and its server had been
serving for two days, holding the port, answering, and unreachable from any
console. There are three roads out now — the window's own exit, an interrupt
to the console, and the server noticing for itself through `--supervisor-pid`
— and all of them end in the shutdown that was already there, so none of them
trades an orphan for a database cut off mid-write.

A server installed as a unit is deliberately left alone. Outliving every
window is the entire point of having installed one, and the flag is kept out
of the unit's own command line so that stays true.

And Start says why it will not. Pressing it while something else already
answers on that address used to launch a server that could not bind and exited
a moment later, leaving the window saying *Stopped* with no explanation. It
asks first — the unattended start always did — and the refusal names the
address. A half-answering address no longer hangs the button or the status
poll either: the read that had no deadline has one.

## 0.7.0

The console can keep itself up to date. A server runs on a machine nobody
looks at, so an update that waits to be asked for is an update that never
happens. Switched on — it is off until it is — the console looks once when it
opens and daily after that, downloads what it finds and puts it in place.

Nothing running is interrupted. The new image is written over the old one
while the old one is still running, which is safe and looks as though it
should not be: the console and the server carry on, the page says a new
version is in place, and *Restart now* is there when it suits. **The server
itself is not restarted** — it is answering other devices, and a restart on a
machine nobody is watching drops whatever is in flight.

A check that fails says nothing at all. Nobody asked, so nobody is waiting
for an answer, and a machine with no network is the ordinary case rather than
a fault worth reporting. The button still reports everything.

## 0.6.1

- **Restart now works after downloading an update.** The button drew, and
  pressing it did nothing: the window never handed it anything to do. The
  update itself was always installed correctly — only the last step, using it
  without quitting and reopening the window yourself, was missing.

## 0.6.0

### A device hears about another device in seconds

`/subscribe` holds the request open. A device says where it has got to, and the
answer comes when the log passes that point or when the server has held on long
enough — and those are deliberately the same answer, so nothing here is an
event and nothing is an error. The hint still carries no payload and no count.

It is the other half of something that has worked for a long time: a phone has
pushed a change out five seconds after you mark an article read, and the
desktop then found out on its own timer, up to fifteen minutes later.

**Not PocketBase's realtime API**, which was the obvious answer and does not
fit: it gates subscriptions on `@request.auth` and so needs a PocketBase auth
record per subscriber, where this server authenticates a device token of its
own against its own tables.

The device that wrote is never woken by its own append — it knows, and telling
it would make it sync in response to itself for ever.

`SUMMAREADER_HOLD` sets how long, in seconds; 45 by default, under the sixty a
reverse proxy commonly closes an idle request at. A negative number switches
the wait off entirely, for a deployment that cannot hold a connection open. An
older client that never sends `since` is answered immediately, exactly as
before.

## 0.5.0

### The window can start the server itself

Opening the console and pressing **Start** only ever has one answer on a
machine set up for it. **Configuration → When it starts → Start with this
window** makes opening the window the whole of it.

Off unless it is turned on, and the setting is checked afresh at every launch
rather than trusted: a file written where everything was present and read where
something is missing is how a start nobody watched publishes a library. What
must be present is what the server actually reaches for — a binary, a directory
to keep the library in, an address to listen on. Where a unit owns the server
there is nothing to check, because all three were settled when the unit was
written.

Never a stop, and never a second copy: a server already answering — a unit that
came back at login, or another console left open on the same machine — is left
where it is. Two writers on one database is the thing being avoided.

### Configuration is three pages

It was one column of two and a third screens. **How it is reached** carries the
address and is where Configuration opens; **When it starts** carries the two
switches that answer when the server comes up, which are one subject; **This
program** carries the version and updates, and is offered only to a build that
can replace itself.

## 0.4.0

### The way out is where the way in was

Opening Configuration put **Close** on the left of the title while the button
that opened the page sat on the right, so leaving was not where arriving had
been. It is the same slot now — and there is only one slot, because a header
with two places to put one control is a header where the control ends up in
both.

### The device list speaks from the server's side

Each row read *"N entries sent"*, which is true from the device's point of view
in a window that belongs to the server. It says **received** now. The number is
unchanged and means what it always did: the entries carrying that device's id,
which is what it appended. A device that has never appended anything shows
zero, and a fresh time beside a count that does not move is the honest picture
of a device that syncs and has nothing to say.

### The Restart button has somewhere to go

After downloading a new version the window said it was in place and offered no
way to use it. Two things were dropping the path it had written: the state's own
copy carried the offer and the sentence and silently left the third field out,
and the two-second poll would have wiped it again a moment later. Each was
confirmed by reverting it alone.

### Changing the data directory asks first

It stopped the server, opened whatever was at the new path and restarted,
without a word — and it moves nothing. The library it was serving stays where
it is, and **devices live in that database**, so pointed at an empty directory
the server has no entries and no paired devices, and every device paired with
it becomes a stranger. It now names both paths, says what will happen, and says
that typing the old path back brings all of it back. The first-run question is
exempt: that question is already the question.

### A typed value is kept when you leave the box

Only Enter used to commit. Now leaving the field, changing the page or closing
the window keeps it too — but only when the value parses and differs from the
one stored, and a refused value puts the box back to what is really in effect.
Clearing the port box and clicking away no longer sets 8099, which is what an
empty string used to mean.

## 0.3.9

### A broken macOS or Windows build is found on the pull request

The release cross-compiles five targets from the Linux runner, so a break on
either of the two nobody here can run was found at tag time — when the fix is
most expensive and the release is already waiting on it. CI now builds for
`darwin/arm64` and `windows/amd64` alongside the tests.

It is a compile check and nothing more, which is all the code allows: there is
no cgo and there are no build tags, so the compiler sees everything, and the
one platform-specific branch — the data directory in `main.go` — is already
covered by tests that take the platform as a parameter. Deliberately not a
`windows-latest` job: with no Windows machine to run the binary on, that would
cost minutes to re-prove exactly what this proves for nothing.

## 0.3.8

### The install question asks about installing

The dialog that offers to repoint the menu entry opened with what was wrong
rather than with what was about to happen, and put two paths, a move and a
deletion in front of the buttons. It now asks whether to install the version
in hand, and keeps the rest behind a "What this does" disclosure that starts
closed.

## 0.3.7

### Restart now

Beside the line that says the update is in place. The new version is on disk
and the old one is the process on screen — which is exactly why replacing it
was safe — so nothing changes until it is started again, and that was a
sentence asking you to do it.

## 0.3.6

### An updated image renames itself to the version it holds

A self-update writes the new program into the old path — that is what makes
the swap atomic — so `SummaReaderSync-0.3.5-x86_64.AppImage` went on saying
0.3.5 while holding 0.3.6, and the launcher entry named that file. The file is
renamed afterwards now, and the menu entry follows it. Nothing outside the
name changes, and an entry naming another copy is left alone.

## 0.3.5

### Checking for an update no longer installs one

Finding a newer release now says which version it found and waits: **Download**
or **Cancel**. Replacing the program somebody is running is the one control on
that page that changes this program, and it was happening because they pressed
"check".

The download says how far along it is, as a percentage under the version, and
the line stays afterwards to say the new version starts next time — forty
megabytes over a slow connection is a minute of a window that otherwise looks
as though it has stopped. The file is written beside the old one and swapped
only at the end, so an interrupted download costs a stray file and nothing
else.

## 0.3.4

### Start at login is not offered inside an AppImage

The unit it writes names the server binary *inside the image's mount*: a path
that exists only while the window is open, and a different one at every launch.
So the switch wrote a service that could not start, on the one build where it
looked most like the obvious thing to press.

It is absent there. **This program** says where a service does come from
instead — `scripts/install.sh` from the release, which writes the unit around a
binary that stays put — and the section keeps *Check for updates*.

### Fixed

- The version and **Check for updates** no longer paint past the edge of their
  card in a narrow window; they wrap.

## 0.3.3

### Check for updates was there for two seconds

**This program** — the version and *Check for updates* — appeared at launch and
vanished at the first poll. The window rebuilds its whole state every two
seconds and that rebuild left the field out, so the section drew once and was
gone before anybody could read it. It is carried now, like everything else the
poll does not compute.

### The dialog about the menu entry says what it is about to do

Downloading a new release by hand and running it out of `~/Downloads` is
installing it, and the dialog that noticed treated it as a discrepancy: two
paths and a warning about what could break. It now says what pressing the
button does — moves this copy to `~/Applications` and starts it from the menu
from now on — and the button says **Use this one**.

**And the copy it replaces is deleted**, when there is one: an AppImage in
`~/Applications` that the entry named until now. Left alone it is a second
program a version behind, checking GitHub for itself and startable from a file
manager. Nothing outside `~/Applications` is ever removed, and never the copy
the entry now names. The dialog names the file before it happens.

### Fixed

- Dialogs that ask a question no longer carry a third **Done** button under
  their own two. It belongs to the shell, and was right for the dialogs that
  only show something — a token, a QR code — and wrong beside Leave it and Use
  this one, where it meant "whichever of these is the quiet one".

## 0.3.2

### Configuration no longer asks a question it has already asked

**In the applications menu** is gone from the settings. The console offers the
menu once on a first run, and offers to repoint the entry when it names
somewhere stale — between them there is nothing left for a switch to say, and a
third place for one answer to live is a third place for it to disagree.

**Check for updates** is where it was, and is now the whole of *This program*.

## 0.3.1

### The menu entry survives tidying your downloads

Adding the console to the applications menu wrote the path the AppImage had at
that moment — which is the downloads folder, because that is where a file you
just downloaded is. Empty that folder, as people do, and the icon in the
launcher starts nothing at all.

It moves the image to `~/Applications` first now, which is where AppImages
conventionally live, and the entry names it there. **Moved, not copied**: two
copies of a program that each replace themselves from GitHub are two programs a
month later, and which one runs depends on which icon was clicked. The dialog
says so before it does it.

And if the entry already names somewhere else — the file was moved by hand, or
a second copy is being run — the console says so on launch and offers to point
it here. That is the only moment anything is in a position to notice, because
the program that would have complained is the one that is not there.

## 0.3.0

### An AppImage for Linux, that updates itself

One file: `chmod +x`, run. No repository, no package manager, no root. The
unpacked tarball stays for anyone packaging this themselves.

**It updates itself.** Configuration → This program → *Check for updates* asks
GitHub for the newest release and replaces the running image. Nothing is
checked until it is pressed. Replacing the file a running program started from
is safe — the kernel holds the old inode until the process ends, and the rename
is atomic.

**It offers, once, to join the applications menu**, writing a launcher entry
and icons into `~/.local/share`. Asked rather than done, and a no is remembered
as firmly as a yes. Both controls are absent unless it *is* an AppImage.

The AGPL text now travels inside the image, in `usr/share/doc`. An image is a
single file with no directory beside it, so there was nowhere else for it to be
— and it was not in there at all.

## 0.2.0

### The library goes in the data directory

`~/.local/share/summareader-sync` on Linux. It was `os.UserConfigDir()` —
`~/.config` — for a SQLite database holding an account and every device token,
while `scripts/install.sh` had always used `~/.local/share` and `run.sh` and
both compose files used `./pb_data`. The systemd install, the window and a bare
binary each opened a different database and nothing said so.

**macOS and Windows are unchanged.** There is one sensible place for both there
and it is the one already in use, so on those platforms this is a migration
with nothing to migrate.

`XDG_DATA_HOME` is honoured when absolute and ignored when not: resolving a
relative one against the working directory is two databases waiting to happen.

`serve` now prints which directory it opened and who decided — the config file,
the environment or the default.

### The window asks where, once, and lets you change it

On a first run, and only when nothing else said. The **Data directory** row in
Configuration was a line of text reading "set with --dir at launch"; it is a
field now. Nothing is copied and nothing is deleted when it changes: an empty
directory is a new library no paired device knows about, and moving an existing
one is `mv` and a decision.

A database already in the chosen directory is **kept** unless you say
otherwise. Starting again deletes the account and every device token, which
nothing here can restore, and it says so in those words.

### Configuration is a button

It was a menu holding exactly one item, so reaching the settings meant opening
a menu to choose the only thing in it. A pill now, labelled Configuration, the
way the app spells the same control.

## 0.1.0

The first published build. What is in it, rather than what changed — there is
nothing before this to have changed from.

### The server

- Five frozen operations over an append-only log of ciphertext, plus
  `/append-batch`, which is the same operation up to 500 at a time in one
  transaction. A first sync of a real library was almost entirely round-trip.
- `/instance`, so a client can tell "a different server" from "the same server
  with nothing in it". Those want opposite responses, and until this existed
  they were indistinguishable.
- Per-device tokens, which is what makes revoking one device possible at all.
  Sequence numbers are gap-free because a counter moves in the same transaction
  as the insert.
- Announces itself on the local network over mDNS, so the app can offer an
  address rather than ask for one. `--no-announce` turns it off.
- Optional storage ceilings, off by default, for anyone hosting somebody
  else's growth.
- No cgo anywhere: one machine cross-compiles it for five platforms, and the
  container image carries no libc to match.

### Running it

- A systemd **user** service, installed by `install.sh` with no root involved,
  or a container from the compose file. Both serve the same database, so the
  choice is about how you like to start things.
- A desktop console that starts, stops and watches a server, draws the pairing
  code for a new device, and can install the service itself — for someone who
  has the binaries and not the repository.

### Administration

- A name of its own, `ACME` by default, shown in the dashboard and carried in
  the network announcement. It is display only; identity is the value
  `/instance` answers with, which nobody can edit.
- `devices list`, `devices rename`, `devices revoke`, `devices resume` and
  `devices remove`, over HTTP against the running server, so there is never a
  second writer on the database.
- Two devices cannot be given the same name. An unnamed one is numbered rather
  than refused, because the app sends the same default label every time and
  refusing would fail the second pairing in a dialog with no name field in it.
- `/overview` reports what the server holds without reading any of it.
