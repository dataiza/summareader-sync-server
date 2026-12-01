# Window parity with the web page — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The desktop window and the web page show the same data and offer the same server controls: the server decides first-device vs add-a-device, the window can delete synced data, and both label the pairing button from the live library count.

**Architecture:** Console-only change (Flutter, `console/`). The window talks to its own server through the same operator routes the page uses (`/operator/pairing`, `/operator/wipe`, `/operator/config`) with the operator token from its config file, over the pinned client it already uses. Shared widgets (`WipeSection`, `SettingsSection`) are reused, not copied. No Go change.

**Tech Stack:** Flutter/Dart, `package:http`, existing `ServerApi` (`console/lib/screens/api.dart`).

**Spec:** none written; the owner approved this design in conversation on 2026-12-01 ("go"):
1. The window pairs through `POST /operator/pairing`, as the page does, so the server decides first vs add.
2. The window shows the page's *Delete synced data* section, for its own server and for a system service.
3. The device count and the button text come from live sources, not the minute-cached metrics.
4. The window gains the page's settings section (public address, log-out time); its own address and folder controls stay.
5. Added mid-plan by the owner: *Open dashboard* is renamed **Open PocketBase dashboard**.

## Global Constraints

- Work in `console/`. Never run `dart format` on a directory; format only the files you edited, named explicitly.
- `flutter analyze lib test` clean; `flutter test` passing (golden `docs/desktop-window.png` regenerated with `flutter test test/screenshot_test.dart --update-goldens` when the window's look changes).
- Comments explain *why*, in full sentences, dry and understated, like the surrounding file.
- Never print or log a token. Never name another app.
- `CHANGELOG.md` gets lines under `## Unreleased` (create the heading above `## 3.4.1` if absent); `RUNNING.md` updated where it describes the changed controls.
- Button label exactly `Open PocketBase dashboard`. Pair button labels stay exactly `Create first device` / `Add a device`.
- Commits end with:
  `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>` and
  `Claude-Session: https://claude.ai/code/session_016tjmphXBkVjxsP2EgoSsXG`

## Review Focus

1. A library with zero devices (all removed): both screens must say **Add a device**, and pressing it must not create a second library. (Task 1 test.)
2. Right after *Delete synced data* finishes: the list is empty and the button says **Create first device** without waiting a minute. (Task 2 test.)
3. The window's own server stopped: the pairing button must not fail silently; it keeps today's offline path (`runFirstDevice`) only when the last known library count is 0. (Task 1 test.)
4. A window managing a system service: wipe and settings go to the system service's link, never to the window's own address. (Task 2 test.)
5. A server without a certificate (plain http, no fingerprint): operator routes answer 404 there, so the window keeps its current local path and hides the wipe section rather than showing a section that cannot work. (Task 2 test.)

---

### Task 1: The server decides first vs add, and the label reads the live library count

**Files:**
- Modify: `console/lib/screens/pairing.dart` (`pairButtonText`)
- Modify: `console/lib/screens/console_view.dart` (`ConsoleState` gains `libraries`; button uses it)
- Modify: `console/lib/src/server.dart` (new `pairingState()`)
- Modify: `console/lib/src/console_screen.dart` (`_refresh`, `_pair`)
- Modify: `console/lib/screens/web_console.dart` (passes `libraries`, reads it on each refresh)
- Test: `console/test/console_test.dart`, `console/test/web_console_test.dart`

**Interfaces:**
- Produces: `String pairButtonText(int libraries)` — `libraries > 0 ? 'Add a device' : 'Create first device'`.
- Produces: `ConsoleState.libraries` (`int`, default `0`), carried by every copy/`with…` helper `ConsoleState` has.
- Produces: `Future<int?> Server.pairingState()` in `server.dart` — `GET /operator/pairing` via `_asking(tokens.operator, …, null)`, returns `body['libraries']` as int, null when unreachable or not 200.
- Consumes: existing `Server.pairing()` (`POST /operator/pairing`), `_pairWithSystem()` in `console_screen.dart`.

- [ ] **Step 1: Failing tests.**
  - `console_test.dart`: `a library with no devices is offered Add a device` — `ConsoleView(state: ConsoleState(dir: '/d', addr: '127.0.0.1:8099', running: true, libraries: 1, devices: 0))`: `find.text('Add a device')` findsOneWidget, `find.text('Create first device')` findsNothing. And the converse with `libraries: 0` → `Create first device`.
  - `console_test.dart`: `the window asks the server for a code when it is up` — with the existing fake-server harness in that file (find how other `_pair`/enrol tests fake HTTP and reuse it), a running own server with a fingerprint and `libraries: 1, devices: 0`: pressing the button sends `POST /operator/pairing` and never runs `first-device`.
  - `console_test.dart`: `a stopped server with no library runs first-device locally` — stopped, last known `libraries: 0`: today's `runFirstDevice` path still runs. Stopped with last known `libraries > 0`: no `first-device` run; the window shows its existing error/`showAddDevice` path.
  - `web_console_test.dart`: `the page labels the button from the server's library count` — the faked `GET /operator/pairing` answers `{"libraries":1,…}` and `/operator/devices` an empty list: `Add a device` shown.
- [ ] **Step 2:** Run `flutter test test/console_test.dart test/web_console_test.dart` — the new tests fail.
- [ ] **Step 3: Implement.**
  - `pairButtonText(libraries)`; `ConsoleView` passes `state.libraries`. Update its doc comment: the question is whether a library exists, not whether devices do.
  - `_refresh` in `console_screen.dart`: when running, `libraries = await _server.pairingState() ?? _state.libraries`; `devices` = `devices?.length` from the live overview list when there is one, else the metric, else `_state.devices` (the list is live, the metric is up to a minute old).
  - `_pair`: when the server is running and `_server.fingerprint != null` (own or system) → the `_pairWithSystem` flow (rename it `_pairOnServer`). Otherwise (stopped, or no certificate) → today's local path, gated on `_state.libraries == 0` for `runFirstDevice` instead of `_state.devices`.
  - `web_console.dart`: store `libraries` from `GET /operator/pairing` (already fetched for the fingerprint) and fetch it again in `_refresh`; pass it in `ConsoleState`.
- [ ] **Step 4:** Run `flutter test` and `flutter analyze lib test` — all pass, clean.
- [ ] **Step 5:** CHANGELOG line under `## Unreleased`: the window pairs through the server like the page; a library whose devices were all removed is offered *Add a device* in both, and the window no longer makes a second library there. Commit.

### Task 2: Delete synced data and settings in the window; the dashboard button's name

**Files:**
- Modify: `console/lib/src/console_screen.dart` (own-server `ServerApi`, `footer`, settings)
- Modify: `console/lib/screens/console_view.dart` (button label; `reachedExtra` slot)
- Modify: `console/lib/screens/settings_section.dart` (`omit` parameter)
- Modify: `console/lib/screens/wipe_section.dart` (doc comment: "Only the page has it" is no longer true; it also says devices are left paired, which RUNNING.md contradicts — check `wipe.go`/the handler and make the comment match what the server does)
- Modify: `RUNNING.md` (console controls table: the button's new name, *Delete synced data*, the settings rows), `CHANGELOG.md`
- Test: `console/test/console_test.dart`, `console/test/settings_section_test.dart`, `console/test/web_view_test.dart` (label), golden `docs/desktop-window.png`

**Interfaces:**
- Consumes: Task 1's `pairingState()` (the wipe's `done` callback calls the window's `_refresh`, which reads it).
- Produces: `SettingsSection({required ServerApi api, required VoidCallback onUnauthorized, Set<String> omit = const {}})` — keys in `omit` are not drawn at all.
- Produces: `ConsoleView.reachedExtra` (`Widget?`), drawn after `_address()` on `ConfigPage.reached` when `systemSettings` is null.

- [ ] **Step 1: Failing tests.**
  - `console_test.dart`: `the window offers Delete synced data for its own server` — running own server with a fingerprint: the `WipeSection` is in the tree; stopped, or no fingerprint: it is not.
  - `console_test.dart`: `a system service's wipe goes to its link` — with a system link set, the `WipeSection`'s api base is the link's address (assert via the fake HTTP harness that `POST /operator/wipe` hits the link host, not `127.0.0.1:8099`).
  - `console_test.dart`: `after a wipe the window offers Create first device at once` — fake server answers `libraries: 0` and an empty overview after the wipe; the `done` callback refreshes; `Create first device` shown without advancing the clock past the poll interval.
  - `settings_section_test.dart`: `omitted keys are not drawn` — `omit: {'http'}`: no field for `http`; `public_url` and `pair_idle_minutes` still drawn.
  - Update the existing `Open dashboard` expectations (`console_test.dart:1042`, `web_view_test.dart:35`) to `Open PocketBase dashboard`.
- [ ] **Step 2:** Run the touched tests — they fail.
- [ ] **Step 3: Implement.**
  - `console_screen.dart`: hold `_ownApi` (a `ServerApi` over `IOClient(pinnedClient(fingerprint))` with `_server.tokens.operator`, base `https://<addr with 0.0.0.0 → 127.0.0.1>`) while the own server runs and has a fingerprint; close and rebuild it when the address, password or running state changes, the way `_manageSystem` handles `_systemClient`. `footer: WipeSection(key: ObjectKey(api), api: api, done: _refresh)` with `api = _systemApi ?? _ownApi`, absent when null.
  - Own server: `reachedExtra: SettingsSection(key: ObjectKey(_ownApi), api: _ownApi!, onUnauthorized: () {}, omit: {'http'})` — the window's address control already edits `http` and restarts; two editors for one value on one screen is the thing to avoid. System service: unchanged (`systemSettings`).
  - `console_view.dart`: label `Open PocketBase dashboard`.
  - Docs as listed under Files.
- [ ] **Step 4:** `flutter test test/screenshot_test.dart --update-goldens`, then `flutter test` and `flutter analyze lib test` — pass, clean. Look at `docs/desktop-window.png`: the new label fits on one line at the golden's width.
- [ ] **Step 5:** CHANGELOG lines; commit.

### Task 3: Copy and open the web page from the window

Added by the owner mid-plan (2026-12-01): a button to copy the web page's address, and one to open it.

**Files:**
- Modify: `console/lib/screens/console_view.dart` (two buttons on the *Web page password* row under *How it is reached*)
- Modify: `console/lib/src/console_screen.dart` (the address, the callbacks)
- Modify: `RUNNING.md` (the *Web page password* row), `CHANGELOG.md`
- Test: `console/test/console_test.dart`

**Interfaces:**
- Produces: `String? webPageUrl({required String addr, required String? fingerprint, required List<String> lan, String? link})` in `console/lib/src/console_screen.dart` (top level, so it is testable) — `link` (a system service's address) wins; otherwise null when `fingerprint` is null (the page answers only over TLS); otherwise `https://<host>:<port>/` where host is the bind host, except `0.0.0.0` → the first LAN address when there is one (so the copied address works from another machine), else `127.0.0.1`.
- Produces: `ConsoleView.onCopyWebPage` and `ConsoleView.onOpenWebPage` (`VoidCallback?`); null hides the buttons.
- Consumes: Task 2's placement of things on `ConfigPage.reached`; the existing `copySecret`-style clipboard helper is for secrets — use plain `Clipboard.setData` here, the address is not one.

- [ ] **Step 1: Failing tests** in `console_test.dart`:
  - `the web page address is https on the bind host` — `webPageUrl(addr: '127.0.0.1:8099', fingerprint: 'ab', lan: [])` == `'https://127.0.0.1:8099/'`.
  - `0.0.0.0 gives a LAN address` — `addr: '0.0.0.0:8099', lan: ['10.0.0.5']` → `'https://10.0.0.5:8099/'`; with `lan: []` → `'https://127.0.0.1:8099/'`.
  - `no certificate, no web page` — `fingerprint: null` → null.
  - `a system service's link wins` — `link: 'https://nas:8099'` → `'https://nas:8099/'`.
  - Widget test: with both callbacks set, `Copy web page address` and `Open web page` are found on *How it is reached*; with null, neither is.
- [ ] **Step 2:** Run them — fail.
- [ ] **Step 3: Implement.** Labels exactly `Copy web page address` and `Open web page`. Open uses `launchUrl` like *Open PocketBase dashboard*. Both null while the server is not running or `webPageUrl` is null.
- [ ] **Step 4:** `flutter test`, `flutter analyze lib test`; regenerate the golden if the default screenshot shows that page.
- [ ] **Step 5:** CHANGELOG line, RUNNING.md row; commit.

### Task 4: Only devices that have connected count as paired

Added by the owner mid-plan (2026-12-01): "first device should not appear in list unless really paired, just clicking done button does not mean it is paired." A code shown and closed issues a token; the device is paired only once it has used it.

**Decided:** a device is paired when the server has heard from it, i.e. `PairedDevice.lastSeen` is not empty (the server sets `last_seen` on the first authenticated request, `seen.go:63`). A revoked device that was once seen stays listed, as today.

**Files:**
- Modify: `console/lib/screens/console_view.dart` (list and count draw only paired devices; a line for unused codes)
- Modify: `console/lib/src/console_screen.dart`, `console/lib/screens/web_console.dart` (device count from paired devices; the cancel callback)
- Modify: `RUNNING.md` (the device-list row, which says a device that has sent nothing is listed on purpose — rewrite it), `CHANGELOG.md`
- Test: `console/test/console_test.dart`, `console/test/web_console_test.dart`

**Interfaces:**
- Produces: `bool get paired` on `PairedDevice` (`lastSeen.isNotEmpty`) in `console/lib/screens/api.dart`.
- Produces: `ConsoleView.onCancelUnused` (`VoidCallback?`) — removes every unseen, unrevoked device through the existing remove route (`Server.remove` in the window, `api.remove` on the page), then refreshes.

- [ ] **Step 1: Failing tests.**
  - `a code nobody has used is not a paired device` — `ConsoleState(paired: [PairedDevice(id: 'a', label: 'A new device'), PairedDevice(id: 'b', label: 'Phone', lastSeen: '2026-12-01T10:00:00Z')])`: `find.text('Phone')` findsOneWidget, `find.text('A new device')` findsNothing; the devices count shows 1.
  - `unused codes are said and can be cancelled` — same state: `find.text('1 code shown but not used yet')` findsOneWidget (plural `2 codes shown but not used yet`), and a `Cancel unused codes` button calls `onCancelUnused`.
  - With no unseen devices neither the line nor the button is drawn; with only unseen devices the list shows `No devices paired yet.`
  - The page (`web_console_test.dart`): pressing `Cancel unused codes` sends `POST /operator/remove` once per unseen device and never for a seen one.
- [ ] **Step 2:** Run — fail.
- [ ] **Step 3: Implement.** The devices count in both screens is the number of paired devices from the live list (not the metric, which counts every row). The line and button sit under the device list.
- [ ] **Step 4:** `flutter test`, `flutter analyze lib test`; regenerate the golden if the screenshot shows the list.
- [ ] **Step 5:** CHANGELOG line, RUNNING.md row; commit.

### Task 5: The delete dialog works from the keyboard

Added by the owner mid-plan (2026-12-01): in *Delete synced data*, Tab should move from the text field to the button, and Enter after typing `delete` should submit. Same dialog on the page and in the window (`WipeSection` is shared).

**Decided:** `PillButton` (vendored `console/packages/summareader_ui`, never edited here — `vendored_ui_test.dart` pins it to the app's copy) is a `GestureDetector` and takes no focus. So the dialog's *Delete* button is wrapped in `wipe_section.dart` with a focusable wrapper (`FocusableActionDetector`, or `Focus` + key handler) that activates on Enter and Space and draws a visible focus ring (an outline in `Ar` colours) while focused. Enter in the field (`ArField.onSubmitted`) does what pressing *Delete* does: same check — a word other than `delete` (trimmed, case-insensitive, as `_wipe` already checks) is answered as today, not silently ignored.

**Files:**
- Modify: `console/lib/screens/wipe_section.dart` (`_askForTheWord`)
- Modify: `CHANGELOG.md`
- Test: the existing wipe-section tests (find them: `grep -rn "Delete synced data" console/test`)

- [ ] **Step 1: Failing tests.**
  - `Enter after delete submits` — open the dialog, `enterText(find.byType(TextField), 'delete')`, `testTextInput.receiveAction(TextInputAction.done)`, pump: `POST /operator/wipe` was sent with `{"confirm":"delete"}`.
  - `Tab reaches the Delete button and Enter presses it` — type `delete`, `sendKeyEvent(LogicalKeyboardKey.tab)`, then `sendKeyEvent(LogicalKeyboardKey.enter)`: the wipe was sent. And the button's wrapper has focus after the Tab (`Focus.of`/`FocusManager.instance.primaryFocus` belongs to it).
  - `Enter with another word does not wipe` — type `nope`, submit: no `POST /operator/wipe`; the dialog's existing refusal shows.
- [ ] **Step 2:** Run — fail.
- [ ] **Step 3: Implement** as decided.
- [ ] **Step 4:** `flutter test`, `flutter analyze lib test`.
- [ ] **Step 5:** CHANGELOG line; commit.

### Task 6: Click the QR code to enlarge it

Added by the owner mid-plan (2026-12-01): the QR code is clickable and enlarges to at least half the screen, on the web page and in the window. One place draws it for both: `QrImageView` in `console/lib/screens/pairing_dialogs.dart:251`.

**Decided:** clicking (or Enter/Space when focused) opens an overlay dialog showing the same payload at `0.8 * MediaQuery.sizeOf(context).shortestSide` (so ≥ 50% of the screen's shorter side, and it fits), on the same `Ar.neutral100` ground with the same eye/module styles, a mouse cursor of `SystemMouseCursors.zoomIn` over the small code, and a caption `Click anywhere to close`. Click anywhere or Escape closes it. The small code keeps its 180 size. Extract the QR drawing into one private widget used at both sizes so the styles cannot drift. Tooltip/semantics label on the small code: `Enlarge the code`.

**Files:**
- Modify: `console/lib/screens/pairing_dialogs.dart`
- Modify: `CHANGELOG.md`, `RUNNING.md` (one sentence where pairing codes are described)
- Test: the existing pairing-dialog tests (`grep -rn "QrImageView" console/test`), add to the file that already opens these dialogs

- [ ] **Step 1: Failing tests.**
  - `clicking the code enlarges it` — open a dialog with a payload (as existing tests do), `tester.view.physicalSize = const Size(1200, 800)`, `devicePixelRatio = 1`; tap the `QrImageView`; pump: two `QrImageView`s exist and the larger one's rendered size (`tester.getSize`) is ≥ 400 on each side (half of 800).
  - `the enlarged code closes on a click and on Escape` — tap it: back to one `QrImageView`; reopen, `sendKeyEvent(LogicalKeyboardKey.escape)`: back to one, and the pairing dialog underneath is still open.
  - `the enlarged code carries the same payload` — the large `QrImageView`'s `data` equals the small one's.
- [ ] **Step 2:** Run — fail.
- [ ] **Step 3: Implement** as decided.
- [ ] **Step 4:** `flutter test`, `flutter analyze lib test`.
- [ ] **Step 5:** CHANGELOG line, RUNNING.md sentence; commit.
