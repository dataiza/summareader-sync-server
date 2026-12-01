import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show kDebugMode;

import '../screens/addresses.dart' show splitBind;
import 'config.dart' show configPath, ensureConfig;
import 'service_cli.dart';

/// Leaving the server running when the console is closed, as a service of the
/// user: a systemd user unit, a launchd agent or the Run key.
///
/// A user service and not a system one: this holds one person's ciphertext on
/// one person's machine, and needs no administrator to install, inspect or
/// remove.
///
/// The server binary's own `service` command writes it ([ServiceCli]), so the
/// window and a command line on a NAS install the same thing. The one this
/// file still writes is the Linux unit that runs `docker compose`, because
/// "run it as a container" and "keep it running" are different questions and
/// the answer to the second is systemd either way.
const unitName = 'summareader-sync.service';

/// The argv that starts the server.
///
/// The same one the `service` command puts in the unit, the agent or the Run
/// key (`serve --config=…`), so the desktop path and the service path run one
/// server and not two that drift apart until one of them is serving a
/// database the other never saw.
///
/// The config file and nothing else. The address, the data directory and both
/// tokens are in it, so what the window shows and what the server runs with
/// are read from one place — and the tokens are not in a unit or in a
/// process's environment, where anybody who can list processes could read them.
List<String> serveArgv(String exe, String configFile) => [
  exe,
  'serve',
  '--config=$configFile',
];

/// The same argv, plus the one flag a child this console started gets: the pid
/// it should stop when it sees it go.
///
/// Deliberately not inside [serveArgv], because that list is also what a
/// service runs, and a service's server has no console to outlive — being left running
/// is the entire point of having installed one. A supervisor pid in there would
/// be a server that stops itself the first time somebody closes a window, or,
/// worse, when a later process happens to be given that number.
List<String> supervisedArgv(String exe, String configFile, int pid) => [
  ...serveArgv(exe, configFile),
  '--supervisor-pid=$pid',
];

/// An opaque bearer token, from the platform's own source of randomness.
String newToken() {
  final random = Random.secure();
  return base64Url
      .encode(List<int>.generate(32, (_) => random.nextInt(256)))
      .replaceAll('=', '');
}

const metricsEnv = 'SUMMAREADER_METRICS_TOKEN';
const operatorEnv = 'SUMMAREADER_OPERATOR_TOKEN';

/// The two credentials the console holds for the server it runs. Card 716.
///
/// Two, and independent. The metrics one opens /metrics and /overview, which
/// are read-only, and is the one a scraper may be handed; the operator one
/// enrols, stops and removes devices. Until 716 the console gave both names one
/// value and wrote it into a unit anybody on the machine could read, so a
/// scraper set up from that file could also enrol devices.
///
/// Both live in the config file, written there by `ensureConfig` before the
/// server starts. The operator token is the web page's password.
class Tokens {
  const Tokens({required this.metrics, required this.operator});

  final String metrics;
  final String operator;
}

/// Where each token comes from: the config file the server will read, then the
/// installed unit, then a fresh one.
///
/// The file first, because a `metrics_token` an operator wrote there is the one
/// their scraper already holds. The unit next, because a console opened beside
/// a running service has to hold what that server holds — minting afresh would
/// leave the pane reporting zero devices against a server full of them.
Tokens resolveTokens(Map<String, dynamic> config, String unit) {
  String pick(String key, String env) {
    final set = config[key];
    if (set is String && set.trim().isNotEmpty) return set.trim();
    final installed = unitEnv(unit, env);
    return installed.isNotEmpty ? installed : newToken();
  }

  final metrics = pick('metrics_token', metricsEnv);
  final operator = pick('operator_token', operatorEnv);
  return Tokens(metrics: metrics, operator: operator);
}

/// Everything that differs between one installation and the next. A null
/// [compose] means the unit runs the binary directly.
class ServiceConfig {
  const ServiceConfig({
    required this.exe,
    required this.addr,
    required this.dir,
    required this.tokens,
    String? configDir,
    this.compose,
    this.uid = 0,
    this.gid = 0,
  }) : configDir = configDir ?? dir;

  final String exe;
  final String addr;
  final String dir;

  /// Where the config file the binary unit runs is. The data directory unless
  /// somebody chose another one, which the file's `dir` key then names.
  final String configDir;
  final Tokens tokens;
  final String? compose;
  final int uid;
  final int gid;
}

