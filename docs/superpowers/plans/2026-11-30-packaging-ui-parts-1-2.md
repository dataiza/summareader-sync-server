# Screens and web page (packaging parts 1–2) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Split the console into dart:io-free screens and a desktop shell, then have the server embed the screens' Flutter web build and serve it at `/` instead of `pairpage.html`.

**Architecture:** One Flutter project, two entrypoints. `console/lib/screens/` holds everything that also runs in a browser (the view, the dialogs, an HTTP client over `package:http`); `console/lib/src/` stays the desktop shell (processes, systemd, files, updates). `lib/main.dart` builds the window as today; `lib/main_web.dart` is built with `flutter build web -t lib/main_web.dart` and copied into `webui/`, which the Go binary embeds. A committed `webui/placeholder.html` keeps `go build` and `go test` working with no Flutter toolchain.

**Tech Stack:** Flutter 3.47.0 (desktop + web, `package:http`, `package:web`), Go 1.26 + PocketBase v0.39.10 (`embed`, `http.ServeFileFS`), GitHub Actions, Docker.

**Spec:** `docs/superpowers/specs/2026-11-30-packaging-and-ui-design.md` — "Order of work" steps 1 and 2 only.

## Global Constraints

- Scope is steps 1–2. Not here: settings on the page (`/operator/config`, step 3), tray (4), services (5, 6), Windows installer (7), the persistent "Web page password" and "pass only the config file's path" changes (they ship with 3–6).
- Step 1 makes **no visible change to the window**: the golden `test/screenshot_test.dart` must pass unchanged (`flutter test --tags golden`), and every existing console test passes with only its imports edited.
- Nothing under `console/lib/screens/` imports `dart:io`, `dart:ffi`, `dart:isolate`, or anything in `console/lib/src/`. Only `lib/main_web.dart` imports `package:web`.
- The page is served only when an operator token is set **and** the request came over TLS, exactly as `handlePairPage` decides today (`pairpage.go:50-60`). No token → `/`, `/pair` and every bundle path answer 404.
- Idle logout as today: the server's `idle_minutes` from `GET /operator/pairing` (default 60, `SUMMAREADER_PAIR_IDLE_MINUTES` / `pair_idle_minutes`); the password is kept in that browser's `localStorage` under the key `summareader-operator` as `{password, idleMs, last}`; expired when `!(now - last < idleMs)`; checked every 30 s; a click or key press is activity, a refresh is not; any 401 logs out.
- Desktop-only controls absent on the web: Start/Stop, Open dashboard, Configuration (bind, port, name, data folder, Start at login, run as, updates), and the "no server binary" line.
- The page loads nothing from anywhere but the server: build with `--no-web-resources-cdn`; no service worker.
- Never run `dart format` on a directory. Format only files you edited, and only if they were format-clean before you touched them (`dart format --output=none --set-exit-if-changed <file>` first). `gofmt -l .` must stay empty.
- Never name any other app anywhere (code, comments, docs, commit messages).
- Comments explain why, in full dry sentences.
- Every user-visible change gets a line under `## Unreleased` in `CHANGELOG.md`; RUNNING.md and README.md are updated where behaviour changes.
- Tests: Go `go test ./...`; console `cd console && flutter test` (plus `flutter analyze`).
- No time estimates anywhere.
- Every commit message ends with:
  ```
  Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>
  Claude-Session: https://claude.ai/code/session_016tjmphXBkVjxsP2EgoSsXG
  ```

## Rulings on spec gaps (read before Task 3)

1. **Delete synced data.** `/pair` has a wipe (`POST/GET /operator/wipe`); the window has none and the spec's screen list omits it. Replacing the page must not drop it: it becomes a web-only section of the screens (`WipeSection`, Task 4). The window does not gain it here.
2. **Counts on the page.** `/overview` answers the metrics token, which the page does not have. Rather than widen `/overview`'s credential, `GET /operator/devices` returns the whole overview object (a superset of today's `{"devices": …}`) (Task 5).
3. **Device name on pairing.** `/pair` had a name field; the window names a new device "A new device" and renaming happens in the list. The page does what the window does.
4. **Versioning of the web build.** None of its own: it is built from the same commit and embedded, and every web response is `no-store`, so an upgraded server never shows a stale page.
5. **CSP.** Today's policy forbids external scripts and wasm, which Flutter needs. The page gets its own policy (Task 5) that still names no host but `'self'`.

