import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:url_launcher/url_launcher.dart';

import '../screens/addresses.dart';
import '../screens/api.dart';
import '../screens/console_view.dart';
import '../screens/device_dialogs.dart';
import '../screens/pairing_dialogs.dart';
import '../screens/settings_section.dart';
import '../screens/wipe_section.dart';
import 'config.dart';
import 'lan.dart';
import 'desktop_entry.dart';
import 'first_run.dart';
import 'updates.dart';
import 'second_launch.dart';
import 'server.dart';
import 'service.dart';
import 'service_cli.dart';
import 'system_service.dart';
import 'tray.dart';

/// Where the pairing button goes.
enum PairRoute { server, firstDeviceLocally, explainAdd }

/// Where the window's own server answers operator routes, or null while it
/// cannot: stopped, or without a certificate, over plain http, where those
/// routes are not served. `0.0.0.0` is where it binds, not where it is asked.
Uri? ownServerUri({
  required bool running,
  required String? fingerprint,
  required String addr,
}) => !running || fingerprint == null
    ? null
    : Uri.parse('https://${addr.replaceFirst('0.0.0.0', '127.0.0.1')}');

/// The web page's address as a person is to be given it, or null while there
/// is none: it answers only over TLS. Unlike [ownServerUri], `0.0.0.0` becomes
/// the first LAN address, so the copied address works from another machine.
/// A system service's [link] is where that page is, whatever this window binds.
String? webPageUrl({
  required String addr,
  required String? fingerprint,
  required List<String> lan,
  String? link,
}) {
  if (link != null) return '${link.replaceFirst(RegExp(r'/+$'), '')}/';
  if (fingerprint == null) return null;
  final (host, port) = splitBind(addr);
  final shown = host == '0.0.0.0' ? (lan.firstOrNull ?? '127.0.0.1') : host;
  return 'https://$shown:$port/';
}

/// Delete synced data for whichever server the window shows: the system
/// service's link when there is one, else its own. Nothing when neither can be
/// asked.
Widget? wipeFooter({
  ServerApi? system,
  ServerApi? own,
  required Future<void> Function() done,
}) => switch (system ?? own) {
  final api? => WipeSection(key: ObjectKey(api), api: api, done: done),
  null => null,
};

/// How many libraries the window believes there are. What the server reports
/// wins, even at zero. Over plain HTTP it reports nothing, and then a paired
/// device is proof enough of a library; without that, the last answer stands.
int knownLibraries({int? reported, required int devices, required int last}) =>
    reported ?? (devices > 0 && last < 1 ? 1 : last);

/// Who answers the pairing button. A server that is up and speaks https is
/// asked, because it knows whether a library exists, which the window's
/// device count does not: a library whose devices were all removed is still
/// one, and a second made beside it syncs nothing. With no server to ask, the
/// last known library count decides between making one here and explaining.
PairRoute pairRoute({
  required bool running,
  required String? fingerprint,
  required int libraries,
}) => running && fingerprint != null
    ? PairRoute.server
    : libraries > 0
    ? PairRoute.explainAdd
    : PairRoute.firstDeviceLocally;

/// The console: everything that has to talk to a process, a socket or systemd,
/// wrapped around the view that draws it.
class ConsoleScreen extends StatefulWidget {
  const ConsoleScreen({
    super.key,
    required this.dir,
    required this.configDir,
    required this.addr,
    this.httpFlag = false,
    this.chosen = true,
    this.client,
    this.environment,
    this.install = false,
    this.updateKey,
    this.window,
    this.server,
  });

  /// The server the window keeps, made here from [dir] and [addr] when null,
  /// which is everywhere but a test: one that has to say the server is up and
  /// answer for it without a process or a socket brings its own.
  final SyncServer? server;

  /// The window's own controls and its tray icon. Null in a test, which has
  /// neither a desktop to put an icon on nor a window to hide; the console
  /// then closes the way it did before there was a tray.
  final WindowControls? window;

  /// Whether the console was started with `--install` (card 1007): the menu
  /// question is answered yes without being asked, also after an earlier no,
  /// because the option is a newer and more explicit answer than that no.
  final bool install;

  /// The two things an update needs from outside this process: somewhere to
  /// fetch the image from, and an APPIMAGE to replace. Null everywhere but a
  /// test, which has neither a network nor a running AppImage and so supplies
  /// a stand-in for both.
  final http.Client? client;
  final Map<String, String>? environment;

  /// The key an update's checksum list must be signed with. Null everywhere
  /// but a test, which cannot sign with the real one and so brings its own.
  final List<int>? updateKey;

  /// Where the database is when the window opens. Mutable afterwards — see
  /// `_dir` in the state, which is what everything reads once somebody has
  /// chosen one.
  final String dir;

  /// Where the config file is. Never moves while the window is open: the
  /// server finds its settings from the flag, the environment or the default
  /// and never from the `dir` key it is about to read.
  final String configDir;

  /// False when nothing said where the library goes, which is the one
  /// condition the first-run question is asked on.
  final bool chosen;

  final String addr;

  /// Whether [addr] came from `--http` on this window's command line, which
  /// the server it starts is then handed too. See [SyncServer.httpFlag].
  final bool httpFlag;

  @override
  State<ConsoleScreen> createState() => _ConsoleScreenState();
}

