import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../screens/api.dart';
import '../screens/addresses.dart' show splitBind;
import 'config.dart';
import 'service.dart';
import 'service_cli.dart';
import 'system_service.dart';

/// The server's certificate, beside its database. The server makes it on its
/// first start; see tls.go. Card 713.
const certFile = 'tls-cert.pem';

/// The SHA-256 of the certificate the server in [dir] serves, in lowercase
/// hex, or null when there is none yet.
///
/// Read from the file rather than learned from the server, because this
/// console runs on the same machine and the file is the ground truth: a
/// fingerprint taken off the network would be trusting the very connection
/// it exists to check. Null means a server that has never started, or one
/// from before certificates, and this console then speaks plain HTTP to it.
String? certificateFingerprint(String dir) {
  try {
    final pem = File('$dir/$certFile').readAsStringSync();
    final body = pem
        .split('\n')
        .where((line) => line.isNotEmpty && !line.startsWith('-----'))
        .join();
    return sha256.convert(base64.decode(body.trim())).toString();
  } on FileSystemException {
    return null;
  } on FormatException {
    return null;
  }
}

/// A client that accepts exactly the certificate whose fingerprint is
/// [fingerprint], and trusts no authority for anything else. Plain when there
/// is no fingerprint, for a server that predates certificates.
HttpClient pinnedClient(String? fingerprint) {
  final client = fingerprint == null
      ? HttpClient()
      : (HttpClient(context: SecurityContext(withTrustedRoots: false))
          ..badCertificateCallback = (cert, host, port) =>
              sha256.convert(cert.der).toString() == fingerprint);
  return client..connectionTimeout = const Duration(seconds: 2);
}

/// The server binary this console supervises.
///
/// Not this executable: the console is a Flutter window and the server is the
/// portable Go binary, which is the one thing that must not need a display or
/// a C toolchain to run. Looked for beside the console first, because that is
/// how the two are shipped together, and then on PATH.
///
/// Null when there is none, which the status line says out loud. A console
/// whose Start button does nothing, with no explanation, is worse than one
/// that admits it cannot find the server.
String? serverBinary() {
  final named = Platform.environment['SUMMAREADER_SYNC_BIN'];
  if (named != null && named.isNotEmpty && File(named).existsSync()) {
    return File(named).absolute.path;
  }

  final exe = Platform.isWindows ? 'summareader-sync.exe' : 'summareader-sync';
  final beside = File(Platform.resolvedExecutable).parent.path;
  for (final candidate in serverCandidates(beside, exe)) {
    final file = File(candidate);
    if (file.existsSync()) return file.absolute.path;
  }
  return serverOnPath();
}

/// Where [serverBinary] looks before PATH: beside the console in [beside],
/// and in the folder above it.
///
/// The working folder only in a debug build, where it is a checkout with a
/// fresh `dist/` in it. Anywhere else it is whatever folder the console
/// happened to be started from, and the binary found there is handed both
/// tokens. Card 1033.
List<String> serverCandidates(
  String beside,
  String exe, {
  bool debug = kDebugMode,
}) => [
  '$beside/$exe',
  '$beside/../$exe',
  if (debug) ...['./$exe', './dist/$exe'],
];

/// The server binary on PATH, or null. Never inside an AppImage's mount,
/// because the image's AppRun leaves PATH as it found it.
String? serverOnPath() {
  final exe = Platform.isWindows ? 'summareader-sync.exe' : 'summareader-sync';
  final which = Platform.isWindows ? 'where' : 'which';
  final found = Process.runSync(which, [exe]);
  if (found.exitCode == 0) {
    final path = (found.stdout as String).trim().split('\n').first.trim();
    if (path.isNotEmpty) return path;
  }
  return null;
}

/// The server the console supervises, as a child process — or, when a service
/// is installed, as something the system owns and this only asks about.
///
/// A child process rather than something embedded, so the console's own crash
/// cannot take the server down with it, and so the desktop path runs exactly
/// the argv the service path runs. The counts come from that process's own
/// HTTP endpoints rather than from a second connection to the SQLite file it
/// is writing.
class SyncServer {
  SyncServer({
    required this.exe,
    required this.dir,
    required this.tokens,
    required this.addr,
    String? configDir,
    this.httpFlag = false,
    this.cli,
    this.client,
    bool Function()? managedBy,
  }) : configDir = configDir ?? dir {
    _managedBy =
        managedBy ?? () => serviceInstalled() || (service?.installed ?? false);
  }