## Review Focus

1. **The password stops working mid-session** (token rotated in Helm, server restarted) → the page logs out at the next request instead of leaving every button failing. Test: Task 4 `a 401 on any later request logs out`.
2. **The server is briefly unreachable** (pod restart) → the page keeps the last device list and says "The server did not answer.", it does not log out. Test: Task 4 `an unreachable server keeps the list and does not log out`.
3. **A tab left open with the 5 s refresh running** → it still logs out after the idle limit; refreshes do not count as activity. Test: Task 4 `refreshing is not activity`.
4. **Opened on a phone** (the common way to reach a NAS) → no overflow at 360 px wide. Test: Task 3 `the page fits a phone`.
5. **Reloaded while a wipe runs** → the page picks the progress up again instead of offering a second wipe. Test: Task 4 `a wipe already running is followed on entry`.

---

## Part 1 — screens and desktop shell

### Task 1: One HTTP client the window and the page share

**Files:**
- Create: `console/lib/screens/api.dart`
- Modify: `console/lib/src/server.dart:11-62` (move `PairedDevice`, `FirstDevice` out), `:205-213` (`_connect`), `:233` (`healthy`), `:288-417` (`overview`, `metrics`, `_text`, `rename`, `revoke`, `resume`, `remove`, `enrol`, `_postJson`, `_post`, `_get`)
- Modify: `console/pubspec.yaml` (comment on `http:` — it is now the client for the server too, through `IOClient` on the desktop so pinning stays)
- Test: `console/test/api_test.dart`; existing `console/test/certificate_test.dart:62-116` and `against_a_real_server_test.dart` must pass unchanged apart from imports.

**Interfaces:**
- Produces (in `screens/api.dart`):
  - `class PairedDevice` and `class FirstDevice`, moved verbatim.
  - `class ServerApi { ServerApi(http.Client client, Uri base, String token, {VoidCallback? onUnauthorized}); }`
  - `Future<(int status, Map<String, dynamic>? body)> send(String method, String path, [Map<String, String>? body])` — status 0 when unreachable/timed out; body null when not JSON. 4 s timeout for GET, 5 s for POST, covering headers and body. Calls `onUnauthorized` on 401.
  - `Future<String?> text(String path)` — body of a 200, else null (for `/metrics`, `/instance`).
  - `Future<Map<String, dynamic>?> getJson(String path)` — decoded 200 body, else null.
  - `Future<String?> rename(String device, String label)`, `revoke(String device)`, `resume(String device)`, `remove(String device)` — null on 200, else the server's `error` string, else `'the server refused that (<status>)'`, and `'could not reach the server'` on status 0 (today's sentences, `server.dart:383-411`).
  - `Future<FirstDevice?> enrol(String label)` — `POST /operator/enroll`.
- `SyncServer` keeps every public method name and return type; each now does `ServerApi(IOClient(pinnedClient(fingerprint)), Uri.parse('<scheme>://$addr'), <token>)`, calls it, and closes the client. Metrics token for `/overview`, `/metrics`, `/instance`; operator token for `/operator/*`.

- [ ] **Step 1: Write the failing tests** in `test/api_test.dart`, using `MockClient`:
  - `a refusal comes back in the server's own words` — 409 `{"error":"name taken"}` → `rename('d','x') == 'name taken'`.
  - `a refusal without words names the status` — 500 `text/plain` → `'the server refused that (500)'`.
  - `an unreachable server is status 0` — client throws `http.ClientException` → `send(...)` returns `(0, null)`, `revoke('d') == 'could not reach the server'`.
  - `the token goes in the header` — request `Authorization == 'Bearer t'`, `Content-Type` JSON on POST, body `{"device":"d","label":"x"}`.
  - `a 401 calls onUnauthorized once` — counter == 1.
  - `a server that stops talking is given up on` — MockClient that never completes; `getJson('/overview')` completes null within `fakeAsync` after 4 s.