class _ConsoleScreenState extends State<ConsoleScreen>
    with WidgetsBindingObserver {
  late SyncServer _server;
  late ConsoleState _state;
  late final _poll = Poll(() => unawaited(_refresh()));

  /// The early second look after a refresh that found the server running but
  /// not answering, see [_refresh].
  Timer? _soon;
  final List<StreamSubscription<ProcessSignal>> _signals = [];
  List<LanAddr> _lan = const [];
  String? _compose;

  /// Which of the two a unit would run. Held here as well as read off the
  /// unit, because the choice can be made before the switch that installs one
  /// is on — and the next poll would otherwise put it back.
  bool _docker = false;

  /// Whether opening this window starts the server. Held here as well as in
  /// the file so the switch answers at once rather than when the next poll
  /// rebuilds the state.
  bool _autostart = false;

  /// What the server calls itself. Empty means it has never been named, and
  /// PocketBase's own default — "Acme" — is what it answers with.
  String _name = '';

  /// Where the database is, now. Not `widget.dir`: choosing a directory in the
  /// window has to take effect without restarting the console, and a final
  /// field cannot.
  late String _dir;

  /// Whether the tray icon is up, which makes the close button hide the
  /// window rather than end the console.
  bool _tray = false;

  /// An old unit being rewritten by the `service` command, which an
  /// unattended start waits for rather than racing it.
  Future<void> _migrated = Future.value();

  /// Whether a system service runs the server, asked once at launch, which an
  /// unattended start waits for: the window must not start into its port.
  Future<void> _systemChecked = Future.value();

  /// The system service's settings, asked over its link. Rebuilt when the
  /// link changes, because the section keeps the api it was built with.
  ServerApi? _systemApi;
  IOClient? _systemClient;

  /// The window's own server, asked with its operator token, for the settings
  /// and Delete synced data. Rebuilt when the address, the password or whether
  /// it runs changes, because the sections keep the api they were built with.
  ServerApi? _ownApi;
  IOClient? _ownClient;
  (Uri, String, String?)? _ownKey;

  /// Polls in a row on which the system service ran and its link did not
  /// answer, and whether the window has already offered to connect again.
  int _systemSilent = 0;
  bool _relinkOffered = false;

  /// Every device row the server last reported, unused codes included; see
  /// [_refresh]. Not the paired count the state shows.
  int _deviceRows = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _dir = widget.dir;

    // Read before anything is drawn, so the switch is not off for a frame on
    // a machine where it has been on for months.
    final wantsAuto = readConfig(_dir)['autoUpdate'] == true;

    final exe = serverBinary();
    final cli = exe == null ? null : ServiceCli(exe);

    // A unit a console before 3.4 wrote carries the address, the library and
    // both tokens itself, and runs no config file. Its settings go into the
    // file now — before the tokens are read below, so the window holds what
    // the running server holds — and the `service` command writes the unit
    // afresh. On every launch that finds one, including one that only
    // attaches to a server already running: waiting for a start or a switch
    // would leave the tokens in a unit for as long as nobody touched either.
    final unit = installedUnit();
    if (oldUnit(unit)) {
      _migrated = _migrate(unit, exe, cli)
          // The command may have made the tokens; see [migrateOldUnit].
          .then<void>((tokens) => _server.tokens = tokens)
          .catchError((Object e) => _fail(e))
          .then((_) => _refresh());
    }

    // A service installed on an earlier run owns the server, and its address
    // and tokens are on disk. Both are read back rather than starting from
    // this console's defaults: a fresh token would leave the pane reporting
    // zero devices against a server full of them, which reads exactly like a
    // server nobody has paired with. A token in the config file beats both —
    // see [resolveTokens] — and every start writes what it holds there.
    final installed = serviceInstalled() ? serviceBindIn(unit) : '';
    if (serviceInstalled()) {
      // A unit an older console wrote is readable by everybody on the machine
      // and holds the tokens. Narrowed on sight rather than at the next
      // rewrite, which may never come. Card 716.
      unawaited(narrow(unitPath()).catchError((Object e) => _fail(e)));
    }

    _server =
        widget.server ??
        SyncServer(
          exe: exe,
          dir: _dir,
          configDir: widget.configDir,
          httpFlag: widget.httpFlag,
          tokens: resolveTokens(readConfig(widget.configDir), unit),
          addr: installed.isEmpty ? widget.addr : installed,
          cli: cli,
        );
    // The container unit is a systemd one, so Linux only.
    _compose = exe == null || !Platform.isLinux ? null : composeFile(exe, _dir);
    _docker = serviceDocker();
    _name = (readConfig(widget.configDir)['name'] as String?) ?? '';
    _autostart = readConfig(widget.configDir)['autostart'] == true;

    _state = ConsoleState(
      dir: _dir,
      addr: _server.addr,
      hosts: bindHosts(splitBind(_server.addr).$1, const []),
      linux: Platform.isLinux,
      serverBinary: exe,
      managed: _server.managed,
      atLogin: _server.managed,
      autostart: _autostart,
      docker: _docker,
      compose: _compose != null,
      updatable: _updatable,
      autoUpdate: wantsAuto,
      password: _server.tokens.operator,
    );

    // After the first frame, because a dialog needs a Navigator and there is
    // none until this widget is in a tree.
    if (!widget.chosen) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _askWhereToPutIt());
    } else {
      // One question at a time, and where the library goes is the more
      // important of the two: somebody answering that should not be handed a
      // second dialog on top of the first.
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        await _offerTheMenu();
        await _offerToRepoint();
      });
    }

    // Opening the window is a start, when the file says so. Off unless it
    // does, and never a stop — a window opening is no reason to take down a
    // server somebody left running. After the first frame, and after the
    // first-run questions above, so a dialog asking where the library goes is
    // not answered by a server starting on the old directory underneath it.
    if (_autostart) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => unawaited(_startUnasked()),
      );
    }

    // Being told to go away, as distinct from being asked. See
    // [_stopWhatWeStarted]: this is the half of the same shutdown that
    // [didRequestAppExit] never hears about, because Flutter only reports a
    // graceful quit and `kill`, a logout and a session ending are not one.
    //
    // Watching a signal takes over from dying of it, so each of these has to
    // leave through exit itself once the child is down. Not on Windows, where
    // sigterm cannot be watched at all and a window is closed rather than
    // signalled.
    if (!Platform.isWindows) {
      for (final signal in [ProcessSignal.sigterm, ProcessSignal.sigint]) {
        _signals.add(
          signal.watch().listen((_) async {
            await _stopWhatWeStarted();
            exit(0);
          }),
        );
      }
    }

    // Another console started while this one runs is handed to this one by
    // the runner (card 1007). Only the Linux runner sends anything; elsewhere
    // the channel stays silent.
    listenForLaunches(_anotherCopyStarted);

    if (widget.window case final window?) {
      unawaited(
        window
            .keepInTray(
              onOpen: window.bringBack,
              onQuit: _quit,
              // Hidden, not closed: the process stays and with it the
              // server, which ends with this process and not with the window.
              onClose: window.hide,
            )
            .then((up) {
              if (!up || !mounted) return;
              setState(() {
                _tray = true;
                _state = _state.withTray(true);
              });
            }),
      );
    }

    _systemChecked = _checkSystem();

    unawaited(_refresh());
    _poll.start();

    // Once on launch and then daily, and only when it was switched on. A
    // server runs on a machine nobody looks at, so an update that waits to
    // be asked for is an update that never happens.
    if (wantsAuto && _updatable) {
      _autoUpdateTimer = Timer.periodic(_autoUpdateEvery, (_) => _autoUpdate());
      unawaited(_autoUpdate());
    }
  }

  @override
  void dispose() {
    _systemClient?.close();
    _ownClient?.close();
    _poll.stop();
    _soon?.cancel();
    _autoUpdateTimer?.cancel();
    for (final signal in _signals) {
      unawaited(signal.cancel());
    }
    launchChannel.setMethodCallHandler(null);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// The console going away stops the server it started.
  ///
  /// Leaving a child running with nothing supervising it means the next Start
  /// finds the port taken and no way from here to see why. That is not
  /// hypothetical: one was found still serving two days after its window had
  /// gone, re-parented and answering, while a second console beside it read
  /// zero of everything. A service is left alone: being left running is the
  /// entire point of having installed one.
  ///
  /// Three roads lead here, and the third is not in this file. A window closed
  /// is [didRequestAppExit]; a `kill` or a session ending is the signals wired
  /// up in [initState]; a SIGKILL or a crash delivers nothing to anybody, and
  /// for that the child watches the pid it was given — see [supervisedArgv].
  Future<void> _stopWhatWeStarted() => _server.stopIfOwned();

  /// Quit in the tray's menu: the same shutdown as closing a window that has
  /// no tray to go to.
  Future<void> _quit() async {
    await _stopWhatWeStarted();
    widget.window?.quit();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      _poll.lifecycle(state);

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    await _stopWhatWeStarted();
    return AppExitResponse.exit;
  }

  /// A second launch, handed over by the runner (card 1007). The same file at
  /// the same version is this console started again, and the runner has
  /// already brought the window forward; anything else is asked about.
  ///
  /// Switching stops the server the way closing the window does, so a unit
  /// that owns the server leaves it running and only the console is
  /// replaced. The other console starts after this one has gone; see
  /// [restartInto].
  Future<void> _anotherCopyStarted(
    String path,
    String version,
    List<String> args,
  ) async {
    // First, and whatever is decided below: a window hidden in the tray is
    // not raised by the runner, and a question asked in it would go unseen.
    widget.window?.bringBack();
    final offer = offersSwitch(
      path: path,
      version: version,
      ownPath: ownLaunchPath(widget.environment),
      ownVersion: ownLaunchVersion,
    );
    if (!offer || !mounted) return;
    final wanted = await askAboutASwitch(context, version);
    if (!wanted || !mounted) return;
    await _stopWhatWeStarted();
    final refusal = await restartInto(path, args);
    // Only reached when the shell did not start: the other branch exits.
    if (refusal != null) _fail(refusal);
  }

  Future<void> _refresh() async {
    final lan = await lanAddrs();
    final running = await _server.running;
    final metrics = running ? await _server.metrics() : null;
    // Who is paired and what each has sent. Null when the server is down,
    // which leaves the last list on screen rather than blanking it — the
    // devices did not stop existing because the server stopped.
    final overview = running ? await _server.overview() : null;
    final libraries = running ? await _server.pairingState() : null;
    final devices = overview == null
        ? null
        : [
            for (final row in overview['devices'] as List<dynamic>? ?? const [])
              PairedDevice.fromJson(row as Map<String, dynamic>),
          ];

    if (!mounted) return;
    _ownFor(running);
    // Running but not answering is nearly always a server that has just
    // started and is not listening yet. Asked again only at the next poll, the
    // window would show the old counts for half a minute after Start.
    if (running && overview == null && _poll.active) {
      _soon ??= Timer(const Duration(seconds: 2), () {
        _soon = null;
        unawaited(_refresh());
      });
    }

    // A system service gives no metrics to this window, and its library is
    // not this window's directory: its counts are what its overview says.
    final counted = _server.system ? overview : null;

    // Running, and not answering at its link twice in a row: the address or
    // the password was changed in its own settings. Offered once a launch;
    // the second poll rather than the first, which may be a service starting.
    final link = _server.link;
    _systemSilent =
        _server.system && running && link != null && overview == null
        ? _systemSilent + 1
        : 0;
    if (_systemSilent >= 2 && !_relinkOffered) {
      _relinkOffered = true;
      unawaited(_askForLink(from: link!.address));
    }

    // Every row, an unused code included: it is still a row in a library, so
    // it still proves the library exists. What is shown is `pairedCount`, so
    // the last row count is kept apart from it rather than read back.
    final deviceRows = devices != null
        ? devices.length
        : metrics != null
        ? gauge(metrics, 'summareader_server_devices').round()
        : _deviceRows;
    // Only a device the server has heard from is paired. Without a live list
    // the rows are all there is to show.
    final pairedCount = devices != null
        ? devices.where((d) => d.paired).length
        : deviceRows;

    setState(() {
      _lan = lan;
      _deviceRows = deviceRows;
      _state = ConsoleState(
        dir: _dir,
        addr: _server.link?.authority ?? _server.addr,
        running: running,
        managed: _server.managed,
        system: _server.system,
        libraries: knownLibraries(
          reported: libraries,
          devices: deviceRows,
          last: _state.libraries,
        ),
        // The list is live and the metric up to a minute old, so the list wins.
        devices: pairedCount,
        entries: metrics != null
            ? gauge(metrics, 'summareader_server_log_entries').round()
            : counted != null
            ? (counted['entries'] as num?)?.toInt() ?? 0
            : _state.entries,
        bytes: _server.system
            ? (counted?['bytes'] as num?)?.toInt() ?? _state.bytes
            : dirSize(_dir),
        statsAt: overview == null
            ? _state.statsAt
            : DateTime.tryParse(overview['computed_at'] as String? ?? ''),
        paired: devices ?? _state.paired,
        libraryRows: overview == null
            ? _state.libraryRows
            : ServerLibrary.listIn(overview),
        hosts: bindHosts(splitBind(_server.addr).$1, lan),
        linux: Platform.isLinux,
        name: _name,
        serverBinary: _server.exe,
        atLogin: _server.managed,
        autostart: _autostart,
        // The unit is the truth once there is one; before that, whatever was
        // picked here.
        docker: serviceInstalled() ? serviceDocker() : _docker,
        compose: _compose != null,
        error: _state.error,
        // Rebuilt here on every poll, so anything left out of this list is
        // a thing that shows at launch and disappears. Check for updates did
        // exactly that, and a download's progress line would do it twice a
        // second.
        updatable: _updatable,
        updateOffer: _state.updateOffer,
        updateSaid: _state.updateSaid,
        // Carried like the other two, and for the reason above: left out, the
        // line saying the update is in place survived the tick and the button
        // that acts on it did not.
        updateInstalled: _state.updateInstalled,
        fingerprint: _server.fingerprint,
        password: _server.tokens.operator,
        tray: _tray,
      );
    });
  }

  /// Reports what went wrong in the window rather than in a box that has to be
  /// dismissed: this polls and a modal stack of five
  /// identical errors is not a report, it is an obstacle.
  void _fail(Object error) {
    if (!mounted) return;
    setState(() => _state = _state.withError(error.toString()));
  }

  /// Asks whether a system service runs the server, and when one does, makes
  /// this window its remote control. A link the window does not have is asked
  /// for once, as a dialog.
  Future<void> _checkSystem() async {
    final cli = _server.cli;
    if (cli == null || !systemServiceOnDisk()) return;
    try {
      if (!(await cli.status(system: true)).installed) return;
    } on Object {
      // A binary from before system services, or one that could not say:
      // nothing here is a system service's, as far as anybody can tell.
      return;
    }
    if (!mounted) return;
    _manageSystem(readSystemLink(widget.configDir));
    if (_server.link == null) await _askForLink();
  }

  Future<void> _askForLink({String? from}) async {
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    final link = from == null
        ? await askForSystemLink(context)
        : await askForSystemLink(context, from: from);
    if (link == null || !mounted) return;
    try {
      saveSystemLink(widget.configDir, link);
    } on Object catch (error) {
      _fail(error);
    }
    _manageSystem(link);
  }

  void _ownFor(bool running) {
    final uri = _server.system
        ? null
        : ownServerUri(
            running: running,
            fingerprint: _server.fingerprint,
            addr: _server.addr,
          );
    final key = uri == null
        ? null
        : (uri, _server.tokens.operator, _server.fingerprint);
    if (key == _ownKey) return;
    _ownClient?.close();
    _ownKey = key;
    if (key == null) {
      _ownClient = null;
      _ownApi = null;
      return;
    }
    final client = IOClient(pinnedClient(_server.fingerprint));
    _ownClient = client;
    _ownApi = ServerApi(client, key.$1, key.$2);
  }

  /// Makes this window the system service's remote control at [link], or
  /// with [system] false, the keeper of its own server again.
  void _manageSystem(SystemLink? link, {bool system = true}) {
    _systemClient?.close();
    final client = system && link != null
        ? IOClient(pinnedClient(link.fingerprint))
        : null;
    _server
      ..system = system
      ..link = client == null ? null : link;
    _systemClient = client;
    _systemApi = client == null
        ? null
        : ServerApi(client, Uri.parse(link!.address), link.password);
    unawaited(_refresh());
  }

  /// A password the system service no longer answers to: the link is
  /// forgotten and asked for again.
  void _systemRefused() {
    forgetSystemLink(widget.configDir);
    _manageSystem(null);
    unawaited(_askForLink());
  }

  /// Installs the system service, from the dialog's answers.
  ///
  /// The window's own server lets go first, a child or a user service: the
  /// service takes the port, and a library is copied only from a server that
  /// has stopped writing it. A user service is removed once the system one
  /// runs, or it would come back at the next login into a port that is taken.
  Future<void> _installSystem() async {
    final exe = _server.exe;
    if (exe == null) return;
    final answer = await askToInstallSystemService(context);
    if (answer == null || !mounted) return;
    try {
      await _server.stop();
      final link = await installSystemService(
        exe: exe,
        configDir: widget.configDir,
        http: answer.http,
        copyFrom: answer.copy ? _dir : null,
      );
      if (_server.managed) await uninstallService(_server.cli);
      _manageSystem(link);
      if (mounted) setState(() => _state = _state.withError(null));
      if (mounted) await showSystemPassword(context, link);
    } on Object catch (error) {
      _fail(error);
    }
    await _refresh();
  }

  Future<void> _uninstallSystem() async {
    final exe = _server.exe;
    if (exe == null) return;
    try {
      await uninstallSystemService(exe: exe, configDir: widget.configDir);
      _manageSystem(null, system: false);
      if (mounted) setState(() => _state = _state.withError(null));
    } on Object catch (error) {
      _fail(error);
    }
    await _refresh();
  }

  /// The server binary a service runs, which is the `--exe` handed to the
  /// `service` command. From an AppImage, one outside the image. Card 1011.
  String? _unitExe(String? console) => unitServer(
    console: console,
    unit: installedUnit(),
    image: _updatable,
    outside: [
      ?serverOnPath(),
      '${Platform.environment['HOME']}/.local/bin/summareader-sync',
    ],
  );

  static final _noneOutside = Exception(
    'No summareader-sync outside this AppImage for the service to run. '
    'Install it with scripts/install.sh, which puts it in ~/.local/bin.',
  );

  /// See initState. [console] is the binary the command is run from, [cli].
  ///
  /// Everything up to [migrateOldUnit]'s file write runs before this first
  /// awaits, so the file holds the unit's tokens by the time initState reads
  /// them; only the command itself is waited for.
  Future<Tokens> _migrate(String unit, String? console, ServiceCli? cli) async {
    final exe = _unitExe(console);
    if (cli == null || exe == null) {
      throw cli == null
          ? Exception(
              'The service runs an older unit, and there is no '
              'summareader-sync binary here to rewrite it with.',
            )
          : _noneOutside;
    }
    return migrateOldUnit(
      unit,
      configDir: widget.configDir,
      exe: exe,
      cli: cli,
    );
  }

  ServiceConfig _serviceConfig({String? addr, bool? docker}) {
    final compose = (docker ?? _docker) ? _compose : null;
    final exe = _unitExe(_server.exe);
    // A container unit names no binary, so only the native one needs it.
    if (exe == null && compose == null && _updatable) throw _noneOutside;
    return ServiceConfig(
      exe: exe ?? '',
      addr: addr ?? _server.addr,
      dir: _dir,
      configDir: widget.configDir,
      tokens: _server.tokens,
      compose: compose,
      uid: _uid(),
      gid: _gid(),
    );
  }

  Future<void> _toggle() async {
    if (_server.system) return;
    try {
      if (await _server.running) {
        await _server.stop();
      } else {
        // Asked here as well as on the unattended path, and for the reason
        // [startRefusal] gives: `running` cannot see a server this console did
        // not start, and starting beside one is a child that cannot bind.
        final refusal = await startRefusal(
          addr: _server.addr,
          healthy: _server.healthy,
          systemAnswers: () =>
              systemAnswers(readSystemLink(widget.configDir), _server.addr),
        );
        if (refusal != null) {
          _fail(refusal);
          await _refresh();
          return;
        }
        await _server.start();
      }
      if (mounted) setState(() => _state = _state.withError(null));
    } on Object catch (error) {
      _fail(error);
    }
    await _refresh();
  }

  /// The start nobody pressed.
  ///
  /// Whether it may start at all is [autostart]'s question, which is why the
  /// prerequisites and the already-running check live there rather than here:
  /// a window is the part of a program a test cannot look at.
  Future<void> _startUnasked() async {
    await _migrated;
    await _systemChecked;
    // The system starts a system service, at boot.
    if (_server.system) return;
    try {
      final refusal = await autostart(
        exe: _server.exe,
        dir: _dir,
        addr: _server.addr,
        managed: _server.managed,
        // Never a second copy. `running` knows only about a unit or this
        // console's own child, so a server another console left up is found by
        // asking the address itself.
        alreadyUp: () async =>
            await _server.running ||
            await _server.healthy() ||
            await systemAnswers(readSystemLink(widget.configDir), _server.addr),
        start: _server.start,
      );
      if (refusal != null) _fail(refusal);
    } on Object catch (error) {
      _fail(error);
    }
    await _refresh();
  }

  /// Whether opening this window is by itself enough to start the server.
  ///
  /// Written and nothing else. What it governs happens at the next launch, and
  /// starting the server because somebody turned the switch on would be one
  /// control doing two things.
  void _setAutostart(bool on) {
    try {
      saveConfig(widget.configDir, {'autostart': on});
      setState(() {
        _autostart = on;
        _state = _state.withAutostart(on);
      });
    } on Object catch (error) {
      _fail(error);
    }
  }

  /// Rebinding is a restart, because a listening socket cannot be moved. The
  /// address is written to the config file, and the service is installed
  /// again when there is one — a container's unit carries the address itself,
  /// so writing the file alone would bring it back on the old one at the next
  /// login, with nothing said.
  /// Renames the server.
  ///
  /// Display only — the identity `/instance` answers with is generated and
  /// stored, so two servers may be called the same thing without a device
  /// mistaking one for the other. That was not true while the name *was* the
  /// identity and every install answered "Acme".
  ///
  /// Applied at bootstrap, so the server is restarted to pick it up — the
  /// same dance a bind address change already does, and for the same reason.
  Future<void> _rename(String next) async {
    final wanted = next.trim();
    if (wanted == _name) return;
    try {
      final wasRunning = await _server.running;
      await _server.stop();
      setState(() => _name = wanted);
      saveConfig(widget.configDir, {'name': wanted.isEmpty ? null : wanted});
      if (_server.managed) {
        await installService(_serviceConfig(), _server.cli);
      } else if (wasRunning) {
        await _server.start();
      }
    } on Object catch (error) {
      _fail(error);
    }
    await _refresh();
  }

  /// Points the server at another directory.
  ///
  /// A restart, because a database cannot be swapped under a running process.
  /// The key is written to the config file at the *default* location — where
  /// the server looks for it — and the database goes wherever the key says.
  /// The file does not move with it; that is the rule that stops a `dir`
  /// pointing anywhere from making the file that holds it unfindable.
  ///
  /// Config first, then the service, in that order: installed again from the
  /// file, so a Linux unit's `ReadWritePaths` moves with the library, or
  /// systemd's hardening refuses the new path and the server fails at the
  /// next login in a log nobody has open.
  ///
  /// **Nothing is copied and nothing is deleted.** An empty directory is a new
  /// library that no paired device knows about, which is a thing somebody may
  /// genuinely want; moving an existing one is `mv` and a decision, not a side
  /// effect of typing in a field.
  /// Asks GitHub whether there is a newer release, and takes it.
  ///
  /// Both halves report through the error line the rest of this screen uses,
  /// so a forty-megabyte download with no sign of life does not read as a
  /// window that has hung.
  /// Asks GitHub what the newest release is. Finding one does not install it.
  ///
  /// Replacing the program somebody is running is the one control on this page
  /// that changes this program, and it used to happen because they pressed
  /// "check". Now it is a sentence and two buttons.
  Future<void> _checkUpdates() async {
    setState(() {
      _state = _state.withUpdate(
        offer: null,
        said: 'Checking for a newer release…',
      );
    });
    try {
      final found = await const GitHubUpdates().newer();
      if (!mounted) return;
      setState(() {
        _state = _state.withUpdate(
          offer: found,
          said: found == null ? 'This is the newest release.' : null,
        );
      });
    } on Object catch (error) {
      if (mounted) {
        setState(() => _state = _state.withUpdate(offer: null, said: '$error'));
      }
    }
  }

  /// Fetches the accepted release and puts it where this image is.
  ///
  /// The progress line is the point: forty megabytes over a slow connection is
  /// a minute of a window that would otherwise look as though it had stopped.
  Future<void> _downloadUpdate(Release release) async {
    setState(() {
      _state = _state.withUpdate(
        offer: null,
        said: 'Downloading ${release.version}…',
      );
    });
    // Redrawn on a whole percent rather than on every chunk: a setState per
    // eight kilobytes is thousands of frames to move a number that has not
    // changed.
    var shown = -1;
    try {
      final refusal = await replaceRunningImage(
        release,
        client: widget.client,
        environment: widget.environment,
        publicKey: widget.updateKey,
        onProgress: (received, total) {
          if (!mounted || total == null || total <= 0) return;
          final percent = (received * 100 ~/ total).clamp(0, 100);
          if (percent == shown) return;
          shown = percent;
          setState(() {
            _state = _state.withUpdate(
              offer: null,
              said: 'Downloading… $percent%',
            );
          });
        },
      );
      // The filename carries the version and the swap wrote the new program
      // into the old path, so without this last month's number sits in the
      // name of this month's program — and the menu entry names it.
      final now = refusal == null
          ? await nameForVersion(
              runningImage(widget.environment)!,
              release.version,
              environment: widget.environment,
            )
          : null;
      if (!mounted) return;
      setState(() {
        _state = _state.withUpdate(
          offer: null,
          said:
              refusal ?? '${release.version} is in place — restart to use it.',
          installed: now,
        );
      });
    } on Object catch (error) {
      if (mounted) _fail(error);
    }
  }

  /// How often the automatic check asks, once it has asked on launch.
  ///
  /// Daily rather than hourly: a release is not a thing that happens between
  /// breakfast and lunch, and a console that polls GitHub all day is a window
  /// talking to the network for no reason.
  static const _autoUpdateEvery = Duration(hours: 24);

  Timer? _autoUpdateTimer;

  /// Looks for a release and installs what it finds, without being asked.
  ///
  /// **Downloaded now, applied next launch.** `replaceRunningImage` renames
  /// the new file over the old one and the kernel holds the running inode, so
  /// nothing on screen and nothing being served is interrupted — the console
  /// simply says a new version is in place, and *Restart now* is there when
  /// somebody wants it.
  ///
  /// **The server is not restarted.** It is answering other devices, and a
  /// restart on a machine nobody is watching drops whatever is in flight.
  Future<void> _autoUpdate() async {
    if (!_state.autoUpdate || !_updatable) return;
    try {
      final found = await const GitHubUpdates().newer();
      if (found == null || !mounted) return;
      await _downloadUpdate(found);
    } on Object {
      // A machine with no network is the ordinary case for this, not a
      // failure worth putting on the screen: nobody asked, so nobody is
      // waiting for an answer. The manual button still reports everything.
    }
  }

  Future<void> _setAutoUpdate(bool on) async {
    setState(() => _state = _state.withAutoUpdate(on));
    saveConfig(_dir, {'autoUpdate': on});
    _autoUpdateTimer?.cancel();
    if (!on) return;
    _autoUpdateTimer = Timer.periodic(_autoUpdateEvery, (_) => _autoUpdate());
    await _autoUpdate();
  }

  /// Whether this is an AppImage: the one form that is a single file this
  /// program owns, so replacing it and registering it are things it can
  /// honestly offer to do. A tarball or a `flutter run` shows neither.
  bool get _updatable => runningImage(widget.environment) != null;

  /// Puts the console in the applications menu, or takes it out.
  ///
  /// The answer is written down either way, which is what makes the question
  /// on a first run a question asked once rather than every launch.
  Future<void> _setInMenu(bool wanted) async {
    final env = widget.environment;
    final image = runningImage(env);
    if (image == null) return;
    try {
      // Moved somewhere it can stay before the entry names it. The entry
      // holds an absolute path, and until this it named wherever the file
      // happened to be when the question was answered — usually a downloads
      // folder, which people empty.
      final kept = wanted ? await keepImage(image, environment: env) : image;
      final refusal = wanted
          ? await addToMenu(kept, environment: env)
          : await removeFromMenu(environment: env);
      saveConfig(widget.configDir, {'in_menu': wanted});
      if (!mounted) return;
      setState(() {
        if (refusal != null) _state = _state.withError(refusal);
      });
    } on Object catch (error) {
      _fail(error);
    }
    await _refresh();
  }

  /// Offers to repoint a menu entry that names somewhere else.
  ///
  /// Somebody moved the file by hand, or is running a second copy. The entry
  /// still names the old path, so the icon in their launcher starts nothing —
  /// and this is the only moment anything can notice, because the program that
  /// would have complained is the one that is not there.
  Future<void> _offerToRepoint() async {
    final env = widget.environment;
    if (!mounted || !menuIsStale(env)) return;

    final image = runningImage(env);
    if (image == null) return;
    final named = menuTarget(env) ?? '';
    // Named before the question is asked, because the dialog says what the
    // button will do and deleting somebody's file is the part of that worth
    // saying out loud.
    final replacing =
        supersedes(
          named,
          '${applicationsDir(env)}/${image.split('/').last}',
          environment: env,
        )
        ? named.split('/').last
        : null;

    // `--install` is the yes, given before the question (card 1007).
    final wanted =
        widget.install ||
        await askAboutARepoint(context, named, image, replacing: replacing);
    if (!mounted || !wanted) return;
    await _setInMenu(true);
    // The entry now names where the image was kept, which is the one file
    // this must never delete.
    await removeSuperseded(named, menuTarget(env) ?? '', environment: env);
  }

  /// Offers the menu once, on a first run that is an AppImage.
  ///
  /// Only when the key is absent: a stored `false` is somebody having said no,
  /// and asking again would make "once" mean "every launch until you give in".
  ///
  /// `--install` answers yes without asking, and also overrides a stored no
  /// (card 1007). Already in the menu, it does nothing here; a stale entry is
  /// [_offerToRepoint]'s.
  Future<void> _offerTheMenu() async {
    final env = widget.environment;
    if (!mounted || runningImage(env) == null) return;
    if (isInMenu(env)) return;
    if (!widget.install && readConfig(widget.configDir)['in_menu'] is bool) {
      return;
    }

    final wanted = widget.install || await askAboutTheMenu(context);
    if (!mounted) return;
    if (wanted) {
      await _setInMenu(true);
    } else {
      saveConfig(widget.configDir, {'in_menu': false});
    }
  }

  /// The first-run question, asked once and then never again.
  ///
  /// Writing the key is what makes it once: `resolveDirs` reports `chosen` on
  /// the next launch and this is not called. Dismissing without answering
  /// leaves the default in place and asks again, which is right — the question
  /// is "where", and no answer is not an answer.
  Future<void> _askWhereToPutIt() async {
    if (!mounted) return;
    final wanted = await askWhereTheLibraryGoes(context, _dir);
    if (wanted == null || !mounted) return;

    // Asked before anything is written, because the answer decides what is
    // written. A directory that already holds a database is almost always the
    // one that was meant — a reinstall, or a service that has been filling it
    // — so this only comes up at all when there is something to lose.
    if (holdsALibrary(wanted)) {
      await askAboutWhatIsAlreadyThere(context, wanted);
      if (!mounted) return;
    }

    if (wanted == _dir) {
      // The default, accepted. Still written down: it is the difference
      // between "nobody has said" and "this was agreed to", and without it the
      // question comes back on every launch.
      saveConfig(widget.configDir, {'dir': wanted});
      await _refresh();
      return;
    }
    // Not asked about: the first-run question *is* the question, and a
    // confirmation behind it would be asking the same thing twice with the
    // second one sounding like a warning.
    await _relocate(wanted, confirm: false);
  }

  /// Points the server at another directory, having asked first.
  ///
  /// The question belongs here rather than to the field, because this is the
  /// one place an attempt to change the directory actually arrives — typed and
  /// submitted, or chosen however a caller chose it. A field that commits when
  /// focus leaves would otherwise raise it for somebody who clicked elsewhere,
  /// and the unchanged-path return above means it is never raised for a path
  /// that is already the one in use.
  Future<void> _relocate(String next, {bool confirm = true}) async {
    final wanted = next.trim();
    if (wanted.isEmpty || wanted == _dir) return;
    if (confirm) {
      final agreed = await askAboutChangingTheDirectory(context, _dir, wanted);
      if (!agreed || !mounted) return;
    }
    try {
      final wasRunning = await _server.running;
      await _server.stop();

      saveConfig(widget.configDir, {'dir': wanted});
      setState(() {
        _dir = wanted;
        _server =
            SyncServer(
                exe: _server.exe,
                dir: wanted,
                configDir: widget.configDir,
                httpFlag: widget.httpFlag,
                tokens: _server.tokens,
                addr: _server.addr,
                cli: _server.cli,
              )
              ..service = _server.service
              ..system = _server.system
              ..link = _server.link;
        _compose = _server.exe == null || !Platform.isLinux
            ? null
            : composeFile(_server.exe!, wanted);
      });

      if (_server.managed) {
        await installService(_serviceConfig(), _server.cli);
      } else if (wasRunning) {
        await _server.start();
      }
    } on Object catch (error) {
      _fail(error);
    }
    await _refresh();
  }

  Future<void> _rebind(String next) async {
    if (next == _server.addr) return;
    try {
      final wasRunning = await _server.running;
      await _server.stop();
      _server.addr = next;
      saveConfig(widget.configDir, {'http': next});
      if (_server.managed) {
        await installService(_serviceConfig(addr: next), _server.cli);
      } else if (wasRunning) {
        await _server.start();
      }
    } on Object catch (error) {
      _fail(error);
    }
    await _refresh();
  }

  Future<void> _setAtLogin(bool on) async {
    try {
      if (on) {
        // The console's own child lets go first: installing enables and starts
        // the unit, and the port and the database can only have one owner.
        await _server.stop();
        await installService(_serviceConfig(), _server.cli);
      } else {
        await uninstallService(_server.cli);
      }
    } on Object catch (error) {
      _fail(error);
    }
    await _refresh();
  }

  /// Switching between binary and container is the same install with a
  /// different ExecStart. Only meaningful once the switch above is on.
  Future<void> _setRunAs(bool docker) async {
    _docker = docker;
    setState(() => _state = _state.withDocker(docker));
    if (!_server.managed) return;
    try {
      await installService(_serviceConfig(docker: docker), _server.cli);
    } on Object catch (error) {
      _fail(error);
    }
    await _refresh();
  }

  /// A new web page password. The server answers to it once it has
  /// restarted, so a server this window runs is restarted at once — the
  /// child, or the user service. A container's unit carries the tokens, so
  /// it is rewritten first; any other service runs the config file.
  Future<void> _changePassword() async {
    try {
      await changePassword(
        _server,
        running: await _server.running,
        systemService: _server.system,
        restart: () async {
          if (serviceDocker()) {
            await installService(_serviceConfig(), _server.cli);
          }
          await _server.stop();
          await _server.start();
        },
      );
      if (mounted) setState(() => _state = _state.withError(null));
    } on Object catch (error) {
      _fail(error);
    }
    await _refresh();
  }

  Future<void> _pair() async {
    if (_server.system) return _pairOnServer();
    switch (pairRoute(
      running: await _server.running,
      fingerprint: _server.fingerprint,
      libraries: _state.libraries,
    )) {
      case PairRoute.server:
        return _pairOnServer();
      case PairRoute.explainAdd:
        // A code rather than a curl line to copy. It carries no key — the
        // server has never held one — so the dialog says which case it is for.
        final device = await _server.enrol('A new device');
        if (!mounted) return;
        if (device == null) {
          await showAddDevice(
            context,
            _state.devices,
            _server.addr,
            _lan,
            secure: _server.fingerprint != null,
          );
          return;
        }
        await showDeviceCode(
          context,
          device,
          _server.addr,
          _lan,
          fingerprint: _server.fingerprint,
        );
        await _refresh();
        return;
      case PairRoute.firstDeviceLocally:
        break;
    }
    try {
      final device = await runFirstDevice(_server);
      if (!mounted) return;
      await showFirstDeviceToken(
        context,
        device,
        _server.addr,
        _lan,
        fingerprint: _server.fingerprint,
      );
    } on Object catch (error) {
      _fail(error);
    }
    await _refresh();
  }

  /// A code the server draws, as its web page asks for one: it makes
  /// the library when there is none yet.
  Future<void> _pairOnServer() async {
    final (status, body) = await _server.pairing();
    if (!mounted) return;
    String? token;
    try {
      if (body?['payload'] case final String payload) {
        token = switch (jsonDecode(payload)) {
          {'device_token': final String token} => token,
          _ => null,
        };
      }
    } on FormatException {
      // Said below, as a code that could not be read.
    }
    if (body == null || token == null) {
      _fail(body?['error'] ?? 'The server said $status.');
      return;
    }
    // The window's own server is drawn from where it binds, as every code of
    // its own has been. A system service's is drawn from where the service
    // binds rather than from the loopback address the window asked it on,
    // which no phone can reach; its own settings say where that is.
    var addr = _server.addr;
    var lan = _lan;
    var fingerprint = _server.fingerprint;
    if (_server.link case final link?) {
      final settings = await _systemApi?.config();
      if (!mounted) return;
      final bind =
          settings?.settings
                  .where((row) => row.key == 'http')
                  .firstOrNull
                  ?.value
              as String? ??
          '0.0.0.0:${Uri.parse(link.address).port}';
      final code = systemCodeHosts(bind, _lan);
      addr = code.addr;
      lan = code.lan;
      fingerprint = link.fingerprint.isEmpty ? null : link.fingerprint;
    }
    final device = FirstDevice(accountId: '', deviceId: '', token: token);
    await (body['first'] == true ? showFirstDeviceToken : showDeviceCode)(
      context,
      device,
      addr,
      lan,
      fingerprint: fingerprint,
    );
    await _refresh();
  }

  Future<void> _renameDevice(PairedDevice device) => askRename(
    context,
    device,
    rename: (label) => _server.rename(device.id, label),
    done: _refresh,
  );

  Future<void> _revokeDevice(PairedDevice device) => askRevoke(
    context,
    device,
    revoke: () => _server.revoke(device.id),
    done: _refresh,
  );

  /// Lets a stopped device sync again. No question asked: it undoes something
  /// rather than doing something, and it takes one press to undo again.
  Future<void> _resumeDevice(PairedDevice device) async {
    await _server.resume(device.id);
    await _refresh();
  }

  Future<void> _removeDevice(PairedDevice device) => askRemove(
    context,
    device,
    remove: () => _server.remove(device.id),
    done: _refresh,
  );

  /// A Cancel unused codes in progress, during which another press is ignored.
  bool _cancelling = false;

  /// Forgets every code that was shown and never used, one by one through the
  /// route a single Forget uses. A failure is reported on the error line, once.
  ///
  /// The list is asked for afresh rather than taken from the screen, which can
  /// be half a minute old: a removal cannot be undone, and a phone that used
  /// its code since the last poll would lose its token.
  Future<void> _cancelUnused() async {
    if (_cancelling) return;
    _cancelling = true;
    String? failed;
    try {
      final overview = await _server.overview();
      if (overview == null) {
        failed = 'could not reach the server';
      } else {
        for (final row in overview['devices'] as List<dynamic>? ?? const []) {
          final device = PairedDevice.fromJson(row as Map<String, dynamic>);
          if (!device.unused) continue;
          // Every device is tried; the first failure is the one reported.
          final error = await _server.remove(device.id);
          failed ??= error;
        }
      }
    } finally {
      _cancelling = false;
    }
    if (!mounted) return;
    await _refresh();
    if (failed != null) _fail(failed);
  }

  String? get _webPage => !_state.running
      ? null
      : webPageUrl(
          addr: _server.addr,
          fingerprint: _server.fingerprint,
          lan: [for (final a in _lan) a.ip],
          link: _server.link?.address,
        );

  @override
  Widget build(BuildContext context) => ConsoleView(
    state: _state,
    onToggle: _toggle,
    onDashboard: () => launchUrl(
      Uri.parse(
        '${_server.link?.address ?? '${_server.fingerprint == null ? 'http' : 'https'}://${_server.addr}'}/_/',
      ),
    ),
    onPair: _pair,
    onBind: (host) => _rebind('$host:${splitBind(_server.addr).$2}'),
    onPort: (port) {
      final trimmed = port.trim();
      unawaited(
        _rebind(
          '${splitBind(_server.addr).$1}:${trimmed.isEmpty ? '8099' : trimmed}',
        ),
      );
    },
    onAtLogin: _setAtLogin,
    onAutostart: _setAutostart,
    onCopyPassword: () => copySecret(_server.tokens.operator),
    onChangePassword: _changePassword,
    onCopyWebPage: switch (_webPage) {
      final url? => () => Clipboard.setData(ClipboardData(text: url)),
      null => null,
    },
    onOpenWebPage: switch (_webPage) {
      final url? => () => launchUrl(Uri.parse(url)),
      null => null,
    },
    onInstallSystem: _server.exe == null ? null : _installSystem,
    onUninstallSystem: _server.exe == null ? null : _uninstallSystem,
    systemSettings: switch (_systemApi) {
      final api? => SettingsSection(
        key: ObjectKey(api),
        api: api,
        onUnauthorized: _systemRefused,
      ),
      null => null,
    },
    reachedExtra: switch (_ownApi) {
      final api? => SettingsSection(
        key: ObjectKey(api),
        api: api,
        // The window writes its own tokens, so a 401 is a hand-edited one:
        // there is no session to log out of.
        onUnauthorized: () {},
        omit: const {'http'},
      ),
      null => null,
    },
    footer: wipeFooter(system: _systemApi, own: _ownApi, done: _refresh),
    onRename: _renameDevice,
    onRevoke: _revokeDevice,
    onResume: _resumeDevice,
    onRemove: _removeDevice,
    onCancelUnused: _cancelUnused,
    onName: _rename,
    onDir: _relocate,
    onAutoUpdate: _setAutoUpdate,
    onCheckUpdates: _checkUpdates,
    onDownloadUpdate: _downloadUpdate,
    onDismissUpdate: () =>
        setState(() => _state = _state.withUpdate(offer: null, said: null)),
    // Never supplied until 2026-09-21, so *Restart now* was a button with no
    // callback: it drew, it was pressed, and nothing happened. `restartInto`
    // has been here and correct the whole time — it was simply never called
    // from this window, and the console this one shares its shape with calls
    // it from the equivalent place.
    onRestart: () async {
      final image = _state.updateInstalled;
      if (image == null) return;
      final refusal = await restartInto(image);
      // Only reached when the new program did not start: the other branch
      // replaces this process and does not return.
      if (refusal != null && mounted) {
        // `installed` again, deliberately: `withUpdate` replaces the whole
        // group rather than merging into it, so leaving it out would take the
        // button away at exactly the moment somebody wants to press it again.
        setState(
          () => _state = _state.withUpdate(
            offer: null,
            said: refusal,
            installed: image,
          ),
        );
      }
    },
    onRunAs: _setRunAs,
  );
}

/// The user and group the unit's container should run as. Not available on
/// Windows, where the container path does not exist either.
int _uid() => Platform.isLinux ? int.parse(_id('-u')) : 0;
int _gid() => Platform.isLinux ? int.parse(_id('-g')) : 0;

String _id(String flag) {
  final result = Process.runSync('id', [flag]);
  final value = (result.stdout as String).trim();
  return value.isEmpty ? '0' : value;
}
