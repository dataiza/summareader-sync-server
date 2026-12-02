import 'dart:async';
// AppExitResponse lives here rather than in the widgets layer.
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:summareader_ui/summareader_ui.dart';

import 'addresses.dart';
import 'api.dart';
import 'format.dart';
import 'pairing.dart';
import 'pairing_dialogs.dart' show CopyButton;
import 'version.dart';

/// A release, reduced to the things worth acting on: its version, its image,
/// and the signed manifest that vouches for the image (card 719). The manifest
/// and its signature are null for a release made before releases were signed,
/// which [replaceRunningImage] then refuses.
typedef Release = ({String version, Uri image, Uri? sums, Uri? signature});

/// Everything the console is drawn from: a handful of strings, a handful of
/// flags, and the device list.
///
/// A value rather than a live server, so the same layout can be rendered with
/// no server, no systemd and no display — which is how the picture in the
/// documentation is taken. A window whose screenshot can only be produced by
/// hand is a window whose screenshot is quietly out of date.
class ConsoleState {
  const ConsoleState({
    required this.dir,
    required this.addr,
    this.running = false,
    this.managed = false,
    this.system = false,
    this.devices = 0,
    this.invites = 0,
    this.entries = 0,
    this.bytes = 0,
    this.statsAt,
    this.paired = const [],
    this.libraryRows = const [],
    this.hosts = const [],
    this.atLogin = false,
    this.autostart = false,
    this.docker = false,
    this.compose = false,
    this.linux = true,
    this.name = '',
    this.serverBinary,
    this.error,
    this.updatable = false,
    this.updateOffer,
    this.updateSaid,
    this.autoUpdate = false,
    this.updateInstalled,
    this.fingerprint,
    this.password,
    this.desktop = true,
    this.tray = false,
  });

  /// Whether closing the window hides it in the tray, leaving the server
  /// running, rather than ending the console and the server it started.
  final bool tray;

  /// The web page's password, which is the server's operator token. Drawn
  /// masked until somebody asks to see it, and only in the window.
  final String? password;

  /// Whether this is the desktop window. The web page is the same screen
  /// served by the server itself: there is no process to start, no binary to
  /// be missing and no browser to open a dashboard in, so it draws none of
  /// those controls.
  final bool desktop;

  /// The SHA-256 of the server's certificate, or null for a server that has
  /// none yet. Shown, because it is what somebody compares against the
  /// question a device asks on first contact. Card 713.
  final String? fingerprint;

  /// A newer release, found and not yet accepted. Replacing the program
  /// somebody is running is not something to do because they pressed "check".
  final Release? updateOffer;

  /// Where the new version is, once it is in place. The old one is still the
  /// process on screen, so the honest end of an update is a button that
  /// starts the new one.
  final String? updateInstalled;

  /// What the check or the download is doing, or what it did. A line rather
  /// than a message that fades: a download is a minute long, and the sentence
  /// about restarting is worth still being there afterwards.
  final String? updateSaid;

  /// Whether this console can update and register itself — true only when it
  /// is running as an AppImage, which is the one form that is a single file it
  /// owns. A tarball or a `flutter run` shows neither control, because both
  /// would act on something nobody chose.
  final bool updatable;

  /// Whether the console looks for a new release without being asked.
  ///
  /// Off unless switched on. A window that asks the network about itself
  /// before anybody said so is a window nobody chose.
  final bool autoUpdate;

  final String dir;
  final String addr;
  final bool running;

  /// Whether a systemd unit exists, which makes systemd the owner of the
  /// server and this window a remote control for it.
  final bool managed;

  /// Whether a system service runs the server, from boot. The window is then
  /// its remote control: no Start or Stop, and the server's own settings.
  final bool system;

  final int devices;

  /// One-time server codes issued and not spent yet. Card 1199.
  final int invites;
  final int entries;
  final int bytes;

  /// When the server last computed [devices], [entries] and each device's
  /// count, or null before the first answer. The server computes them at most
  /// once a minute, so the line under the status says how old they are.
  final DateTime? statsAt;

  final List<PairedDevice> paired;

  /// Each library on the server, in the order it was made. With more than one
  /// the device list is grouped under them. Card 1197.
  final List<ServerLibrary> libraryRows;

  /// The addresses the bind chooser offers, already in the order it offers
  /// them: the two decisions, then what this machine answers on.
  final List<LanAddr> hosts;

  final bool atLogin;

  /// Whether opening this window is by itself enough to start the server.
  ///
  /// A different thing from [atLogin], and the copy beside it says so: this
  /// one lasts exactly as long as the window is open.
  final bool autostart;

  final bool docker;
  final bool compose;

  /// Whether this is Linux, where Start at login is a systemd unit that can
  /// also run the container. Elsewhere it is the binary alone.
  final bool linux;

  /// What the server calls itself. Empty means it has never been named, and
  /// answers with PocketBase's own default.
  final String name;

  /// The server binary this console would run, or null when there is none.
  final String? serverBinary;

  /// The last thing that went wrong, shown where it happened rather than in a
  /// box that has to be dismissed before the window can be read again.
  final String? error;

  String get statusLine {
    if (desktop && serverBinary == null) return 'No server binary found';
    if (desktop && !running) return 'Stopped';
    // Who is running it is the badge beside this line, not more words in it.
    // The web page is served over TLS and nothing else, so it is https there
    // even when an authority signed the certificate and there is no
    // fingerprint to show.
    final secure = fingerprint != null || !desktop;
    return 'Running on ${secure ? 'https' : 'http'}://$addr';
  }

  /// The same state with a different message, or none. One-line copiers
  /// rather than a general copyWith: these are the only fields anything
  /// changes without rebuilding the whole thing from a poll.
  ConsoleState withError(String? message) =>
      _copy(error: message, keepError: false);

  ConsoleState withDocker(bool value) => _copy(docker: value);

  ConsoleState withAutostart(bool value) => _copy(autostart: value);

  ConsoleState withTray(bool value) => _copy(tray: value);

  /// The two halves of the update flow, which move together: an offer with no
  /// line under it, a line with no offer, or neither.
  ConsoleState withUpdate({
    required Release? offer,
    required String? said,
    String? installed,
  }) => _copy(
    updateOffer: offer,
    updateSaid: said,
    autoUpdate: autoUpdate,
    updateInstalled: installed,
    keepUpdate: false,
  );