- [ ] **Step 2:** `cd console && flutter test test/api_test.dart` → FAIL (no `screens/api.dart`).
- [ ] **Step 3:** Implement `ServerApi` in `screens/api.dart`; move the two models; rewrite `SyncServer`'s request methods over it and delete `_connect`, `_text`, `_postJson`, `_post`, `_get`. Update imports in `lib/src/*` and tests that used `PairedDevice`/`FirstDevice` from `server.dart`.
- [ ] **Step 4:** `flutter test` (whole console suite) → PASS; in particular `the console talks to its server` still sees `requests == 0` for the wrong certificate. Run `against_a_real_server_test.dart` with `SUMMAREADER_SYNC_BIN` set (see `console/README.md`) → PASS. `flutter analyze` → no issues.
- [ ] **Step 5: Commit** `console: one HTTP client for the server, over package:http` (trailers per Global Constraints).

### Task 2: Move the screens out of the shell

**Files:**
- Create (moved with `git mv`, then trimmed): `console/lib/screens/format.dart` (from `src/format.dart`, plus `displayFingerprint` from `src/server.dart:89-98`), `screens/pairing.dart`, `screens/version.dart`, `screens/console_view.dart`, `screens/pairing_dialogs.dart`.
- Create: `console/lib/screens/addresses.dart` — `LanAddr`, `splitBind`, `bindHosts`, `pairingHosts`, `reachableUrl` from `src/addresses.dart:1-32, 95-155`, with `InternetAddress` replaced by a pure helper.
- Rename: `console/lib/src/addresses.dart` → `console/lib/src/lan.dart`, keeping only `privateV4` and `lanAddrs` (`:34-99`).
- Create: `console/lib/screens/device_dialogs.dart` — the Rename / Stop / Remove dialogs lifted from `src/console_screen.dart:923-1064`.
- Modify: `console/lib/screens/console_view.dart` — gains `typedef Release` (from `src/updates.dart:57`) and `class Poll` + `pollEvery` (from `src/console_screen.dart:1136-1188`).
- Modify: `console/lib/src/console_screen.dart`, `updates.dart`, `second_launch.dart`, `desktop_entry.dart`, `first_run.dart`, `server.dart`, `service.dart`, `lib/main.dart` — imports, and the four device handlers now call `device_dialogs.dart`.
- Modify: `console/README.md` — one paragraph: what lives in `lib/screens/` and `lib/src/`, and the rule below.
- Test: create `console/test/screens_are_web_safe_test.dart`; update imports in every file under `console/test/`.

**Interfaces:**
- Consumes: Task 1's `ServerApi`, `PairedDevice`, `FirstDevice`.
- Produces:
  - `bool isLoopbackHost(String host)` and `bool isUnspecifiedHost(String host)` in `screens/addresses.dart` — via `Uri.parseIPv4Address` / `Uri.parseIPv6Address`; loopback is `127.0.0.0/8` and `::1`, unspecified is `0.0.0.0` and `::`; a hostname is neither.
  - `Future<void> askRename(BuildContext context, PairedDevice device, {required Future<String?> Function(String label) rename, required Future<void> Function() done})`
  - `Future<void> askRevoke(BuildContext context, PairedDevice device, {required Future<String?> Function() revoke, required Future<void> Function() done})`
  - `Future<void> askRemove(BuildContext context, PairedDevice device, {required Future<String?> Function() remove, required Future<void> Function() done})`
  - `Release`, `Poll`, `pollEvery`, `displayFingerprint` at their new homes; no re-export shims left behind.

