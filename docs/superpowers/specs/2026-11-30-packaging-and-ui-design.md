# One package, every way of running it, one set of screens — design

Status: draft, 2026-11-30.

## Intent

The sync server runs in four quite different places, and today each gets a
different amount of help:

| Setup | Runs as | Managed through |
|---|---|---|
| Kubernetes (the owner's) | Helm chart, Linux container | the web page; settings are the Helm values |
| NAS or home server | a service from boot, no screen | the web page, from another computer |
| Desktop, in the background | a service while logged in, or the app minimized | the window, or the web page |
| MacBook, windows closed | keeps running with the window closed | a menu-bar icon, or the web page |

The owner wants one download per system (Linux, macOS, Windows) that can run
the server any of five ways — command line, desktop window, web page, user
service, system service — and the screens built once, not once per surface.

## What exists (origin/main, 3.1.0)

- **Server** (Go + PocketBase): `/pair` page (`pairpage.go`, `pairpage.html`)
  behind the operator token, logging itself out after `SUMMAREADER_PAIR_IDLE_MINUTES`;
  pairing code and a device list with rename/revoke/resume/remove over
  `/operator/*`. Settings: flag > env > file > default (`config.go`),
  `saveConfig` already writes the file.
- **Window** (`console/`, Flutter, ~5,500 lines): starts the server as a child,
  stops it when the window closes, shows status, pairing, devices and settings,
  and on Linux installs a systemd user unit (**Start at login**). It uses
  `dart:io` throughout (`service.dart`, `server.dart`, `config.dart`,
  `console_screen.dart`, …).
- **Downloads** (`release.yml`): headless tarballs for 5 targets; the window as
  an AppImage (Linux), a zip (Windows), a notarized .dmg (macOS).
- `supervise.go`: a child server ends itself within 2 s once its window is gone.

## Goals

- One package per system holding the server and the window.
- Five ways to run it: command line; window; web page; user service; system
  service — on Linux, macOS and Windows.
- On the desktop, closing the window leaves the server running, with a tray /
  menu-bar icon offering **Open** and **Quit**.
- One set of management screens, used by the window and served by the server
  as its web page: status, pairing, devices (by space once spaces exist),
  settings.
- The web page edits the server's settings, except a setting something else
  owns (Helm, a flag, an environment variable), which it shows read-only with
  its owner named.

## Non-goals

- A second web stack. The page is the window's own Flutter code built for the web.
- Remote administration without a password.
- Changing how devices sync or pair.
- App Store / Microsoft Store distribution of the server.

## Anti-goals

- Anyone who can reach the port being able to manage devices.
- A setting edited on the page silently doing nothing because a flag or env
  value overrides it.
- A beginner on a laptop having to choose a "service mode" before anything works.
- Two installed copies (window-started and service) fighting over the address.
  The existing rule stays: one owner at a time.

## Approaches considered

- **A. HTML/JS web page as the only UI; the window becomes a thin shell.**
  Rewrites every existing window screen; embedding a web view is weak on
  Linux. Rejected.
- **B. Keep both and extend each.** Every screen, spaces included, built
  twice forever. Rejected — the thing the owner wants to stop.
- **C. The window's Flutter screens also compile to the web; the server
  serves that build. Chosen 2026-11-30.** Screens are written once, in code
  that already exists. Costs: a few MB on first page load; building the server
  needs Flutter (CI and the Docker image); the window's process- and
  service-handling code must be separated from the screens, since it cannot
  run in a browser.

## Decided

### The screens (one Flutter codebase, two targets)

- Split `console/` into **screens** (pure Flutter + HTTP to the server's API:
  status, pairing, devices, settings) and a **desktop shell** (starting the
  server, tray icon, service install, desktop entry, updates — everything
  using `dart:io`). The screens talk to the server only through its HTTP API,
  as the device list already does.
- The web build is embedded in the server binary (Go `embed`) and served at
  `/`. It replaces `pairpage.html`; `/pair` redirects to it. The page is the
  same screens without the desktop-only controls (start/stop, Start at login,
  install service, updates).
- The window shows the same screens natively, plus its desktop-only controls.

### Access

- The page always asks for the operator token, wherever it is opened from, and
  keeps today's idle logout. *(My call: this replaces "no password on the
  machine itself" from the conversation. On a NAS any local process could
  otherwise manage devices; the window never asks, because it already holds
  the token it gave the server.)*
- A server with no operator token set serves no management page at all, as
  `/pair` does today.
- **The password is persistent and visible to the owner.** Today the window
  makes a new random operator token each launch unless one is stored. From
  now on it is made once, kept in the config file (written private, as
  today), and the window shows it under **Web page password** with **Copy**
  and **Change**. *(My call: without it nobody on a desktop install could
  ever log in to the page.)*