  /// The switch alone, without disturbing whatever the update section is
  /// saying: `withUpdate` replaces that whole group, and flipping a setting
  /// should not clear a download's progress line.
  ConsoleState withAutoUpdate(bool on) => _copy(autoUpdate: on);

  ConsoleState _copy({
    bool? autostart,
    bool? tray,
    bool? docker,
    String? error,
    bool keepError = true,
    Release? updateOffer,
    String? updateSaid,
    bool? autoUpdate,
    String? updateInstalled,
    bool keepUpdate = true,
  }) => ConsoleState(
    dir: dir,
    addr: addr,
    running: running,
    managed: managed,
    system: system,
    devices: devices,
    invites: invites,
    entries: entries,
    bytes: bytes,
    statsAt: statsAt,
    paired: paired,
    libraryRows: libraryRows,
    hosts: hosts,
    atLogin: atLogin,
    autostart: autostart ?? this.autostart,
    docker: docker ?? this.docker,
    compose: compose,
    linux: linux,
    serverBinary: serverBinary,
    error: keepError ? this.error : error,
    // Carried, not defaulted. Left out of this list they would reset to
    // false on every withError — the section would vanish the first time
    // anything failed, which is exactly when somebody is looking at it.
    updatable: updatable,
    // Carried through every other copy, for the same reason `updatable`
    // is: left out, a download's progress line would vanish the moment
    // anything else touched the state — and the poll touches it twice a
    // second.
    updateOffer: keepUpdate ? this.updateOffer : updateOffer,
    updateSaid: keepUpdate ? this.updateSaid : updateSaid,
    autoUpdate: autoUpdate ?? this.autoUpdate,
    // The third of the set, and left out of it until now: a download wrote
    // where the new image is and this dropped it on the way through, so the
    // line about restarting arrived without the button that does it.
    updateInstalled: keepUpdate ? this.updateInstalled : updateInstalled,
    fingerprint: fingerprint,
    password: password,
    desktop: desktop,
    tray: tray ?? this.tray,
  );

  String get countsLine =>
      '${plural(devices, 'device')} · ${plural(entries, 'entry')} · '
      '${megabytes(bytes)}'
      '${statsAt == null ? '' : ' · counts as of ${clock(statsAt!)}'}';
}

/// The console's body: Status and Devices, with everything that is set rather
/// than watched behind the menu in the top bar.
///
/// Built from [ConsoleState] and a set of callbacks, with nothing in it that
/// starts a process or reads a socket — see the class comment there.
class ConsoleView extends StatefulWidget {
  const ConsoleView({
    super.key,
    required this.state,
    this.onToggle,
    this.onDashboard,
    this.onPair,
    this.onBind,
    this.onPort,
    this.onAtLogin,
    this.onAutostart,
    this.onRunAs,
    this.onRename,
    this.onRevoke,
    this.onResume,
    this.onRemove,
    this.onCancelUnused,
    this.onName,
    this.onDir,
    this.onAutoUpdate,
    this.onCheckUpdates,
    this.onDownloadUpdate,
    this.onDismissUpdate,
    this.onRestart,
    this.onLogout,
    this.onCopyPassword,
    this.onChangePassword,
    this.onCopyWebPage,
    this.onOpenWebPage,
    this.onInstallSystem,
    this.onUninstallSystem,
    this.systemSettings,
    this.reachedExtra,
    this.footer,
    this.libraryFooter,
  });

  final ConsoleState state;
  final VoidCallback? onToggle;
  final VoidCallback? onDashboard;
  final VoidCallback? onPair;
  final ValueChanged<String>? onBind;
  final ValueChanged<String>? onPort;
  final ValueChanged<bool>? onAtLogin;

  /// Written and nothing else: what it governs happens at the next launch, and
  /// starting the server because somebody turned the switch on would be one
  /// control doing two things.
  final ValueChanged<bool>? onAutostart;

  final ValueChanged<bool>? onRunAs;
  // The list was read-only: an operator could see every device and could not
  // rename or stop one, on a server they run. The dialogs live in the screen
  // because each of them talks to the server; the only thing this widget
  // remembers is which of its two pages is up.
  final ValueChanged<PairedDevice>? onRename;
  final ValueChanged<PairedDevice>? onRevoke;
  final ValueChanged<PairedDevice>? onResume;
  final ValueChanged<PairedDevice>? onRemove;

  /// Forgets every code that was shown and never used.
  final VoidCallback? onCancelUnused;

  /// Where the database goes. Editable now: it was a line of text saying "set
  /// with --dir at launch", on a window whose whole job is to be the way you
  /// do that without a launch.
  final ValueChanged<String>? onDir;

  /// Asked for by a press. Absent unless this is an AppImage — see
  /// [ConsoleState.updatable].
  final ValueChanged<bool>? onAutoUpdate;
  final VoidCallback? onCheckUpdates;

  /// Accept the offered release, and put the offer away again.
  final ValueChanged<Release>? onDownloadUpdate;
  final VoidCallback? onDismissUpdate;

  /// Start the new version and leave. Only offered once there is one.
  final VoidCallback? onRestart;
  final ValueChanged<String>? onName;

  /// The web page's way out, in the place the desktop has Configuration.
  final VoidCallback? onLogout;

  /// The web page password's two buttons. The row is drawn only when they
  /// are given, which the web page never does: it is the page the password
  /// opens.
  final VoidCallback? onCopyPassword;
  final VoidCallback? onChangePassword;

  /// The web page's address, for a person to paste or follow. Null hides the
  /// button: the server is stopped or answers no page.
  final VoidCallback? onCopyWebPage;
  final VoidCallback? onOpenWebPage;

  /// Run from boot: each asks for administrator rights itself.
  final VoidCallback? onInstallSystem;
  final VoidCallback? onUninstallSystem;

  /// A system service's settings, read from the server itself, in place of
  /// the address section: that section changes a config file the service
  /// does not read.
  final Widget? systemSettings;

  /// Drawn after the address section when there are no [systemSettings]: the
  /// window's own server's settings, minus the address it edits itself.
  final Widget? reachedExtra;

  /// Drawn after Devices on the main page, for whatever the host of this view
  /// has to add that the view cannot know about.
  final Widget? footer;

  /// Drawn at the end of a library's own view, for what the host can do to
  /// that library and this view cannot: deleting it from the server. [said]
  /// puts a line on the library list, which is where a deletion lands once
  /// the library, and with it this view, is gone.
  final Widget? Function(ServerLibrary library, ValueChanged<String> said)?
  libraryFooter;