  /// Null when no server binary could be found on this machine.
  final String? exe;
  final String dir;

  /// Where the config file the server is started from is. See `Dirs`.
  final String configDir;

  /// Whether the window was started with `--http`. A flag somebody typed stays
  /// a flag: the child is handed [addr] the same way, rather than having it
  /// written over the file's own `http`. A unit never gets it.
  final bool httpFlag;

  /// What this window asks the server with. Taken from the config file at
  /// every start, and replaced when the web page password is changed.
  Tokens tokens;

  /// The address the server binds to. It moves while the console is open —
  /// changing it is a stop, a rebind and a start, because a listening socket
  /// cannot be moved.
  String addr;

  Process? _child;
  bool _childRunning = false;

  /// The server's `service` command, run from [exe]. Null with no binary, and
  /// in a test that does not want the developer's own service asked about.
  final ServiceCli? cli;

  /// What every request is sent with instead of a client pinned per request.
  /// Null everywhere but a test, which has no server to answer and so supplies
  /// a stand-in; it is the test's to close.
  final http.Client? client;

  /// The user service as [cli] last described it, asked afresh by [running].
  ServiceStatus? service;

  /// True when a system service runs the server. The window is then a remote
  /// control for it: it never starts or stops it, and asks it everything over
  /// [link] rather than through files that belong to root or SYSTEM.
  bool system = false;

  /// How the system service is reached, once the window knows. Null while it
  /// is being asked for, which leaves the window with a status and nothing
  /// to ask the server itself.
  SystemLink? link;

  /// How the question "is a service installed" is asked. Injectable only so a
  /// test can say without a service; nothing in the app passes it.
  late final bool Function() _managedBy;

  /// True when a user service is installed, which makes it the owner of the
  /// server and this console a remote control for it. Never both — two
  /// processes writing one SQLite file is how a sync server corrupts itself.
  ///
  /// A unit or an agent is seen on disk at once; on Windows this is what the
  /// last `service status` said, which [running] asks at every poll.
  bool get managed => _managedBy();

  Future<bool> get running async {
    final cli = this.cli;
    if (system) {
      try {
        return (await cli?.status(system: true))?.running ?? false;
      } on Object {
        return false;
      }
    }
    // Asked only about a service there is, or on Windows, where there is no
    // file to tell: a command per poll for a window that runs its own child
    // would be a process started every thirty seconds to say nothing.
    if (cli != null && (managed || Platform.isWindows)) {
      try {
        service = await cli.status(system: false);
      } on Object {
        // A binary too old to have the command, or one that failed to say:
        // what it said last time stands, and a Linux unit is still on disk.
      }
    }
    if (!managed) return _childRunning;
    // systemctl is Linux's; elsewhere an unanswered status is not running.
    return service?.running ??
        (Platform.isLinux ? await serviceActive() : false);
  }

  /// What the server's certificate hashes to, read afresh each time: the
  /// server writes it on its first start, which may be after this console
  /// opened. See [certificateFingerprint].
  String? get fingerprint =>
      system ? link?.fingerprint : certificateFingerprint(dir);

  /// Runs one request over a client pinned to the server's certificate, https
  /// once the server has one and plain only for a server that has none.
  ///
  /// A system service's is asked at its link, with its password for every
  /// request: the window holds no metrics token of a server it did not set up.
  ///
  /// [none] is the answer while a system service's link is not known: the
  /// window's own address is not where that server is, and asking it would
  /// carry the window's tokens to whatever is there.
  Future<T> _asking<T>(
    String token,
    Future<T> Function(ServerApi api) ask,
    T none,
  ) {
    if (system && this.link == null) return Future.value(none);
    final pin = fingerprint;
    final link = system ? this.link : null;
    final client = this.client ?? IOClient(pinnedClient(pin));
    final api = ServerApi(
      client,
      Uri.parse(link?.address ?? '${pin == null ? 'http' : 'https'}://$addr'),
      link?.password ?? token,
    );
    return ask(api).whenComplete(() {
      if (this.client == null) client.close();
    });
  }

  /// Whether something is already answering on this address.
  ///
  /// [running] only knows about servers this console has a handle on — its own
  /// child, or a unit. A second console left open on the same machine is
  /// neither, and starting beside it is two writers on one SQLite file.
  ///
  /// `/instance` and not `/overview`, because it is the one route that answers
  /// without a credential: a server somebody else started holds a different
  /// metrics token, and asking an authenticated route would read "nothing is
  /// there" for a server that plainly is.
  Future<bool> healthy() async =>
      await _asking(tokens.metrics, (api) => api.text('/instance'), null) !=
      null;