- [ ] **Step 1: Write the failing guard test** `screens are web-safe`: for every `*.dart` under `lib/screens/`, no line matches `^import 'dart:(io|ffi|isolate)'`, `^import '\.\./src/` or `package:summareader_sync_console/src/`; and the directory is not empty.
- [ ] **Step 2: Add to the existing test** `the code address is never loopback` (`console_test.dart:309`): `reachableUrl('127.5.0.1:8099', lan)` and `reachableUrl('[::1]:8099', lan)` both use `lan.first.ip`; `pairingHosts('localhost:8099', lan).first.ip == 'localhost'` (a hostname is kept, as `InternetAddress.tryParse` did).
- [ ] **Step 3:** `flutter test test/screens_are_web_safe_test.dart` → FAIL (no `lib/screens/` files of the moved kind yet / they still import `dart:io`).
- [ ] **Step 4:** Do the moves. In `pairing_dialogs.dart:184` use `isLoopbackHost(chosen.ip)`. The dialogs move with their copy unchanged; `console_screen.dart` passes `_server.rename`/`revoke`/`remove` and `_refresh`.
- [ ] **Step 5:** `flutter test` → PASS; `flutter test --tags golden` → PASS with the committed `docs/desktop-window.png` (no visible change); `flutter analyze` → no issues.
- [ ] **Step 6: Commit** `console: screens in lib/screens, the desktop shell stays in lib/src`.

---

## Part 2 — the server serves the screens

### Task 3: The view without the desktop, and the server's own code

**Files:**
- Modify: `console/lib/screens/console_view.dart` — `ConsoleState` (was `src/console_view.dart:21-210`), `ConsoleView` params, `_mainPage` (`:331-349`), `_status` (`:663-758`).
- Modify: `console/lib/screens/pairing_dialogs.dart` — `_TokenBody` (`:135-338`), new `showServerCode`.
- Test: `console/test/web_view_test.dart`.

**Interfaces:**
- Produces:
  - `ConsoleState({…, bool desktop = true})`. With `desktop == false`: `statusLine` is `'Running on https://$addr'` (or `http` without a fingerprint) and never `'No server binary found'`; `_status` draws no Start/Stop, no Open dashboard, no missing-binary line. `_copy` carries `desktop`.
  - `ConsoleView({…, VoidCallback? onLogout, Widget? footer})`. `desktop == false` → the top bar's trailing pill is `PillButton(label: 'Log out', icon: Icons.logout, …onTap: onLogout)` instead of Configuration; `footer` is drawn after Devices on the main page.
  - `Future<void> showServerCode(BuildContext context, {required String server, required String token, String? fingerprint, required bool first})` — the same `_TokenBody`, given `server` so it skips the host chooser and puts `server` in the code; title and `keyless` as the window chooses them (`first` → `'Paste this into SummaReader'`, else `'For a device that already has this library'`, `keyless: !first`). The `Account …` eyebrow is drawn only when `accountId` is non-empty.

- [ ] **Step 1: Write the failing tests** in `web_view_test.dart`:
  - `the web page draws no desktop control` — `ConsoleView(state: ConsoleState(dir: '', addr: 'sync.example:8099', running: true, desktop: false, fingerprint: 'ab'*32), onLogout: …)`: `find.text('Start')`, `'Stop'`, `'Open dashboard'`, `'Configuration'` and `find.textContaining('No summareader-sync')` each `findsNothing`; `find.text('Log out')` `findsOneWidget`; `find.text('Running on https://sync.example:8099')` `findsOneWidget`.
  - `Log out calls back` — tap → callback count 1.
  - `the footer is drawn after the devices` — `footer: Text('X')` → found, and its dy > the `Devices` heading's dy.
  - `the page fits a phone` — `tester.view.physicalSize = Size(360, 800)`, `devicePixelRatio = 1`, three devices with 60-character labels; pump; `tester.takeException()` is null.
  - `the server's code is drawn as the server sent it` — `showServerCode(server: 'https://sync.example', token: 't', fingerprint: 'ab'*32, first: false)`: `QrImageView.data == pairingPayload('https://sync.example', 't', fingerprint: 'ab'*32)`; no `Which address the code names:`; `textContaining('does not carry the key')` found.