  @override
  State<ConsoleView> createState() => _ConsoleViewState();
}

/// The subjects Configuration is divided into.
///
/// It was one column, and at the size this window opens at that column is
/// better than twice the height of it — so whatever somebody came to change,
/// they arrive by scrolling past the rest. One subject per page, named.
enum ConfigPage {
  reached('How it is reached'),
  starting('When it starts'),
  program('This program');

  const ConfigPage(this.title);
  final String title;
}

/// The one thing the console's body remembers: which of its two pages is up.
///
/// A pushed route would have been less code, but the page it pushes is built
/// from the poll that pushed it — two seconds later the switch, the address
/// list and the last error on it are a snapshot of a window that has moved on.
/// Swapping the body in place keeps Settings on the same heartbeat as
/// everything else here.
class _ConsoleViewState extends State<ConsoleView> {
  bool _settings = false;

  ConfigPage _config = ConfigPage.reached;

  /// Whether the web page password is drawn in the clear.
  bool _showPassword = false;

  /// Whether the Bind address row shows every address, or only the two
  /// decisions, the current one and the machine's usual address.
  bool _allBinds = false;

  /// The library whose own view is up, by its id, or null for the list.
  /// Looked up afresh on every build, so a library deleted while it is open
  /// drops back to the list rather than drawing what is gone.
  String? _library;

  /// What the last library view said on its way out, drawn on the list.
  String? _said;

  ConsoleState get state => widget.state;

  @override
  Widget build(BuildContext context) {
    if (_settings) return _settingsPage();
    for (final library in state.libraryRows) {
      if (library.id == _library) return _libraryPage(library);
    }
    return _mainPage();
  }

  /// The window: what is true right now, and who is paired with it.
  ///
  /// It was five sections deep, and the three that were neither status nor
  /// devices were mostly a form — the name, the port, the bind address, the
  /// service. Those are set once and watched from here afterwards, so they
  /// moved behind the menu and this page answers the question somebody opened
  /// the window with.
  Widget _mainPage() => _page([
    _topBar(
      consoleTitle,
      consoleTagline,
      // A button, not a menu. It was a MenuAnchor holding exactly one item,
      // which is a menu that should not exist — and the app spells this same
      // control as a plain pill: label, Icons.tune, and a Close beside the
      // title to come back (lib/src/ui/shell.dart).
      trailing: state.desktop
          ? PillButton(
              label: 'Configuration',
              icon: Icons.tune,
              height: 36,
              onTap: () => setState(() => _settings = true),
            )
          : PillButton(
              label: 'Log out',
              icon: Icons.logout,
              height: 36,
              onTap: widget.onLogout,
            ),
    ),
    _status(),
    _libraries(),
    ?widget.footer,
  ]);

  /// One library: the same header as the list, with Back where the menu
  /// was, then its devices and its unused codes, and whatever the host adds.
  Widget _libraryPage(ServerLibrary library) => _page([
    _topBar(
      consoleTitle,
      consoleTagline,
      trailing: PillButton(
        label: 'Back',
        icon: Icons.arrow_back,
        height: 36,
        onTap: () => setState(() => _library = null),
      ),
    ),
    _section(
      _libraryName(library),
      _libraryCounts(library),
      _card([
        // Selectable, to be compared with what the app shows or pasted.
        _row(
          'Short ID',
          SelectableText(
            shortId(library.id),
            style: Ar.bodyStyle(13, color: Ar.dim(0.75)),
          ),
        ),
        ..._deviceGroup(_devicesOf(library)),
      ]),
    ),
    ?widget.libraryFooter?.call(
      library,
      (said) => setState(() => _said = said),
    ),
  ]);

  /// The app's name for it, or Unnamed until the app sends one. Drawn as
  /// text and nothing else: it is whatever somebody typed.
  String _libraryName(ServerLibrary library) =>
      library.label.isEmpty ? 'Unnamed' : library.label;

  Iterable<PairedDevice> _devicesOf(ServerLibrary library) =>
      state.paired.where((d) => d.account == library.id);

  String _libraryCounts(ServerLibrary library) =>
      '${plural(_devicesOf(library).where((d) => d.paired).length, 'device')}'
      ' · ${plural(library.entries, 'entry')} · ${megabytes(library.bytes)}';

  Widget _settingsPage() => _page([
    _topBar(
      'Configuration',
      'Where the library is kept, what the server is called, where it listens, '
          'and whether it comes back after a reboot.',
      // Where Configuration was, because that is the button this one
      // replaces. It sat to the left of the title while the button that
      // opened the page sat to the right, so leaving was not where arriving
      // had been — and there is now only one slot to put it in, which is what
      // stops the two pages drifting apart again.
      trailing: PillButton(
        label: 'Close',
        icon: Icons.arrow_back,
        height: 36,
        onTap: () => setState(() => _settings = false),
      ),
    ),
    // The same failure report the Status card carries, because rebinding and
    // installing a service are both done from this page and both can fail —
    // and a message that only appears on the page this one is covering is a
    // message nobody reads.
    if (state.error case final message?)
      Padding(
        padding: const EdgeInsets.only(bottom: 22),
        child: _card([
          Text(
            message,
            style: Ar.bodyStyle(12.5, color: Ar.accent800, height: 1.5),
          ),
        ]),
      ),
    _pages(),
    // "This program" can stop existing between one poll and the next only in
    // theory, but a page that is not offered must not be the page that is
    // drawn either way.
    ...switch (_config == ConfigPage.program && !state.updatable
        ? ConfigPage.reached
        : _config) {
      ConfigPage.reached => [
        if (widget.systemSettings case final settings?) ...[
          // The settings below carry the password as a field of their own, so
          // the address buttons have no password row to join.
          if (_webPageButtons() case final buttons when buttons.isNotEmpty)
            _card([_row('Web page', Wrap(spacing: 8, children: buttons))]),
          settings,
        ] else ...[
          _address(),
          ?widget.reachedExtra,
        ],
      ],
      // Nothing of the window's own while the system runs the server: one
      // owner of the address at a time.
      ConfigPage.starting when state.system => [_fromBoot()],
      ConfigPage.starting => [
        _withThisWindow(),
        // Without a tray the window is the server's only keeper, which is
        // worth saying before somebody closes it and wonders where it went.
        if (!state.tray)
          Padding(
            padding: const EdgeInsets.only(bottom: 30),
            child: Text(
              'Closing this window stops the server. To keep it running, '
              'turn on Start at login.',
              style: Ar.bodyStyle(12.5, color: Ar.dim(0.6), height: 1.5),
            ),
          ),
        // Not in an AppImage. The service would name the server binary
        // inside this image's mount — a path that exists only while this
        // window is open, and a different one every launch — so the switch
        // would install a service that cannot start. The headless install is
        // the answer there, and _thisProgram says so.
        if (!state.updatable) _atLogin(),
        _fromBoot(),
      ],
      ConfigPage.program => [if (state.updatable) _thisProgram()],
    },
  ]);