/// Writes the container unit out. A pure function of the config so the thing
/// that ends up on disk can be asserted in a test rather than by installing it
/// and reading it back. The binary's unit is the `service` command's.
///
/// Every value is quoted in Environment= lines: a data directory with a space
/// in it is unremarkable on a desktop and unquoted would silently become two
/// variables, one of them empty.
///
/// The container gets the tokens as variables, because its config file is
/// inside the image's /data and not this one.
String renderUnit(ServiceConfig c) {
  final compose = c.compose!;
  final b = StringBuffer();

  b.writeln('[Unit]');
  b.writeln('# Written by the SummaReader sync server console. Turning off');
  b.writeln('# "Start at login" there removes this file again.');
  b.writeln('Description=SummaReader sync server');
  b.writeln('Documentation=https://github.com/dataiza/summareader-sync-server');
  b.writeln('After=network-online.target');
  b.writeln('Wants=network-online.target');
  b.writeln();

  b.writeln('[Service]');

  // Secrets in a unit, which is why [installService] writes it readable by
  // its owner alone.
  b.writeln('Environment="$metricsEnv=${c.tokens.metrics}"');
  b.writeln('Environment="$operatorEnv=${c.tokens.operator}"');
  // The compose file offers one port on loopback and one on a named address,
  // so the bind chosen in the console reaches the container as those two
  // variables rather than as a flag.
  final (host, port) = splitBind(c.addr);
  b.writeln('Environment="SYNC_BIND=$host"');
  b.writeln('Environment="SYNC_PORT=$port"');
  b.writeln('Environment="SYNC_UID=${c.uid}"');
  b.writeln('Environment="SYNC_GID=${c.gid}"');
  b.writeln('WorkingDirectory=${File(compose).parent.path}');
  b.writeln(
    'ExecStart=docker compose -f $compose up --abort-on-container-exit',
  );
  b.writeln('ExecStop=docker compose -f $compose down');

  // No hardening: the container needs the Docker socket and the image does
  // its own confining, so it would only be a way to break it.
  b.writeln('Restart=on-failure');
  b.writeln('RestartSec=5');

  b.writeln();
  b.writeln('[Install]');
  b.writeln('WantedBy=default.target');
  return b.toString();
}

/// Honours XDG_CONFIG_HOME, because systemd does not look anywhere else.
///
/// [configHome] is for tests, which cannot change this process's environment
/// and have no business writing into the developer's real systemd directory.
String unitPath([String? configHome]) {
  final config =
      configHome ??
      Platform.environment['XDG_CONFIG_HOME'] ??
      '${Platform.environment['HOME'] ?? ''}/.config';
  return '$config/systemd/user/$unitName';
}

/// Whether a user service is on disk: a Linux unit, the command's or the
/// container's, or a macOS agent. Read straight off the disk, so the window
/// knows at its first frame and asks the `service` command only about a
/// service there is. Windows keeps it in the registry, so there the window
/// learns at its first `service status`. See `SyncServer.managed`.
bool serviceInstalled([String? configHome]) {
  if (Platform.isLinux || configHome != null) {
    return File(unitPath(configHome)).existsSync();
  }
  return Platform.isMacOS &&
      File(
        '${Platform.environment['HOME']}/Library/LaunchAgents/'
        'sk.dataiza.summareader-sync.plist',
      ).existsSync();
}

/// The installed unit's text, or empty when there is none.
String installedUnit() {
  try {
    return File(unitPath()).readAsStringSync();
  } on FileSystemException {
    return '';
  }
}

Future<bool> serviceActive() async =>
    (await Process.run('systemctl', [
      '--user',
      'is-active',
      '--quiet',
      unitName,
    ])).exitCode ==
    0;

/// The value of one `--name=` flag on a unit's ExecStart, or empty.
String unitFlag(String unit, String name) {
  for (final line in unit.split('\n')) {
    final flag = line.indexOf('$name=');
    if (line.startsWith('ExecStart=') && flag >= 0) {
      return line.substring(flag + name.length + 1).split(' ').first;
    }
  }
  return '';
}

/// The value of one quoted Environment= line, out of a unit's text.
String unitEnv(String unit, String name) {
  for (final line in unit.split('\n')) {
    final prefix = 'Environment="$name=';
    if (line.startsWith(prefix)) {
      return line.substring(prefix.length).trim().replaceAll('"', '');
    }
  }
  return '';
}

/// The address the installed unit serves on, so the console opens showing
/// where the server actually is rather than its own default.
String serviceBindIn(String unit) {
  final flag = unitFlag(unit, '--http');
  if (flag.isNotEmpty) return flag;
  final host = unitEnv(unit, 'SYNC_BIND');
  if (host.isEmpty) return '';
  final port = unitEnv(unit, 'SYNC_PORT');
  return '$host:${port.isEmpty ? '8099' : port}';
}

/// Which of the two the installed unit runs, so the console reopens on the
/// choice that was made rather than on the default.
bool serviceDocker() => installedUnit().contains('ExecStart=docker compose');