  Future<void> start() async {
    if (system) {
      throw Exception(
        'A system service runs this server; it starts at boot, and the system '
        'starts and stops it.',
      );
    }
    // The file is what the server reads, so it has to hold the address and
    // both tokens first. Then the window holds what the file holds: a password
    // somebody edited in by hand is the one the server will answer to. The
    // address too, unless a flag gave it: the page saves `http` to the file
    // for the next start, and this is that start.
    final file = ensureConfig(
      configDir,
      addr: addr,
      dataDir: dir,
      tokens: tokens,
    );
    tokens = resolveTokens(file, '');
    if (!httpFlag) addr = (file['http'] as String?) ?? addr;
    if (managed) {
      await (cli?.start(system: false) ?? systemctl(['start', unitName]));
      return;
    }
    final binary = exe;
    if (binary == null) {
      throw Exception(
        'No summareader-sync binary beside this console or on PATH. '
        'Build one with scripts/build.sh, or point SUMMAREADER_SYNC_BIN at it.',
      );
    }

    // The console's own pid goes with it, so the child can end itself if this
    // window is killed outright rather than closed. See [supervisedArgv].
    final argv = [
      ...supervisedArgv(binary, configPath(configDir), pid),
      if (httpFlag) '--http=$addr',
    ];
    // No tokens in the environment: they are in the file, and a process's
    // environment can be read by anybody who can list processes.
    final child = await Process.start(
      argv.first,
      argv.skip(1).toList(),
      mode: ProcessStartMode.inheritStdio,
    );
    _child = child;
    _childRunning = true;
    unawaited(child.exitCode.then((_) => _childRunning = false));
  }

  /// Stops the server only when this window started it. A service's is left
  /// running: being left running is the entire point of having installed one.
  Future<void> stopIfOwned() async {
    if (!managed) await stop();
  }

  /// Never a system service's: one owner of the address at a time, and that
  /// owner is not this window.
  Future<void> stop() async {
    if (system) return;
    if (managed) {
      await (cli?.stop(system: false) ?? systemctl(['stop', unitName]));
      return;
    }
    final child = _child;
    if (child == null || !_childRunning) return;

    // Interrupt first, so PocketBase closes the database instead of being cut
    // off mid-write. Windows has no interrupt to deliver and a server that
    // ignores one has to be killed regardless, so both roads end at kill.
    child.kill(ProcessSignal.sigint);
    await child.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        child.kill(ProcessSignal.sigkill);
        return child.exitCode;
      },
    );
    _child = null;
    _childRunning = false;
  }

  /// What the running server holds, in one request: the totals and a row per
  /// paired device.
  ///
  /// Null when it is not up or will not answer. Errors are silence rather than
  /// a dialog: this runs on every poll, and a server that is down is
  /// already saying so on the line above.
  ///
  /// It comes from the operator's route, which answers the same shape and
  /// names each library (card 1197), and which a system service answers to
  /// the password the window holds. Only over TLS: without a certificate the
  /// window asks `/overview` on the metrics token, as it used to, and the
  /// libraries are numbered rather than named.
  Future<Map<String, dynamic>?> overview() {
    final named = system || fingerprint != null;
    return _asking(
      named ? tokens.operator : tokens.metrics,
      (api) => api.getJson(named ? '/operator/devices' : '/overview'),
      null,
    );
  }

  /// The Prometheus text, for the two numbers /overview does not carry in the
  /// same shape. One request, parsed for what it needs.
  /// None from a system service, whose metrics token the window never held;
  /// the counts then come from [overview].
  Future<String?> metrics() async => system
      ? null
      : await _asking(tokens.metrics, (api) => api.text('/metrics'), null);

  /// A pairing code the server draws itself, as the web page asks for one:
  /// it makes the library when there is none. A system service's library is
  /// not a file this window may run `first-device` against.
  Future<(int, Map<String, dynamic>?)> pairing() => _asking(
    tokens.operator,
    (api) => api.send('POST', '/operator/pairing', {'label': 'A new device'}),
    (0, null),
  );

  /// How many libraries the server holds, which is what decides between making
  /// the first device and adding one. Null when it is not up or says no, and
  /// the caller keeps what it knew.
  ///
  /// Not asked at all of the window's own server without a certificate: over
  /// plain HTTP the route is not served, and every poll would send the operator
  /// token in the clear to be told 404.
  Future<int?> pairingState() async {
    if (!system && fingerprint == null) return null;
    return _asking(tokens.operator, (api) async {
      final body = await api.getJson('/operator/pairing');
      return (body?['libraries'] as num?)?.toInt();
    }, null);
  }

  /// Renames a device. True when the server took it.
  ///
  /// Not silent like the polling reads: somebody pressed a button and is
  /// waiting to see whether it worked, and "the name is already used" is the
  /// answer they most need.
  Future<String?> rename(String deviceId, String label) => _asking(
    tokens.operator,
    (api) => api.rename(deviceId, label),
    'could not reach the server',
  );

  /// Stops a device syncing. Null on success, otherwise what went wrong.
  ///
  /// Reversible — see [resume]. The device keeps its own token, so nothing has
  /// to be carried back to it.
  Future<String?> revoke(String deviceId) => _asking(
    tokens.operator,
    (api) => api.revoke(deviceId),
    'could not reach the server',
  );

  /// Lets a stopped device sync again.
  Future<String?> resume(String deviceId) => _asking(
    tokens.operator,
    (api) => api.resume(deviceId),
    'could not reach the server',
  );

  /// Forgets a device entirely. Its token goes with it, so it cannot be
  /// resumed — it would have to pair again.
  Future<String?> remove(String deviceId) => _asking(
    tokens.operator,
    (api) => api.remove(deviceId),
    'could not reach the server',
  );

  /// Enrols another device and hands back its token.
  ///
  /// The code this produces carries somewhere to sync and something to
  /// authenticate with, and no key — the server has never held one. That is
  /// enough for a device that already holds this library's key and is being
  /// let back in, and not enough for one that has never seen it. The dialog
  /// says which.
  Future<FirstDevice?> enrol(String label) =>
      _asking(tokens.operator, (api) => api.enrol(label), null);
}