  /// The page chooser: one pill per subject, the way the window spells
  /// Configuration itself.
  Widget _pages() => Padding(
    padding: const EdgeInsets.only(bottom: 26),
    child: Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        // Only the pages that have something on them. Outside an AppImage
        // there is no single file to replace, so "This program" would open on
        // an explanation of why it is empty, which is worse than not being
        // offered. The other two always have a control on them: every build
        // has an address, and every build can be told to start the server
        // when the window opens.
        for (final page in ConfigPage.values)
          if (page != ConfigPage.program || state.updatable)
            Segment(
              label: page.title,
              selected: _config == page,
              onTap: () => setState(() => _config = page),
            ),
      ],
    ),
  );

  /// The single column both pages are drawn in, at a width a paragraph is
  /// still readable at.
  Widget _page(List<Widget> children) => SingleChildScrollView(
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(26, 30, 26, 60),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: children,
          ),
        ),
      ),
    ),
  );

  Widget _topBar(String title, String blurb, {Widget? trailing}) =>
      ConsoleHeader(title: title, blurb: blurb, trailing: trailing);

  /// The top bar's menu.
  /// The program itself, as opposed to the server it supervises.
  ///
  /// Only drawn when this is an AppImage — see [ConsoleState.updatable]. A
  /// tarball has no single file to replace.
  Widget _thisProgram() => _section(
    'This program',
    'An AppImage is one file you downloaded, with no package manager behind '
        'it, so keeping itself current is something it has to do for itself.',
    _card([
      _row(
        'Without this window',
        Text('install.sh', style: Ar.bodyStyle(13, color: Ar.dim(0.75))),
        hint:
            'An AppImage carries the server inside itself, at a path that '
            'exists only while this window is open — so it cannot be a '
            'service. Keeping the server up after a reboot is the headless '
            'install: scripts/install.sh from the release, which writes the '
            'unit around a binary that stays put.',
      ),
      _row(
        'This console',
        // Wrapped, not a Row: the version and the button together are wider
        // than the right-hand half of a narrow window, and a Row there simply
        // paints past the edge of the card.
        Wrap(
          spacing: 12,
          runSpacing: 8,
          alignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(consoleVersion, style: Ar.bodyStyle(13, color: Ar.dim(0.75))),
            PillButton(
              label: 'Check for updates',
              icon: Icons.download_outlined,
              height: 34,
              onTap: widget.onCheckUpdates,
            ),
          ],
        ),
        hint:
            'Asks GitHub for the newest release. Nothing is checked until you '
            'press it, and nothing is replaced until you say so.',
      ),
      // The same two steps without being asked, for a machine nobody looks
      // at — which is most of the machines a server runs on.
      if (state.updatable)
        _row(
          'Keep it up to date',
          ArSwitch(
            value: state.autoUpdate,
            label: 'Keep it up to date',
            onChanged: widget.onAutoUpdate,
          ),
          hint:
              'Looks once when this opens and then daily, downloads what it '
              'finds, and puts it in place. Nothing running is interrupted: '
              'the console and the server carry on until you restart them.',
        ),
      // Found, and waiting to be told to go ahead.
      if (state.updateOffer case final offer?)
        _row(
          '${offer.version} is available',
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              PillButton(
                label: 'Download',
                icon: Icons.download_outlined,
                height: 34,
                onTap: () => widget.onDownloadUpdate?.call(offer),
              ),
              PillButton(
                label: 'Cancel',
                height: 34,
                onTap: widget.onDismissUpdate,
              ),
            ],
          ),
          hint:
              'Downloading replaces this AppImage where it sits. The copy you '
              'have open keeps running; the new version starts next time.',
        ),
      // What it is doing, or what it did.
      if (state.updateSaid case final said?)
        _row(
          said,
          state.updateInstalled == null
              ? const SizedBox.shrink()
              : PillButton(
                  label: 'Restart now',
                  icon: Icons.restart_alt,
                  height: 34,
                  onTap: widget.onRestart,
                ),
        ),
    ]),
  );

  // The section shape the app uses everywhere: a heading, a line saying what
  // the group is for, and one card of rows.
  Widget _section(String title, String blurb, Widget child) => Padding(
    padding: const EdgeInsets.only(bottom: 30),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: Ar.headingStyle(19, forText: title)),
        const SizedBox(height: 4),
        Text(blurb, style: Ar.bodyStyle(13.5, color: Ar.dim(0.6))),
        const SizedBox(height: 14),
        child,
      ],
    ),
  );

  Widget _card(List<Widget> rows) => Container(
    padding: const EdgeInsets.all(18),
    decoration: BoxDecoration(
      color: Ar.surface,
      borderRadius: BorderRadius.circular(Ar.radiusMd),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < rows.length; i++) ...[
          rows[i],
          if (i != rows.length - 1) const SizedBox(height: 16),
        ],
      ],
    ),
  );

  /// A setting: what it is called on the left, what changes it on the right —
  /// or above and below, on a window too narrow for both.
  Widget _row(String label, Widget control, {String? hint}) {
    final words = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: Ar.bodyStyle(14)),
        if (hint != null)
          Text(hint, style: Ar.bodyStyle(12, color: Ar.dim(0.6))),
      ],
    );

    return LayoutBuilder(
      builder: (context, row) => row.maxWidth < narrowWindow
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                words,
                const SizedBox(height: 8),
                Align(alignment: Alignment.centerLeft, child: control),
              ],
            )
          : Row(
              children: [
                Expanded(child: words),
                Flexible(child: control),
              ],
            ),
    );
  }

  Widget _status() {
    final missing = state.serverBinary == null;
    // The web page is served by the server, so it is never stopped.
    final stopped = state.desktop && !state.running;
    return _section(
      'Status',
      'Whether the server is up, where it is, and who is running it.',
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _card([
            Row(
              children: [
                // A dot rather than the word: the state is read at a glance from
                // across a desk, and the address beside it is what has to be read
                // properly.
                Container(
                  width: 10,
                  height: 10,
                  margin: const EdgeInsets.only(right: 10),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: state.running ? Ar.accent2500 : Ar.neutral400,
                  ),
                ),
                Expanded(
                  child: Text(
                    state.statusLine,
                    style: Ar.bodyStyle(15, weight: FontWeight.w600),
                  ),
                ),
                // Which of the two is running it, said out loud: with a unit
                // installed, Start and Stop drive systemctl, and somebody who does
                // not know that has no way to find out.
                if (state.system)
                  const Tag(label: 'system service')
                else if (state.managed)
                  const Tag(label: 'systemd'),
              ],
            ),
            Text(state.countsLine, style: Ar.bodyStyle(13, color: Ar.dim(0.6))),
            if (state.fingerprint case final fingerprint?)
              SelectableText(
                'Certificate fingerprint (SHA-256): '
                '${displayFingerprint(fingerprint)}',
                style: Ar.bodyStyle(12, color: Ar.dim(0.6), height: 1.5),
              ),
            if (state.desktop && missing)
              Text(
                'No summareader-sync beside this console or on PATH. Build one '
                'with scripts/build.sh, or point SUMMAREADER_SYNC_BIN at it.',
                style: Ar.bodyStyle(12.5, color: Ar.accent800, height: 1.5),
              ),
            if (state.error case final message?)
              Text(
                message,
                style: Ar.bodyStyle(12.5, color: Ar.accent800, height: 1.5),
              ),
          ]),
          const SizedBox(height: 14),
          // The buttons sit under the card rather than inside it, and under no
          // heading of their own. They had one — "Running it" — because "Start"
          // and "Pair a device" beneath a heading that describes a dot and two
          // counts is a heading about neither. With the settings gone from this
          // page there is no wrong heading left above them, and what they act on
          // is the card they sit under.
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              // The system starts and stops a system service, not this window.
              if (state.desktop && !state.system)
                PrimaryButton(
                  label: state.running ? 'Stop' : 'Start',
                  icon: state.running
                      ? Icons.stop_circle_outlined
                      : Icons.play_arrow_rounded,
                  onTap: missing ? null : widget.onToggle,
                ),
              // PocketBase's admin interface is the real one, and it is served
              // by the server — so there is nothing to open until it is up.
              if (state.desktop)
                PillButton(
                  label: 'Open PocketBase dashboard',
                  icon: Icons.open_in_new,
                  height: 40,
                  onTap: state.running ? widget.onDashboard : null,
                ),
              // The window's own server issues the code, so there is none to
              // be had while it is stopped. Card 1199.
              PillButton(
                label: addButtonText,
                icon: Icons.qr_code_2,
                height: 40,
                onTap: stopped ? null : widget.onPair,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            stopped ? 'Start the server to connect a library.' : addButtonHint,
            style: Ar.bodyStyle(12.5, color: Ar.dim(0.6)),
          ),
        ],
      ),
    );
  }

  /// Every library on the server, also when there is only one: its name, its
  /// short ID and its counts, and a press opens it. Devices are seen through
  /// their library. A library with no devices left is listed all the same,
  /// since it still holds entries. Card 1201.
  ///
  /// Devices of no listed library — a server from before libraries were
  /// listed — are drawn under the list as the page drew them then.
  Widget _libraries() {
    final dim = Ar.bodyStyle(13.5, color: Ar.dim(0.6));
    final ids = {for (final library in state.libraryRows) library.id};
    final loose = [
      for (final d in state.paired)
        if (!ids.contains(d.account)) d,
    ];
    return _section(
      'Libraries',
      'Each library this server holds, and the devices that sync it.',
      _card([
        if (_said case final said?) Text(said, style: Ar.bodyStyle(13.5)),
        if (state.libraryRows.isEmpty && loose.isEmpty)
          Text('No libraries yet.', style: dim),
        for (final library in state.libraryRows) _libraryRow(library),
        if (loose.isNotEmpty) ..._deviceGroup(loose),
        // Counted apart from the device tokens, which belong to a library:
        // a server code belongs to none until it is spent. Card 1199.
        if (state.invites > 0)
          Text(
            '${plural(state.invites, 'server code')} not used yet',
            style: dim,
          ),
        if ((state.invites > 0 || state.paired.any((d) => d.unused)) &&
            widget.onCancelUnused != null)
          PillButton(
            label: 'Cancel unused codes',
            onTap: widget.onCancelUnused,
          ),
      ]),
    );
  }

  Widget _libraryRow(ServerLibrary library) => InkWell(
    borderRadius: BorderRadius.circular(Ar.radiusMd),
    onTap: () => setState(() {
      _library = library.id;
      _said = null;
    }),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    _libraryName(library),
                    style: Ar.bodyStyle(15, weight: FontWeight.w600),
                  ),
                  Text(
                    shortId(library.id),
                    style: Ar.bodyStyle(12.5, color: Ar.dim(0.6)),
                  ),
                ],
              ),
              Text(
                _libraryCounts(library),
                style: Ar.bodyStyle(12.5, color: Ar.dim(0.6)),
              ),
            ],
          ),
        ),
        Icon(Icons.chevron_right, color: Ar.dim(0.5)),
      ],
    ),
  );

  /// Every paired device is listed, revoked ones included: a device that has
  /// been stopped is something whoever stopped it should still be able to see.
  /// A code nobody has used yet is not a device: closing the dialog does not
  /// pair anything, so those are counted under the list.
  List<Widget> _deviceGroup(Iterable<PairedDevice> rows) {
    final dim = Ar.bodyStyle(13.5, color: Ar.dim(0.6));
    final paired = [
      for (final d in rows)
        if (d.paired) d,
    ];
    final unused = rows.where((d) => d.unused).length;
    return [
      if (paired.isEmpty)
        Text('No devices paired yet.', style: dim)
      else
        for (final device in paired) _deviceRow(device),
      if (unused > 0)
        Text('${plural(unused, 'code')} shown but not used yet', style: dim),
    ];
  }

  Widget _deviceRow(PairedDevice device) {
    // A device whose token was minted without a label. Its id is not a name,
    // but it is what distinguishes it from the others.
    final name = device.label.isEmpty ? device.id : device.label;
    final info = [
      KindBadge(
        icon: device.revoked ? Icons.block : Icons.phone_iphone_outlined,
        background: device.revoked ? Ar.neutral300 : Ar.accent2200,
        foreground: device.revoked ? Ar.dim(0.5) : Ar.accent2800,
      ),
      const SizedBox(width: 12),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(name, style: Ar.bodyStyle(14, weight: FontWeight.w600)),
            // Received, from the server's side, because this is the
            // server's window. The count is what this device *appended* —
            // `overview.go` counts the entries carrying its id — so the
            // direction is device to server either way; only the side the
            // sentence is spoken from has changed. Do not "correct" this to
            // the device having received them, which is the one reading it
            // does not mean.
            //
            // The time beside it is when the device last spoke, not when it
            // last changed anything: a device that syncs and appends nothing
            // shows a fresh time against a count that does not move, which
            // is how "nothing to say" is told apart from "not getting
            // through".
            Text(
              '${ago(device.lastSeen)} · '
              '${plural(device.entries, 'entry')} received',
              style: Ar.bodyStyle(12.5, color: Ar.dim(0.6)),
            ),
            // No line at all for a device that has not said, rather than
            // "unknown": an older app simply has nothing to report.
            if (device.client.isNotEmpty)
              Text(
                device.client,
                style: Ar.bodyStyle(12.5, color: Ar.dim(0.6)),
              ),
          ],
        ),
      ),
    ];
    final actions = [
      // A stopped device keeps its row and its name. Resume is the other
      // half of Stop, which had none: stopping was one-way in the window
      // though never in the data.
      if (device.revoked) ...[
        Tag(
          label: 'stopped',
          background: Ar.neutral300,
          foreground: Ar.dim(0.7),
        ),
        const SizedBox(width: 8),
        PillButton(
          label: 'Resume',
          height: 32,
          onTap: widget.onResume == null
              ? null
              : () => widget.onResume!(device),
        ),
      ] else ...[
        PillButton(
          label: 'Rename',
          height: 32,
          onTap: widget.onRename == null
              ? null
              : () => widget.onRename!(device),
        ),
        const SizedBox(width: 8),
        PillButton(
          label: 'Stop',
          height: 32,
          onTap: widget.onRevoke == null
              ? null
              : () => widget.onRevoke!(device),
        ),
      ],
      const SizedBox(width: 8),
      // Available whichever state it is in: a device worth forgetting is
      // usually one that was stopped first.
      PillButton(
        label: 'Remove',
        height: 32,
        onTap: widget.onRemove == null ? null : () => widget.onRemove!(device),
      ),
    ];
    // On a phone the three buttons take the whole width, so they go on a line
    // of their own under the name rather than squeezing it to nothing.
    return state.desktop
        ? Row(children: [...info, ...actions])
        : Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: info),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final action in actions)
                    if (action is! SizedBox) action,
                ],
              ),
            ],
          );
  }

  List<Widget> _webPageButtons() => [
    if (widget.onCopyWebPage != null)
      CopyButton(label: 'Copy web page address', onCopy: widget.onCopyWebPage),
    if (widget.onOpenWebPage != null)
      PillButton(
        label: 'Open web page',
        icon: Icons.open_in_new,
        height: 34,
        onTap: widget.onOpenWebPage,
      ),
  ];

  /// A machine running docker or a cluster answers on a dozen bridges nobody
  /// binds to, so the row starts with what is actually chosen between: the
  /// two decisions, the current bind, and the first address on a real
  /// interface — the list arrives physical first, so that is the usual one.
  bool _usualBind(LanAddr candidate, String host) =>
      candidate.ip == host ||
      candidate.ip == '127.0.0.1' ||
      candidate.ip == '0.0.0.0' ||
      candidate ==
          state.hosts.firstWhere(
            (h) => h.iface.isNotEmpty,
            orElse: () => const LanAddr(''),
          );

  Widget _address() {
    final (host, port) = splitBind(state.addr);
    return _section(
      'How it is reached',
      'What this server is called and where it listens. Changing any of them '
          'restarts it — and rewrites the unit when there is one.',
      _card([
        _row(
          'Name',
          SizedBox(
            width: 220,
            child: _NameField(name: state.name, onSubmitted: widget.onName),
          ),
        ),
        // Said here because the obvious reading of a name field is the wrong
        // one: this is a label, and two servers sharing it is fine.
        Text(
          'A label for the dashboard and the network advertisement. Devices '
          'tell servers apart by an identity generated when the database was '
          'made, not by this — so two servers may share a name safely.',
          style: Ar.bodyStyle(12.5, color: Ar.dim(0.6), height: 1.5),
        ),
        _row(
          'Bind address',
          Wrap(
            spacing: 6,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              for (final candidate in state.hosts)
                if (_allBinds || _usualBind(candidate, host))
                  Segment(
                    label: candidate.toString(),
                    selected: candidate.ip == host,
                    onTap: widget.onBind == null
                        ? null
                        : () => widget.onBind!(candidate.ip),
                  ),
              if (!_allBinds && !state.hosts.every((h) => _usualBind(h, host)))
                PillButton(
                  label: 'Other addresses',
                  height: 32,
                  onTap: () => setState(() => _allBinds = true),
                ),
              if (_allBinds && !state.hosts.every((h) => _usualBind(h, host)))
                PillButton(
                  label: 'Fewer addresses',
                  height: 32,
                  onTap: () => setState(() => _allBinds = false),
                ),
            ],
          ),
          hint:
              'Loopback and 0.0.0.0 are the two decisions; the rest are '
              'addresses this machine answers on.',
        ),
        _row(
          'Port',
          SizedBox(
            width: 110,
            child: _PortField(port: port, onSubmitted: widget.onPort),
          ),
        ),
        if (state.password case final password?
            when widget.onCopyPassword != null)
          _row(
            'Web page password',
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                // A fixed row of dots, so the mask does not give away the
                // length either.
                SelectableText(
                  _showPassword ? password : '••••••••••••',
                  style: Ar.bodyStyle(13, color: Ar.dim(0.75)),
                ),
                PillButton(
                  label: _showPassword ? 'Hide' : 'Show',
                  height: 34,
                  onTap: () => setState(() => _showPassword = !_showPassword),
                ),
                CopyButton(label: 'Copy', onCopy: widget.onCopyPassword),
                PillButton(
                  label: 'Change',
                  height: 34,
                  onTap: widget.onChangePassword,
                ),
                ..._webPageButtons(),
              ],
            ),
            hint:
                'What the web page at https://${state.addr} asks for. Change '
                'makes a new one and restarts the server; a browser logged in '
                'with the old one is asked again.',
          ),
        _row(
          'Data directory',
          SizedBox(
            width: 320,
            child: _DirField(dir: state.dir, onSubmitted: widget.onDir),
          ),
          // What is actually at stake, said where the decision is made. The
          // account and every device token are in this directory; pointing
          // the server at an empty one is not a migration, it is a new
          // library that no paired device knows about.
          //
          // The container caveat is real and not worth a mechanism: the unit
          // this window writes for `docker compose` passes the bind address
          // and the port and has never passed a directory, because the image
          // serves /data and the compose file decides what that is.
          hint:
              'Restarts the server. The account and every device token live '
              'here — a different directory is a different library, not a '
              'move. Ignored when the service runs docker compose.',
        ),
      ]),
    );
  }

  /// The window's own convenience, and not the service below it.
  ///
  /// The distinction is the whole of the copy here. Start at login writes a
  /// systemd unit and outlives this window by design; this one starts the
  /// server when the window opens and lets it go when the window closes,
  /// which is what the console already does with a server it started.
  ///
  /// Self-contained on purpose — one section, one row, no state shared with
  /// anything around it — because this page is shortly to become a chooser and
  /// this has to move in one piece.
  Widget _withThisWindow() => _section(
    'Start with this window',
    'Opening the console starts the server, and closing it stops the server '
        'again. Off unless it is switched on here.',
    _card([
      _row(
        'Start when this opens',
        ArSwitch(
          value: state.autostart,
          label: 'Start with this window',
          onChanged: widget.onAutostart,
        ),
        hint:
            'Checked afresh every launch: with no server binary, nowhere to '
            'keep the library or no address to listen on, nothing is started '
            'and this page says which. A server already running — a service, '
            'or another console — is left where it is.',
      ),
    ]),
  );

  /// A service of the machine, for a server nobody logs in to. Installed and
  /// removed with administrator rights, which the system asks for.
  Widget _fromBoot() => _section(
    'Run from boot (advanced)',
    'A service of this machine rather than of your account, started at boot. '
        'This window then manages it like a server elsewhere.',
    _card([
      _row(
        state.system ? 'Installed' : 'Run from boot',
        PillButton(
          label: state.system ? 'Uninstall' : 'Install…',
          height: 34,
          onTap: state.system
              ? widget.onUninstallSystem
              : widget.onInstallSystem,
        ),
        hint: state.system
            ? 'Needs administrator rights. The library and its config file '
                  'are kept where the service had them.'
            : 'Needs administrator rights. The server will then run from '
                  'boot, before anyone logs in.',
      ),
    ]),
  );

  Widget _atLogin() => _section(
    'Start at login',
    'A service of your user account, so the server comes back after a reboot '
        'without this window.',
    _card([
      _row(
        'Keep it running',
        ArSwitch(
          value: state.atLogin,
          label: 'Start at login',
          onChanged: widget.onAtLogin,
        ),
        hint: 'Runs summareader-sync service install --user.',
      ),
      if (state.compose) ...[
        RadioRow(
          label: 'This binary',
          hint: 'The unit runs summareader-sync serve directly.',
          selected: !state.docker,
          onTap: widget.onRunAs == null ? null : () => widget.onRunAs!(false),
        ),
        RadioRow(
          label: 'docker compose',
          hint:
              'The unit brings the container up instead, with the bind '
              'address passed in as SYNC_BIND and SYNC_PORT.',
          selected: state.docker,
          onTap: widget.onRunAs == null ? null : () => widget.onRunAs!(true),
        ),
      ] else if (state.linux)
        Text(
          'No docker-compose.yml beside this binary, so only the binary can '
          'be run as a service.',
          style: Ar.bodyStyle(12.5, color: Ar.dim(0.6), height: 1.5),
        ),
    ]),
  );
}