- [ ] **Step 2:** `flutter test test/web_view_test.dart` → FAIL.
- [ ] **Step 3:** Implement as in Interfaces.
- [ ] **Step 4:** `flutter test` → PASS; `flutter test --tags golden` → PASS (the window is still unchanged).
- [ ] **Step 5: Commit** `console: the screens can be drawn without the desktop`.

### Task 4: The web entrypoint

**Files:**
- Create: `console/lib/screens/session.dart`, `console/lib/screens/web_console.dart`, `console/lib/screens/wipe_section.dart`, `console/lib/main_web.dart`.
- Create: `console/web/` — `cd console && flutter create --platforms=web --project-name summareader_sync_console .`, then keep only `web/index.html` (title `SummaReader Sync Server`, description, no external links), `web/favicon.png`, `web/icons/`, `web/manifest.json`; revert anything else the command touched outside `web/` except `.metadata`.
- Modify: `console/pubspec.yaml` — `web: ^1.1.0` as a direct dependency (already in the lock as transitive), with a why-comment.
- Test: `console/test/web_console_test.dart`, `console/test/session_test.dart`.

**Interfaces:**
- Consumes: `ServerApi` (Task 1), `ConsoleView`/`ConsoleState(desktop: false)`/`showServerCode`/`askRename`/`askRevoke`/`askRemove`/`Poll` (Tasks 2–3).
- Produces:
  - `class Session { Session(String password, Duration idle, DateTime last); static Session? decode(String? stored); String encode(); bool expired(DateTime now); Session touched(DateTime now); }` — JSON `{"password":…,"idleMs":…,"last":<epoch ms>}`, same keys as `pairpage.html:110`; `decode` returns null on anything malformed.
  - `class WebConsole extends StatefulWidget { WebConsole({required http.Client client, required Uri base, required String? Function() load, required void Function(String? value) save, DateTime Function() now = DateTime.now}); }`
    - No valid session → login card: password field (obscured, autofill `password`), **Continue**, error line. `GET /operator/pairing`: 401 → `'Wrong password.'` and `save(null)`; status 0 → `'The server did not answer.'`; other non-200 → `'The server said <status>.'`; 200 → save session with `idle_minutes` (default 60), open the page.
    - Page: `ConsoleView(state: ConsoleState(dir: '', addr: base.authority, desktop: false, running: true, fingerprint: …, devices: paired.length, entries, bytes, statsAt: computed_at, paired), onPair, onRename/onRevoke/onResume/onRemove, onLogout, footer: WipeSection(api))`, data from `GET /operator/devices` (the overview object, Task 5).
    - `Poll(every: Duration(seconds: 5))` refresh, following `AppLifecycleState` as the window does; 30 s idle check; a `Listener(onPointerDown)` and a `Focus(onKeyEvent)` around the page save `session.touched(now())`.
    - `onPair` → `POST /operator/pairing {"label":"A new device"}`; 200 → `showServerCode(server, token: payload's device_token, fingerprint, first)`; otherwise the `error` string in `ConsoleState.error`.
    - `ServerApi.onUnauthorized` → `save(null)` and back to the login card.
  - `class WipeSection extends StatefulWidget { WipeSection({required ServerApi api, required Future<void> Function() done}); }` — copy and flow from `pairpage.html:79-85, 230-300`: **Delete synced data…** asks for the word `delete` in a dialog; `POST /operator/wipe {"confirm":"delete"}`; 202 or 409-with-`running` → follow `GET /operator/wipe` every 500 ms with a `LinearProgressIndicator` (indeterminate while `compacting`) and the same sentences; on entry, a `running` answer starts following at once.
  - `lib/main_web.dart`: `runApp(MaterialApp(… theme as main.dart …, home: Scaffold(body: WebConsole(client: http.Client(), base: Uri.base.replace(path: '/', query: '', fragment: ''), load/save over window.localStorage['summareader-operator'] in try/catch))))`.