/// Gives the web page a new password, and restarts the server so it answers to
/// it — when the server is this window's to restart.
///
/// [systemService] is a server a system service runs: not this window's to
/// stop, so it takes the new password at its own next start.
///
/// [server] holds the new password before [restart] runs, so a unit rewritten
/// on the way — a container's carries the tokens — is written with it.
Future<void> changePassword(
  SyncServer server, {
  required bool running,
  bool systemService = false,
  required Future<void> Function() restart,
}) async {
  final next = Tokens(metrics: server.tokens.metrics, operator: newToken());
  saveConfig(server.configDir, {'operator_token': next.operator});
  server.tokens = next;
  if (running && !systemService) await restart();
}

/// Why the console will not start the server on its own, or null when it may.
///
/// The list is what [SyncServer.start] and `serveArgv` actually reach for: a
/// binary to run, a directory to hand it, and an address to bind. Named rather
/// than counted, the way the refusals in updates.dart name what stopped them —
/// a start that quietly did nothing is indistinguishable from a server that
/// failed to bind, and this is the start nobody was watching.
///
/// The tokens are deliberately not in the list. Each is read from the config
/// file or the unit, or minted when neither has one, so neither can be the
/// thing that is missing.
String? autostartRefusal({
  required String? exe,
  required String dir,
  required String addr,
  bool managed = false,
}) {
  // A service carries its own command line, so the binary, the directory and
  // the address were all settled when it was installed and there is nothing
  // left here to be absent. Starting it is one command and nothing else.
  if (managed) return null;

  final absent = [
    if (exe == null || exe.isEmpty) 'no summareader-sync binary',
    if (dir.trim().isEmpty) 'nowhere to keep the library',
    if (addr.trim().isEmpty || splitBind(addr).$2.trim().isEmpty)
      'no address to listen on',
  ];
  if (absent.isEmpty) return null;
  return 'Not starting the server on its own: ${absent.join(', ')}. '
      'Start does the same thing by hand once that is sorted out, and says '
      'the same if it is not. Nothing has been started.';
}