const consoleTitle = 'SummaReader Sync Server';

const consoleTagline =
    'Your own library, on your own machine. Nothing here can read what it '
    'holds.';

/// The title, the sentence under it, and the one control the page carries:
/// the console's own name, version and tagline unless told otherwise. Public
/// so the web page's login screen draws the same header as the page behind
/// it.
///
/// One slot rather than two. There was a `leading` as well, used by exactly
/// one page to put its Close on the far side from the Configuration button
/// that opened it; a header with two places to put one control is a header
/// where the control ends up in both.
class ConsoleHeader extends StatelessWidget {
  const ConsoleHeader({
    super.key,
    this.title = consoleTitle,
    this.blurb = consoleTagline,
    this.trailing,
  });

  final String title;
  final String blurb;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final words = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Wrapped, not cut. The title was one line with an ellipsis, which on
        // a phone or a narrow browser window left "SummaR…" of it: the owner
        // reported the header missing. Now it breaks between words, and the
        // version follows it.
        Wrap(
          spacing: 8,
          children: [
            Text(title, style: Ar.headingStyle(32, forText: title)),
            // Small and quiet, but present, exactly as the app does it:
            // "which one am I running" should not need a menu, and this
            // window has no About to put it in.
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                consoleVersion,
                style: Ar.bodyStyle(12, color: Ar.dim(0.45)),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(blurb, style: Ar.bodyStyle(13.5, color: Ar.dim(0.6))),
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 26),
      child: LayoutBuilder(
        // On a narrow page the control goes under the words, so the title
        // has the whole width: beside it, "SummaReader" alone did not fit a
        // phone and broke in the middle.
        builder: (context, box) => box.maxWidth < narrowWindow
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  words,
                  if (trailing case final trailing?) ...[
                    const SizedBox(height: 12),
                    trailing,
                  ],
                ],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: words),
                  if (trailing case final trailing?) ...[
                    const SizedBox(width: 14),
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: trailing,
                    ),
                  ],
                ],
              ),
      ),
    );
  }
}