- [ ] **Step 1: Write the failing tests.** `session_test.dart`:
  - `a session round-trips` — `Session.decode(s.encode())` equal fields.
  - `expired at the limit, not before` — idle 60 min, last T: `expired(T+59:59) == false`, `expired(T+60:00) == true`.
  - `rubbish is no session` — `decode('{')`, `decode('{"password":""}')`, `decode(null)` are null.
  `web_console_test.dart` (MockClient answering by path and bearer `good`):
  - `the wrong password is refused and forgotten` — type `bad`, Continue → `'Wrong password.'`; last `save` arg null.
  - `the right one opens the page` — `Devices` heading and two device rows found; saved session decodes with `idle == 60 min`.
  - `a kept password within the idle limit opens without asking` / `an expired one asks again` — `load` returns an encoded session 10 min / 61 min old.
  - `a 401 on any later request logs out` — after login, `/operator/devices` turns 401; `pump(5 s)` → password field found, `save(null)`.
  - `an unreachable server keeps the list and does not log out` — `/operator/devices` throws; `pump(5 s)` → rows still found, `'The server did not answer.'` found, no `save(null)`.
  - `refreshing is not activity` — after login at T, advance `now` and pump three 5 s polls; the last saved session's `last == T`.
  - `idle logout happens with the tab open` — `now` advanced past the limit, `pump(30 s)` → login card.
  - `pairing draws the server's code` — tap `Create first device` → `QrImageView.data` equals the mock's `payload`.
  - `two libraries: the refusal is shown` — POST 409 `{"error":"more than one library here — use the console"}` → that text found.
  - `a wipe asks for the word, then follows the progress` — typing `nope` sends nothing (`textContaining('the word was not')`); typing `delete` POSTs `{"confirm":"delete"}`, then shows `Deleted 2 of 4 entries, 0 of 1 picture.` and finally `Deleted 4 entries and 1 picture.`
  - `a wipe already running is followed on entry` — first `GET /operator/wipe` is `running: true` → progress indicator found without any tap.
- [ ] **Step 2:** `flutter test test/session_test.dart test/web_console_test.dart` → FAIL.
- [ ] **Step 3:** Implement as in Interfaces; scaffold `console/web/`.
- [ ] **Step 4:** `flutter test` and `flutter analyze` → PASS. Then `flutter build web --release -t lib/main_web.dart --no-web-resources-cdn` → succeeds; `grep -rl "gstatic\|googleapis" build/web` prints nothing; if `build/web/flutter_service_worker.js` exists, note it for Task 6 to delete.
- [ ] **Step 5: Commit** `console: a web entrypoint with the operator login`.

### Task 5: The server embeds and serves the page

**Files:**
- Create: `webpage.go`, `webpage_test.go`, `webui/placeholder.html`, `webui/.gitignore` (`*`, `!.gitignore`, `!placeholder.html`).
- Delete: `pairpage.html`; in `pairpage.go` remove `pairPage` and `handlePairPage` (`:26-27, 50-60`) and fix the top comment (`:17-24`) to point at `webpage.go`.
- Modify: `pairpage.go:231-246` `handleOperatorDevices` returns `out` (the whole overview) — update its comment.
- Modify: `main.go:443-449` — `/pair` → `handlePairRedirect`; `/{$}` and the bundle's routes → `registerWebRoutes(e)`.
- Modify: `pairpage_test.go:76-107` — remove `TestPairPageIsOffWithoutAToken`, `TestPairPageIsServedWithAToken`, `TestPairPageRefreshesTheDevices` (their successors are below); `:112` drop `handlePairPage` from the plain-HTTP list.
- Modify: `.dockerignore` — replace `!pairpage.html` with `!webui` (the Dockerfile stage comes in Task 6).
- Modify: `CHANGELOG.md` `## Unreleased`; `RUNNING.md:312-378` (section becomes "The web page"), `:501`, `:535`, `:561`, `:570`; `README.md:242`; `helm/summareader-sync/values.yaml:18,31` comments.