/// The server binary a rewrite of the installed [unit] runs. Card 1011.
///
/// A console started from its AppImage finds its server in the image's mount,
/// a directory that is named differently at every launch and is gone once the
/// console closes. A unit given that path fails at the next login. So such a
/// console keeps the binary the unit already names, and when that is a mount
/// too, because an older console wrote it, takes the first of [outside] that
/// exists. Null when there is none, which is better said than written.
String? unitServer({
  required String? console,
  required String unit,
  required bool image,
  required List<String> outside,
  bool Function(String path)? exists,
}) {
  if (!image || unit.isEmpty) return console;
  final there = exists ?? (path) => File(path).existsSync();
  final kept = [
    for (final line in unit.split('\n'))
      if (line.startsWith('ExecStart=')) line.substring(10).split(' ').first,
  ];
  for (final path in [...kept, ...outside]) {
    // Absolute only, which leaves out the `docker` of a container unit.
    if (path.startsWith('/') && !path.contains('/.mount_') && there(path)) {
      return path;
    }
  }
  return null;
}

/// Installs the service and starts it. Installing over an existing one is the
/// update path: the bind address changed in the console has to reach the
/// service too, or it comes back on the old one.
///
/// The binary's service is the [cli]'s to write; the container's unit is
/// written here.
Future<void> installService(ServiceConfig config, ServiceCli? cli) async {
  if (config.compose == null) {
    // The service runs the config file, so what it reads has to be there
    // before it starts.
    ensureConfig(
      config.configDir,
      addr: config.addr,
      dataDir: config.dir,
      tokens: config.tokens,
    );
    if (cli == null) {
      throw Exception(
        'No summareader-sync binary to install the service with.',
      );
    }
    await cli.install(
      system: false,
      config: configPath(config.configDir),
      exe: config.exe.isEmpty ? null : config.exe,
    );
    return;
  }
  final path = File(unitPath());
  await path.parent.create(recursive: true);
  await writePrivate(path, renderUnit(config));
  await systemctl(['daemon-reload']);
  await systemctl(['enable', '--now', unitName]);
}

/// Writes [text] to [file], readable and writable by its owner alone. Card 716.
///
/// The unit carries both tokens, and ~/.config is readable by everyone on
/// plenty of machines. Dart has no chmod, so the file is created empty,
/// narrowed, and only then given its contents: at no moment is it readable by
/// anybody else with a token in it. Written beside and renamed over, so a unit
/// an older console left at 0644 is replaced rather than rewritten in place.
Future<void> writePrivate(File file, String text) async {
  final tmp = File('${file.path}.tmp');
  await tmp.writeAsString('');
  await narrow(tmp.path);
  await tmp.writeAsString(text);
  await tmp.rename(file.path);
}

/// chmod 600, and a refusal rather than a shrug when it fails: a unit that is
/// still readable by everybody is the thing this exists to prevent.
Future<void> narrow(String path) async => narrowSync(path);

/// [narrow] for a caller that cannot wait, which is `saveConfig` (card 1029).
/// A chmod is over before anybody could see the window stop.
void narrowSync(String path) {
  final result = Process.runSync('chmod', ['600', path]);
  if (result.exitCode != 0) {
    throw Exception('chmod 600 $path: ${'${result.stderr}'.trim()}');
  }
}

/// Removes the service. Through the [cli] whenever there is one, which
/// removes the container's unit as well; by hand only for a container unit on
/// a machine with no server binary left to ask.
Future<void> uninstallService(ServiceCli? cli) async {
  if (cli != null) return cli.uninstall(system: false);
  // Disabled before removing: the enable symlink outlives the unit file and
  // leaves systemd complaining about it at every login.
  try {
    await systemctl(['disable', '--now', unitName]);
  } on ProcessException {
    // Nothing to disable is not a failure worth stopping the removal for.
  }
  final path = File(unitPath());
  if (path.existsSync()) await path.delete();
  await systemctl(['daemon-reload']);
}

/// The compose file this installation would run, or null when there is none —
/// the console offers the container choice only when there is something to
/// start. Beside the binary first, then beside the data directory, which are
/// the two places a copy of the repository puts it.
///
/// The working folder only in a debug build (card 1033): the unit re-runs
/// whatever compose file this names at every login, and the folder the
/// console was started from is nobody's choice.
String? composeFile(String exe, String dir, {bool debug = kDebugMode}) {
  final near = File(exe).parent;
  for (final candidate in [
    '${near.path}/docker-compose.yml',
    '${near.parent.path}/docker-compose.yml',
    '${Directory(dir).parent.path}/docker-compose.yml',
    if (debug) 'docker-compose.yml',
  ]) {
    final file = File(candidate);
    if (file.existsSync()) return file.absolute.path;
  }
  return null;
}

/// Runs one command against the user manager, and reports what it said when it
/// fails — "exit status 1" in a message box tells nobody anything.
Future<void> systemctl(List<String> args) async {
  final result = await Process.run('systemctl', ['--user', ...args]);
  if (result.exitCode == 0) return;
  final said = '${result.stderr}${result.stdout}'.trim();
  throw Exception(
    'systemctl --user ${args.join(' ')}: '
    '${said.isEmpty ? 'exit ${result.exitCode}' : said}',
  );
}