/// Takes what was typed when the field is left, not only when Enter is
/// pressed.
///
/// Typing into a box and clicking elsewhere used to throw the value away,
/// which is the kind of thing nobody reports and everybody works around. So
/// the value is taken when focus goes, when the page changes — the widget is
/// gone by then and no focus event arrives, hence [dispose] — and when the
/// window closes.
///
/// The guard sits here rather than in the handlers because the handlers were
/// written for Enter, where a deliberate value deserves a literal answer: the
/// port handler reads an empty box as 8099, which is a sensible default for
/// somebody who asked and a silent rebind for somebody who clicked away
/// mid-word. Nothing is sent unless it parses and differs from what is
/// stored, and a value that does not parse puts the box back to what is
/// stored, so what is on screen stays true.
mixin _CommitsOnLeaving<T extends StatefulWidget> on State<T> {
  /// What the surrounding state holds — and what a refused value reverts to.
  String get stored;

  ValueChanged<String>? get onSubmitted;

  /// Whether the trimmed text is worth handing over. Anything is, by default.
  bool accepts(String typed) => true;

  late final controller = TextEditingController(text: stored);

  /// The field's own node, because losing focus is the event this is about
  /// and [ArField] already takes one.
  late final focus = FocusNode();

  AppLifecycleListener? _closing;

  /// What was last handed over, so that leaving a field immediately after
  /// pressing Enter in it does not hand the same thing over twice.
  String? _sent;

  @override
  void initState() {
    super.initState();
    focus.addListener(() {
      if (!focus.hasFocus) commit();
    });
    _closing = AppLifecycleListener(
      onExitRequested: () async {
        commit();
        return AppExitResponse.exit;
      },
    );
  }

  @override
  void dispose() {
    _closing?.dispose();
    commit();
    focus.dispose();
    controller.dispose();
    super.dispose();
  }

  void commit() {
    final handler = onSubmitted;
    final typed = controller.text.trim();
    if (handler == null || typed == _sent) return;
    if (!accepts(typed)) {
      controller.text = stored;
      return;
    }
    if (typed == stored.trim()) return;
    _sent = typed;
    handler(typed);
  }

  /// What [ArField] is handed. Enter still goes straight to the handler,
  /// complaint and all — only when the value is captured changes here, not
  /// what capturing it does — and is noted so the blur that follows is quiet.
  ValueChanged<String>? get submit {
    final handler = onSubmitted;
    if (handler == null) return null;
    return (typed) {
      _sent = typed.trim();
      handler(typed);
    };
  }
}

