import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:summareader_sync_console/src/config.dart';
import 'package:summareader_sync_console/src/service_cli.dart';

/// The window's Start at login is the server's own `service` command, so what
/// is tested here is what the window hands that command and what it makes of
/// the answer. What the command then writes is the Go side's tests.
void main() {
  late List<List<String>> ran;
  late ProcessResult answer;
  late ServiceCli cli;

  setUp(() {
    ran = [];
    answer = ProcessResult(0, 0, '', '');
    cli = ServiceCli(
      '/b/summareader-sync',
      run: (exe, args) async {
        ran.add([exe, ...args]);
        return answer;
      },
    );
  });

  test('each method is the command it says', () async {
    await cli.install(
      system: false,
      http: '127.0.0.1:9000',
      config: '/c/summareader-sync.json',
      exe: '/home/you/.local/bin/summareader-sync',
    );
    await cli.uninstall(system: false);
    await cli.start(system: false);
    await cli.stop(system: true);
    await cli.install(
      system: true,
      copyFrom: '/old',
      passwordOut: '/tmp/p.json',
    );

    expect(ran, [
      [
        '/b/summareader-sync',
        'service',
        'install',
        '--user',
        '--http=127.0.0.1:9000',
        '--config=/c/summareader-sync.json',
        '--exe=/home/you/.local/bin/summareader-sync',
      ],
      ['/b/summareader-sync', 'service', 'uninstall', '--user'],
      ['/b/summareader-sync', 'service', 'start', '--user'],
      ['/b/summareader-sync', 'service', 'stop', '--system'],
      [
        '/b/summareader-sync',
        'service',
        'install',
        '--system',
        '--copy-from=/old',
        '--password-out=/tmp/p.json',
      ],
    ]);
  });

  test('status is read from its JSON', () async {
    answer = ProcessResult(
      0,
      0,
      '{"installed":true,"running":false,"config":"/c/x.json","exe":"/b/s"}\n',
      '',
    );
    final status = await cli.status(system: false);

    expect(ran.single, [
      '/b/summareader-sync',
      'service',
      'status',
      '--user',
      '--json',
    ]);
    expect(status.installed, isTrue);
    expect(status.running, isFalse);
    expect(status.config, '/c/x.json');
    expect(status.exe, '/b/s');
  });

  test('a failure says what the command said', () async {
    answer = ProcessResult(0, 1, '', 'Error: --exe: no such file\n');
    await expectLater(
      cli.start(system: false),
      throwsA(predicate<Object>((e) => '$e'.contains('--exe: no such file'))),
    );
  });

  group('a unit a console before 3.4 wrote', () {
    late Directory dir;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('console-migrate');
      addTearDown(() => dir.deleteSync(recursive: true));
    });

    const old =
        '[Service]\n'
        'Environment="SUMMAREADER_METRICS_TOKEN=met1"\n'
        'Environment="SUMMAREADER_OPERATOR_TOKEN=op1"\n'
        'ExecStart=/x serve --http=127.0.0.1:8099 --dir=/d\n';

    // Review Focus 1: the tokens devices, scrapers and the page already hold
    // are the ones in the file afterwards, and the unit is the command's.
    test('moves its settings into the file and is installed afresh', () async {
      saveConfig(dir.path, {'name': 'kept'});
      expect(oldUnit(old), isTrue);

      await migrateOldUnit(old, configDir: dir.path, exe: '/x', cli: cli);

      final config = readConfig(dir.path);
      expect(config['operator_token'], 'op1');
      expect(config['metrics_token'], 'met1');
      expect(config['http'], '127.0.0.1:8099');
      expect(config['dir'], '/d');
      expect(config['name'], 'kept');
      expect(ran.single, [
        '/b/summareader-sync',
        'service',
        'install',
        '--user',
        '--config=${configPath(dir.path)}',
        '--exe=/x',
      ]);
    });

    // A unit whose --dir is the config's own directory still says so: the
    // server reads a file with no `dir` as the default library. And a stale
    // key from before is replaced by what the unit ran.
    test('the unit\'s --dir is written even beside the file', () async {
      saveConfig(dir.path, {'dir': '/stale'});
      final here =
          'ExecStart=/x serve --http=127.0.0.1:8099 --dir=${dir.path}\n';
      await migrateOldUnit(here, configDir: dir.path, exe: '/x', cli: cli);
      expect(readConfig(dir.path)['dir'], dir.path);
    });

    // A unit the install script wrote carries no tokens, and the command
    // makes them while it installs. The window has to hold those, not the
    // ones it made up in memory before the command ran.
    test('returns the tokens the command left in the file', () async {
      final made = ServiceCli(
        '/b/summareader-sync',
        run: (exe, args) async {
          saveConfig(dir.path, {
            'operator_token': 'made-op',
            'metrics_token': 'made-met',
          });
          return ProcessResult(0, 0, '', '');
        },
      );
      const scripted = 'ExecStart=/x serve --http=127.0.0.1:8099 --dir=/d\n';
      final tokens = await migrateOldUnit(
        scripted,
        configDir: dir.path,
        exe: '/x',
        cli: made,
      );
      expect(tokens.operator, 'made-op');
      expect(tokens.metrics, 'made-met');
    });

    test('the tokens it carried beat the file, as they did', () async {
      saveConfig(dir.path, {'operator_token': 'never-used'});
      await migrateOldUnit(old, configDir: dir.path, exe: '/x', cli: cli);
      expect(readConfig(dir.path)['operator_token'], 'op1');
    });

    test('a container unit and a new one are left alone', () {
      const docker =
          'Environment="SUMMAREADER_OPERATOR_TOKEN=op1"\n'
          'ExecStart=docker compose -f /s/docker-compose.yml up\n';
      const fresh = 'ExecStart=/x serve --config=/c/summareader-sync.json\n';
      expect(oldUnit(docker), isFalse);
      expect(oldUnit(fresh), isFalse);
      expect(oldUnit(''), isFalse);
    });
  });
}