/// Why the Start button will not start the server, or null when it may.
///
/// Beside [autostartRefusal] and for the same reasons: what a refused start
/// said is the whole of the feature, and a window is the part of a program a
/// test cannot look at.
///
/// [SyncServer.running] knows only about a unit or this console's own child, so
/// a server another console left up is neither — and starting into an address
/// it holds is a child that cannot bind and exits a moment later, leaving the
/// window saying *Stopped* with nothing said about why. That was the report.
///
/// Whatever is there is left where it is. It may be a unit somebody installed
/// on purpose, or another user's server: not this console's to stop, and
/// certainly not something to make room for by force.
///
/// [systemAnswers] is the system service, asked at its own address and
/// certificate: the window's pinned [healthy] would read a server with
/// another certificate as nothing there, and start into its port.
Future<String?> startRefusal({
  required String addr,
  required Future<bool> Function() healthy,
  Future<bool> Function()? systemAnswers,
}) async {
  if (await (systemAnswers?.call() ?? Future.value(false)).timeout(
    const Duration(seconds: 5),
    onTimeout: () => false,
  )) {
    return 'The system service is serving on the port of $addr, and one '
        'library has one server. Manage it from Configuration, or give this '
        'window another port. Nothing has been started.';
  }
  // A button handler waits a short while and no longer. [SyncServer.healthy]
  // bounds itself at about four seconds in the worst case, and this is the
  // backstop for the rest: an address that half-answers should refuse the
  // press, not hang the control it was pressed on. Nothing was started either
  // way, and the next press asks again.
  final answering = await healthy().timeout(
    const Duration(seconds: 5),
    onTimeout: () => false,
  );
  if (!answering) return null;

  return 'Something is already serving on $addr, and it is not this window\'s '
      'server. Stop it where it was started, or give this one another address. '
      'Nothing has been started.';
}

/// The start nobody pressed.
///
/// A function rather than three lines inside the window, because whether an
/// unattended start happened, and what it said when it would not, is the whole
/// of this feature — and a window is the part of a program a test cannot look
/// at. [alreadyUp] and [start] are injected for the same reason.
///
/// Returns null when there is nothing to say: either the server was started,
/// or one was already up and was left exactly where it was. Never a stop.
Future<String?> autostart({
  required String? exe,
  required String dir,
  required String addr,
  required bool managed,
  required Future<bool> Function() alreadyUp,
  required Future<void> Function() start,
}) async {
  // Checked here rather than trusted: a setting written on a machine that had
  // a server binary, and read on one that does not, is how an unattended start
  // turns into a window quietly reporting nothing.
  final refused = autostartRefusal(
    exe: exe,
    dir: dir,
    addr: addr,
    managed: managed,
  );
  if (refused != null) return refused;
  if (await alreadyUp()) return null;
  await start();
  return null;
}

/// Picks one unlabelled sample out of the Prometheus text format. Enough for
/// two numbers on a window — a parser for the whole format would be a
/// dependency for something the server prints ten lines of.
double gauge(String text, String name) {
  for (final line in text.split('\n')) {
    if (line.startsWith('$name ')) {
      return double.tryParse(line.substring(name.length + 1).trim()) ?? 0;
    }
  }
  return 0;
}

/// What the database weighs on disk, walked from outside the server. Reading
/// file sizes is not a second writer, so this one is safe to do here.
int dirSize(String dir) {
  var total = 0;
  final root = Directory(dir);
  if (!root.existsSync()) return 0;
  for (final entry in root.listSync(recursive: true, followLinks: false)) {
    if (entry is File) {
      try {
        total += entry.lengthSync();
      } on FileSystemException {
        // A file the server deleted between the listing and the stat. Not
        // worth reporting: the figure is a rounded megabyte count.
      }
    }
  }
  return total;
}

/// Issues a first device by running the server binary's own `first-device`.
///
/// The server steps aside while it does. That command writes the account into
/// the very database the server has open, and rather than reason about two
/// writers on one SQLite file, this stops the child, runs the command that
/// already exists, and puts the server back if it was up.
Future<FirstDevice> runFirstDevice(SyncServer server) async {
  final binary = server.exe;
  if (binary == null) {
    throw Exception('No summareader-sync binary to create a device with.');
  }

  final wasRunning = await server.running;
  await server.stop();
  try {
    // `first-device` and not the `pair` alias it still answers to: the alias
    // prints a deprecation note, PocketBase points cobra's writers at stdout,
    // and so the note lands in front of the JSON and nothing here can parse
    // it. That was this button reporting "pairing produced no token".
    //
    // --json, because the human-readable form prints a wall of migration
    // output around the token and this needs the token itself.
    final result = await Process.run(binary, [
      'first-device',
      '--dir=${server.dir}',
      '--json',
    ]);
    if (result.exitCode != 0) {
      throw Exception('first-device: ${(result.stderr as String).trim()}');
    }
    try {
      return FirstDevice.fromJson(
        jsonDecode((result.stdout as String).trim()) as Map<String, dynamic>,
      );
    } on FormatException {
      throw Exception('pairing produced no token');
    }
  } finally {
    if (wasRunning) await server.start();
  }
}