/// The port, in a field that keeps its own text.
///
/// Its own widget because a controller rebuilt on every poll loses the caret
/// twice a second, which is a field nobody can type four digits into.
/// The same shape as [_PortField], and for the same reason: a text field
/// needs a controller, and this view is stateless because everything else in
/// it is drawn from what the screen already knows.
class _NameField extends StatefulWidget {
  const _NameField({required this.name, this.onSubmitted});

  final String name;
  final ValueChanged<String>? onSubmitted;

  @override
  State<_NameField> createState() => _NameFieldState();
}

class _NameFieldState extends State<_NameField> with _CommitsOnLeaving {
  @override
  String get stored => widget.name;

  @override
  ValueChanged<String>? get onSubmitted => widget.onSubmitted;

  // No check. A name can be left empty — the hint says what it falls back to
  // then — so there is nothing here that a typed name could fail.

  @override
  Widget build(BuildContext context) => ArField(
    controller: controller,
    focusNode: focus,
    // The default it falls back to, shown rather than described.
    hint: 'Acme',
    background: Ar.neutral100,
    onSubmitted: submit,
  );
}

/// The data directory, in a field that keeps its own text.
///
/// The same shape as [_NameField] and [_PortField], and for the same reason:
/// the poll rebuilds this tree twice a second and a bare controller loses the
/// caret every time.
///
/// No folder browser, deliberately — neither this console nor the app has a
/// picker dependency, and every other path in both is typed.
class _DirField extends StatefulWidget {
  const _DirField({required this.dir, this.onSubmitted});

