import 'dart:convert';
import 'dart:io';

import 'config.dart' show configPath, readConfig, saveConfig;
import 'service.dart';

/// How a command is run. A parameter so a test can answer for the server.
typedef ProcessRunner =
    Future<ProcessResult> Function(String exe, List<String> args);

/// What `service status --json` says.
class ServiceStatus {
  const ServiceStatus({
    required this.installed,
    required this.running,
    required this.config,
    required this.exe,
  });

  ServiceStatus.fromJson(Map<String, dynamic> json)
    : installed = json['installed'] == true,
      running = json['running'] == true,
      config = json['config'] as String? ?? '',
      exe = json['exe'] as String? ?? '';

  final bool installed;
  final bool running;
  final String config;
  final String exe;
}

/// The server's own `service` command, which is what Start at login is on
/// every system: a systemd user unit, a launchd agent or the Run key, written
/// by the binary that knows each of them, rather than by the window on Linux
/// alone. A command line on a NAS and the switch in the window install the
/// same thing.
class ServiceCli {
  ServiceCli(this.exe, {ProcessRunner? run}) : _run = run ?? Process.run;

  /// The server binary the command is run from. Not necessarily the one the
  /// service runs, which is `--exe`: from an AppImage this one is in the
  /// image's mount, and that is fine for running a command and not for a unit.
  final String exe;
  final ProcessRunner _run;

  Future<ServiceStatus> status({required bool system}) async =>
      ServiceStatus.fromJson(
        jsonDecode(await _service('status', system, ['--json']))
            as Map<String, dynamic>,
      );

  /// [config] is the file the service runs. Given, because the window may
  /// have been told where its config file is in a way the command would not
  /// hear: a `--dir` on the window's own command line.
  Future<void> install({
    required bool system,
    String? http,
    String? config,
    String? exe,
    String? copyFrom,
    String? passwordOut,
  }) => _service('install', system, [
    if (http != null) '--http=$http',
    if (config != null) '--config=$config',
    if (exe != null) '--exe=$exe',
    if (copyFrom != null) '--copy-from=$copyFrom',
    if (passwordOut != null) '--password-out=$passwordOut',
  ]);

  Future<void> uninstall({required bool system}) =>
      _service('uninstall', system);

  Future<void> start({required bool system}) => _service('start', system);

  Future<void> stop({required bool system}) => _service('stop', system);

  /// Runs one subcommand, and when it fails says what the command said —
  /// "exit status 1" in the window tells nobody anything.
  Future<String> _service(
    String what,
    bool system, [
    List<String> more = const [],
  ]) async {
    final args = ['service', what, system ? '--system' : '--user', ...more];
    final result = await _run(exe, args);
    if (result.exitCode == 0) return '${result.stdout}';
    final said = '${result.stderr}${result.stdout}'.trim();
    throw Exception(
      'summareader-sync ${args.join(' ')}: '
      '${said.isEmpty ? 'exit ${result.exitCode}' : said}',
    );
  }
}

/// Whether [unit] is a binary unit a console before 3.4 wrote: the address
/// and the data directory as flags, the tokens in Environment= lines, and no
/// config file. A container unit is the window's own and stays as it is.
bool oldUnit(String unit) =>
    unit.contains('ExecStart=') &&
    !unit.contains('ExecStart=docker compose') &&
    !unit.contains('--config=');

/// Moves what an old [unit] carries into the config file in [configDir], then
/// has the command write the unit afresh, running that file.
///
/// What the unit carried wins over the file, because it won while that unit
/// ran: flags and the environment beat the file, so those are the address,
/// the library and the two passwords that devices, scrapers and the page
/// already hold.
///
/// Not async, so the file is written before this returns: the window reads
/// its tokens straight after.
///
/// Completes with the tokens the file holds once the command has run. A unit
/// the install script wrote carries none, and the command makes them, so the
/// ones the window read before it are not the server's.
Future<Tokens> migrateOldUnit(
  String unit, {
  required String configDir,
  required String exe,
  required ServiceCli cli,
}) {
  saveConfig(configDir, {
    for (final (key, value) in [
      ('http', unitFlag(unit, '--http')),
      // Written even when it is [configDir]: the new unit runs only
      // `--config`, and a file with no `dir` is the default library.
      ('dir', unitFlag(unit, '--dir')),
      ('operator_token', unitEnv(unit, operatorEnv)),
      ('metrics_token', unitEnv(unit, metricsEnv)),
    ])
      if (value.isNotEmpty) key: value,
  });
  return cli
      .install(system: false, config: configPath(configDir), exe: exe)
      .then((_) => resolveTokens(readConfig(configDir), ''));
}