- **A system service** is managed by the window like a remote server: the
  window asks for the web page password once and keeps it in the user's
  keychain. Installing the system service shows the password it was given.
  *(My call: the window cannot read a root-owned config file.)*

### Settings on the page

- New `GET /operator/config` returns every setting with its value and its
  **source**: `default`, `file`, `env` or `flag`. New `PUT /operator/config`
  writes through `saveConfig` the settings whose source is `default` or `file`,
  and refuses the others.
- The page shows a setting from `env` or `flag` read-only, with its owner
  ("set by the environment — on Kubernetes, the Helm chart"). Under the chart
  every setting is env-sourced, so the page is read-only there with no special
  case.
- **The window and its services stop passing settings as flags or
  environment variables.** They pass only the config file's path; the file
  owns the address, the data folder and the tokens. So on a desktop install
  every setting is file-sourced and editable, and only Kubernetes (env) and a
  hand-written command line (flags) make settings read-only. While the server
  is stopped, the window edits the file directly; while it runs, both the
  window and the page save through `PUT /operator/config`. *(My call: the
  window today writes the address to both the file and the unit, which under
  the source rule would make it read-only everywhere.)*
- **The page changes only the safe settings** (decided 2026-11-30): the
  listening address and port, the public URL, quotas, and the idle logout.
  The passwords (operator and metrics tokens), the data folder, the TLS
  certificate and key, and turning TLS off are shown read-only on the page
  with "change this on the machine itself": in the window, the config file
  or the command line. `PUT /operator/config` refuses them whatever their
  source.
- A setting that needs a restart says so. *(Builder's call: whether the server
  restarts itself when a service manager or the window will bring it back, or
  only says "restart needed".)*

### Running in the background (desktop)

- Closing the window no longer stops the server it started; a tray / menu-bar
  icon stays with **Open** and **Quit**. **Quit** stops a server the window
  owns, and never one a service owns (today's rule).
- **No tray available** (stock GNOME without an extension): closing the
  window stops a server it owns, as today, and the window suggests **Start
  at login** for keeping it running. *(My call: a server running with nothing
  on screen is what `supervise.go` was written to prevent.)*
- `supervise.go` keeps ending a child whose window process is gone; the tray
  keeps that process alive while the window is closed.

### Services

| | User service (logged in) | System service (from boot) |
|---|---|---|
| Linux | systemd user unit — exists | systemd system unit |
| macOS | launchd agent (`~/Library/LaunchAgents`) | launchd daemon (`/Library/LaunchDaemons`) |
| Windows | a task at logon | a Windows service |

- The **user service** is the default the window offers (**Start at login**,
  now on all three systems). It needs no administrator rights and keeps data
  where it is today.
- The **system service** is offered as an advanced choice, asks for
  administrator rights, runs as a dedicated or system account, and keeps its
  data in the system location (`/var/lib/summareader-sync`,
  `/Library/Application Support/…`, `%ProgramData%\…`). Moving existing data
  there is offered, not automatic.
- The same install/uninstall is available from the command line
  (`summareader-sync service install --user|--system`, `… uninstall`), so a
  NAS needs no window.

### Packages

- Linux: the AppImage (window + server) stays the download; the headless
  tarball stays for servers.
- macOS: the .dmg's app bundle carries the server binary; headless tarballs stay.
- Windows: an installer (not the zip) carrying window and server, able to
  register a service. **Unsigned**: there is no Windows code-signing
  certificate (decided 2026-11-30), so SmartScreen and antivirus warnings are
  expected; the download page and RUNNING.md say what the reader will see and
  that it is expected. *(Builder's call: which installer technology, given a
  Windows service needs an ordinary installer rather than MSIX.)*
- The Docker image and the Helm chart serve the same web page; the image build
  gains a Flutter web stage.

## Order of work

1. **Split the console** into screens and desktop shell; no visible change.
2. **The server serves the web build** at `/`, replacing `/pair`'s page;
   operator login as today.
3. **Settings on the page** (`/operator/config` with sources).
4. **Tray icon and close-to-background** on all three systems.
5. **User service on macOS and Windows.**
6. **System service** on all three, from the window and the command line.
7. **Windows installer** and package changes.

Each step ships on its own. Spaces' device grouping lands in the screens once
sync spaces step 2 is merged.

## Left to the builder

- Restart behaviour after a setting that needs one.
- The Windows installer technology.
- The tray package for Flutter desktop, and the macOS "keep running with no
  windows" mechanics.
- How the web build is versioned with the server (it ships inside it).