  final String dir;
  final ValueChanged<String>? onSubmitted;

  @override
  State<_DirField> createState() => _DirFieldState();
}

class _DirFieldState extends State<_DirField> with _CommitsOnLeaving {
  @override
  String get stored => widget.dir;

  @override
  ValueChanged<String>? get onSubmitted => widget.onSubmitted;

  /// The server always runs out of some directory, so an empty box is a box
  /// somebody is halfway through emptying rather than an answer.
  @override
  bool accepts(String typed) => typed.isNotEmpty;

  @override
  Widget build(BuildContext context) => ArField(
    controller: controller,
    focusNode: focus,
    // No hint. [_NameField] shows the default it falls back to, which is
    // useful because a name can be left empty; a directory cannot, so the
    // field always holds one and a placeholder repeating it would be the same
    // string twice. The row's own hint says what changing it costs.
    fontSize: 12.5,
    background: Ar.neutral100,
    onSubmitted: submit,
  );
}

class _PortField extends StatefulWidget {
  const _PortField({required this.port, this.onSubmitted});

  final String port;
  final ValueChanged<String>? onSubmitted;

  @override
  State<_PortField> createState() => _PortFieldState();
}

class _PortFieldState extends State<_PortField> with _CommitsOnLeaving {
  @override
  String get stored => widget.port;

  @override
  ValueChanged<String>? get onSubmitted => widget.onSubmitted;

  /// The bounds are repeated from the handler on purpose: it answers an empty
  /// box with 8099, which is only the right answer to somebody who pressed
  /// Enter on an empty box.
  @override
  bool accepts(String typed) {
    final port = int.tryParse(typed);
    return port != null && port >= 1 && port <= 65535;
  }

  @override
  Widget build(BuildContext context) => ArField(
    controller: controller,
    focusNode: focus,
    background: Ar.neutral100,
    onSubmitted: submit,
  );
}

/// How often the console asks the running server for its counts.
///
/// Thirty seconds, not the two it used to be. The server computes its counts
/// at most once a minute (stats.go), so asking more often only re-reads the
/// same answer, and every action that changes something here refreshes at
/// once anyway.
const pollEvery = Duration(seconds: 30);

/// The console's periodic refresh, which runs only while the window can be
/// seen.
///
/// A minimised or hidden window has nobody reading it, and each tick is two
/// requests to the server and a walk of the data directory. Unfocused but
/// visible ([AppLifecycleState.inactive]) still polls: a console left open on
/// a second screen is being watched.
class Poll {
  Poll(this.tick, {this.every = pollEvery});

  final void Function() tick;
  final Duration every;
  Timer? _timer;

  /// Whether the periodic tick is running.
  bool get active => _timer != null;

  void start() {
    _timer?.cancel();
    _timer = Timer.periodic(every, (_) => tick());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// Follows the window: stops when it is hidden, and on coming back refreshes
  /// once at once, because what is on screen is as old as the time it was
  /// away.
  void lifecycle(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
      case AppLifecycleState.inactive:
        if (!active) {
          tick();
          start();
        }
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        stop();
    }
  }
}