**Interfaces:**
- Produces (in `webpage.go`):
  - `//go:embed webui` into `webEmbed embed.FS`; `var webFS fs.FS` (= `fs.Sub(webEmbed, "webui")`, swappable in tests).
  - `const webCSP = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; connect-src 'self'; worker-src 'self' blob:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"` — tighten in the browser check if Flutter runs with less; never add a host.
  - `func webIndex(fsys fs.FS) string` — `"index.html"` when present, else `"placeholder.html"`.
  - `func webRoutes(fsys fs.FS) ([]string, error)` — for each top-level entry: a file → `"/<name>"`, a directory → `"/<name>/{path...}"`; `placeholder.html` is skipped; an error naming the entry when a name is in `reservedTopLevel` (`append append-batch from blob subscribe wipe enroll accounts recovery join events devices revoke rename operator pair instance metrics overview api _`).
  - `func registerWebRoutes(e *core.ServeEvent) error` — `GET /{$}` and each of `webRoutes(webFS)` → `handleWebPage`.
  - `func handleWebPage(e *core.RequestEvent) error` — 404 unless `operatorToken() != "" && !plainHTTP(e)`; `noStore(e)`; `Content-Security-Policy: webCSP`; `http.ServeFileFS` with `webIndex(webFS)` for `/`, else the path less its leading slash; 404 for a name not in the FS.
  - `func handlePairRedirect(e *core.RequestEvent) error` — same gate (404 otherwise), then `e.Redirect(http.StatusFound, "/")`.
  - `webui/placeholder.html` says, in a plain page with no script: this server was built without its web page; devices can still be paired and managed with `summareader-sync devices` or the desktop console; to build the page, run `scripts/build-web.sh` before `go build`.

- [ ] **Step 1: Write the failing tests** in `webpage_test.go` (a `callWeb(t, app, path string, tls bool)` helper beside `callPairing`):
  - `TestWebPageIsOffWithoutAToken` — token `""`: `/`, `/pair`, `/main.dart.js` all 404.
  - `TestWebPageIsOffOverPlainHTTP` — token set, no TLS: `/` and `/pair` 404.
  - `TestWebPageIsServedWithAToken` — 200, body contains `<html`, `Cache-Control == "no-store"`, `Content-Security-Policy == webCSP`, and `webCSP` contains `frame-ancestors 'none'`, `connect-src 'self'`, and no `http` substring.
  - `TestPairRedirectsToTheRoot` — 302, `Location == "/"`.
  - `TestThePlaceholderStandsInForAMissingBuild` — `webFS = fstest.MapFS{"placeholder.html": …}` → `/` serves it; add `"index.html"` → `/` serves that; `"/main.dart.js"` absent → 404.
  - `TestWebRoutesFollowTheBundle` — MapFS `{index.html, main.dart.js, assets/a, placeholder.html}` → exactly `["/assets/{path...}", "/index.html", "/main.dart.js"]` (sorted); MapFS with `operator/x` → error mentioning `operator`.
  - `TestTheEmbeddedBundleClaimsNoAPIRoute` — `webRoutes(webFS)` on the real embed returns no error (placeholder-only here; the real bundle in CI, Task 6).
  - `TestOperatorDevicesCarriesTheCounts` — body decodes with keys `devices`, `entries`, `accounts`, `bytes`, `computed_at`.
- [ ] **Step 2:** `go test ./... -run 'Web|Pair|OperatorDevices'` → FAIL.
- [ ] **Step 3:** Implement; delete `pairpage.html`; wire routes in `registerRoutes` (log and fail start on a `registerWebRoutes` error, as other startup errors do in `main.go`).
- [ ] **Step 4:** `go vet ./... && test -z "$(gofmt -l .)" && go test ./...` → PASS. Then the browser check: `scripts/build-web.sh` is not there yet, so `cd console && flutter build web --release -t lib/main_web.dart --no-web-resources-cdn && cp -R build/web/. ../webui/`, `go run . serve --dir=$(mktemp -d)` with `SUMMAREADER_OPERATOR_TOKEN=x`, open `https://127.0.0.1:8099/pair`: lands on `/`, login works, the developer console shows no CSP violation and no request to another host, idle logout and Log out work; then `git status` shows `webui/` clean apart from ignored files.
- [ ] **Step 5:** Docs. CHANGELOG `## Unreleased`: one entry — the server's page at `/` is now the console's own screens (status, pairing, devices, delete synced data) built for the browser; `/pair` redirects there; same password and idle logout; a new device is named "A new device" and renamed in the list; `GET /operator/devices` now also carries the overview's counts. RUNNING.md: rewrite the section as "The web page" with the same facts as today plus the above; keep the two `curl` examples. README/Helm comments: `/pair` → "the web page".
- [ ] **Step 6: Commit** `server: serve the console's screens at /, replacing the pairing page`.

### Task 6: Every build makes the page before the server

**Files:**
- Create: `scripts/build-web.sh`.
- Modify: `Dockerfile` (new first stage), `.dockerignore`, `docker-compose.yml` (header comment), `scripts/package-release.sh:41-45` (`build_server`), `scripts/build.sh:23-44`, `.github/workflows/ci.yml:49-81`, `.github/workflows/release.yml:128-151` (`headless`), `BUILD.md` (`## The server — by hand`, `## No Go toolchain at all`, `## Tests`).

**Interfaces:**
- Produces: `scripts/build-web.sh` — `cd console && flutter pub get && flutter build web --release -t lib/main_web.dart --no-web-resources-cdn`; remove `build/web/flutter_service_worker.js` if present; empty `webui/` except `placeholder.html` and `.gitignore`; `cp -R console/build/web/. webui/`. Exits non-zero with a sentence when `flutter` is missing.

- [ ] **Step 1:** Write `scripts/build-web.sh`; run it; `go build -o /tmp/s . && ls webui/index.html` → present; `go test -run TestTheEmbeddedBundleClaimsNoAPIRoute ./...` → PASS against the real bundle.
- [ ] **Step 2:** `package-release.sh`: `build_server` runs `scripts/build-web.sh` once per invocation when `webui/index.html` is absent, so every caller (headless, console, macos, macos-store) gets the page. `build.sh --headless`: the same when `flutter` exists, otherwise print that the binaries carry the placeholder page and continue.
- [ ] **Step 3:** `Dockerfile`: `FROM --platform=$BUILDPLATFORM ghcr.io/cirruslabs/flutter:3.47.0 AS web` copying `console/{pubspec.yaml,pubspec.lock,analysis_options.yaml,lib,web,assets,packages}`, `scripts/build-web.sh`, `webui/`, running the script; the Go stage does `COPY --from=web /src/webui ./webui` after `COPY . .`. `.dockerignore` re-includes exactly those console paths and `scripts/build-web.sh`. Comment in `docker-compose.yml` that `build: .` now needs no Flutter on the host because the image builds the page.
- [ ] **Step 4:** `docker build -t sync-web-check .` → succeeds; `docker run --rm -e SUMMAREADER_OPERATOR_TOKEN=x -p 127.0.0.1:18099:8099 sync-web-check` then `curl -sk https://127.0.0.1:18099/ | grep -q flutter_bootstrap` → match.
- [ ] **Step 5:** `ci.yml` console job: after Test, `scripts/build-web.sh`, then `actions/setup-go` (same pin and `cache: false` as the test job) and `go test -run 'TestTheEmbeddedBundleClaimsNoAPIRoute|TestWebPage' ./...`. The Go `test` job stays Flutter-free (placeholder). `release.yml` `headless`: add the same `subosito/flutter-action` step (same pin, `flutter-version: '3.47.0'`, `channel: stable`) before **Build and package**; the console and macos jobs already have Flutter.
- [ ] **Step 6:** `BUILD.md`: the page is built by `scripts/build-web.sh` into `webui/` and embedded; without it `go build`/`go test` still work and the server shows the placeholder at `/`; `flutter test` covers the screens, `go test` the serving.
- [ ] **Step 7:** `bash -n scripts/*.sh`; `actionlint` if installed. Commit `build: make the web page before every server build`.
