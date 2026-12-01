import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:http/io_client.dart';
import 'package:summareader_ui/summareader_ui.dart';

import '../screens/addresses.dart' show LanAddr, isLoopbackHost, splitBind;
import '../screens/api.dart';
import '../screens/format.dart';
import '../screens/pairing_dialogs.dart';
import 'server.dart' show pinnedClient;
import 'service.dart' show narrowSync;
import 'service_cli.dart' show ProcessRunner, ServiceCli;

/// What the window keeps of a system service: where its web page is, its
/// password, and the certificate it serves. In a private file beside the
/// window's config file rather than the keychain (Ruling 2): the same
/// protection the config file gives the same password on a user install.
const systemLinkName = 'system-service.json';

/// How the window reaches a server a system service runs. The service's
/// config file belongs to root or SYSTEM, so the window reads none of it and
/// manages the server the way it would a remote one.
class SystemLink {
  const SystemLink({
    required this.address,
    required this.password,
    required this.fingerprint,
  });

  SystemLink.fromJson(Map<String, dynamic> json)
    : address = json['address'] as String? ?? '',
      password = json['password'] as String? ?? '',
      fingerprint = json['fingerprint'] as String? ?? '';

  /// The web page, scheme and all: `https://127.0.0.1:8099`.
  final String address;
  final String password;

  /// The certificate's SHA-256 in lowercase hex, which every connection to
  /// [address] is pinned to.
  final String fingerprint;

  /// The host and port, for the status line.
  String get authority => Uri.parse(address).authority;

  Map<String, String> toJson() => {
    'address': address,
    'password': password,
    'fingerprint': fingerprint,
  };
}

/// The link the window saved, or null when there is none or it is not whole.
SystemLink? readSystemLink(String configDir) {
  try {
    final link = SystemLink.fromJson(
      jsonDecode(File('$configDir/$systemLinkName').readAsStringSync())
          as Map<String, dynamic>,
    );
    return link.address.isEmpty || link.password.isEmpty ? null : link;
  } on Object {
    return null;
  }
}

/// Written the way `saveConfig` writes the config file: created empty,
/// narrowed to its owner, then filled, then renamed into place.
void saveSystemLink(String configDir, SystemLink link) {
  final file = File('$configDir/$systemLinkName');
  file.parent.createSync(recursive: true);
  final tmp = File('${file.path}.tmp');
  tmp.writeAsStringSync('');
  if (!Platform.isWindows) narrowSync(tmp.path);
  tmp.writeAsStringSync('${jsonEncode(link.toJson())}\n');
  tmp.renameSync(file.path);
}

void forgetSystemLink(String configDir) {
  final file = File('$configDir/$systemLinkName');
  if (file.existsSync()) file.deleteSync();
}

/// Whether a system service may be installed, read off the disk where it can
/// be, so a window on a machine without one runs no command to find out.
/// Windows keeps services in the registry, so there the command is asked.
bool systemServiceOnDisk() => Platform.isLinux
    ? File('/etc/systemd/system/summareader-sync.service').existsSync()
    : Platform.isMacOS
    ? File(
        '/Library/LaunchDaemons/sk.dataiza.summareader-sync.plist',
      ).existsSync()
    : true;

/// The command line that runs [exe] with [args] as an administrator, after
/// the system has asked for the password.
///
/// [uid] is for macOS, where `do shell script` runs as root with no SUDO_UID:
/// handed over as one, so that the `--password-out` file is given back to the
/// person who asked rather than left readable by root alone.
List<String> elevatedArgv(
  String os,
  String exe,
  List<String> args, {
  int? uid,
}) => switch (os) {
  'linux' => ['pkexec', exe, ...args],
  'macos' => [
    'osascript',
    '-e',
    'do shell script "${_appleScript([
          if (uid != null) 'SUDO_UID=$uid',
          ...[exe, ...args].map(_shellQuote),
        ].join(' '))}" '
        'with administrator privileges',
  ],
  // -PassThru and the exit, because Start-Process itself ends well whatever
  // the elevated command did. No process at all is the prompt cancelled,
  // which `exit $null` would report as success.
  'windows' => [
    'powershell',
    '-NoProfile',
    '-Command',
    "\$p = Start-Process -FilePath '${_powerShell(exe)}' "
        "-ArgumentList '${_powerShell(args.map(_windowsArg).join(' '))}' "
        '-Verb RunAs -Wait -PassThru; if (-not \$p) { exit 1 }; '
        'exit \$p.ExitCode',
  ],
  _ => throw UnsupportedError('No system service on $os.'),
};

String _shellQuote(String word) => "'${word.replaceAll("'", r"'\''")}'";

String _appleScript(String text) =>
    text.replaceAll(r'\', r'\\').replaceAll('"', r'\"');

/// PowerShell ends a single-quoted string at any of the four typographic
/// single quotes too, and each is escaped the same way, by doubling it.
String _powerShell(String text) => text.replaceAllMapped(
  RegExp('[\'\u2018-\u201B]'),
  (quote) => '${quote[0]}${quote[0]}',
);

/// One argument as a Windows program's command line parser reads it back:
/// quoted when it has a space or a quote, with backslashes doubled only where
/// they come before a quote.
String _windowsArg(String arg) {
  if (arg.isNotEmpty && !arg.contains(RegExp(r'[ \t"]'))) return arg;
  final out = StringBuffer('"');
  var slashes = 0;
  for (final char in arg.split('')) {
    if (char == r'\') {
      slashes++;
      continue;
    }
    out.write(r'\' * (char == '"' ? slashes * 2 + 1 : slashes));
    out.write(char);
    slashes = 0;
  }
  out.write(r'\' * (slashes * 2));
  out.write('"');
  return out.toString();
}

/// The binary handed to pkexec on Linux: a copy in the user's cache.
///
/// Root cannot read inside an AppImage's mount, which is where the window's
/// own server binary is when the window is one, so the copy is made by the
/// user who can. The install copies it on again to the service's own place
/// (Ruling 4), so nothing the service runs is left pointing here either.
String stageForRoot(String exe, Map<String, String> environment) {
  final cache =
      environment['XDG_CACHE_HOME'] ?? '${environment['HOME']}/.cache';
  final dir = Directory('$cache/summareader-sync')..createSync(recursive: true);
  final copy = File(exe).copySync('${dir.path}/summareader-sync');
  final made = Process.runSync('chmod', ['700', copy.path]);
  if (made.exitCode != 0) {
    throw Exception('chmod 700 ${copy.path}: ${'${made.stderr}'.trim()}');
  }
  return copy.path;
}

/// Installs the system service as an administrator, and keeps what the
/// window needs to reach it.
///
/// The install writes the address, the password and the fingerprint to a file
/// in [configDir] rather than printing them to a terminal nobody has open;
/// that file is moved into the link and deleted.
Future<SystemLink> installSystemService({
  required String exe,
  required String configDir,
  required String http,
  String? copyFrom,
  String os = '',
  Map<String, String>? environment,
  int? uid,
  ProcessRunner run = Process.run,
}) async {
  final out = File('$configDir/system-password.json');
  if (out.existsSync()) out.deleteSync();
  await runElevated(
    exe,
    [
      'service',
      'install',
      '--system',
      '--http=$http',
      if (copyFrom != null) '--copy-from=$copyFrom',
      '--password-out=${out.path}',
    ],
    os: os,
    environment: environment,
    uid: uid,
    run: run,
  );
  return takePasswordOut(out, configDir);
}

/// Removes the system service as an administrator. The library and its
/// config file stay where the service kept them; only the window's link goes.
Future<void> uninstallSystemService({
  required String exe,
  required String configDir,
  String os = '',
  Map<String, String>? environment,
  ProcessRunner run = Process.run,
}) async {
  await runElevated(
    exe,
    ['service', 'uninstall', '--system'],
    os: os,
    environment: environment,
    run: run,
  );
  // Asked rather than taken from the exit: a link forgotten while the
  // service still runs is a window that starts into its port.
  if ((await ServiceCli(exe, run: run).status(system: true)).installed) {
    throw Exception(
      'The system service is still installed; nothing was changed. '
      'See summareader-sync service status --system.',
    );
  }
  forgetSystemLink(configDir);
}

/// Runs the server's command as an administrator, and says what it said when
/// it fails. On Windows the elevated process has a console of its own and
/// what it said is gone with it; the caller checks for what it should have
/// left instead.
Future<void> runElevated(
  String exe,
  List<String> args, {
  String os = '',
  Map<String, String>? environment,
  int? uid,
  ProcessRunner run = Process.run,
}) async {
  final system = os.isEmpty ? Platform.operatingSystem : os;
  final env = environment ?? Platform.environment;
  final argv = elevatedArgv(
    system,
    system == 'linux' ? stageForRoot(exe, env) : exe,
    args,
    uid: uid ?? (system == 'macos' ? _ownUid() : null),
  );
  final result = await run(argv.first, argv.sublist(1));
  if (result.exitCode == 0) return;
  final said = '${result.stderr}${result.stdout}'.trim();
  throw Exception(
    'summareader-sync ${args.join(' ')}: '
    '${said.isEmpty ? 'exit ${result.exitCode}' : said}',
  );
}

int? _ownUid() =>
    int.tryParse('${Process.runSync('id', ['-u']).stdout}'.trim());

/// Reads what `--password-out` wrote into the link, and deletes the file
/// whatever it held: the password is kept in one place, not two.
SystemLink takePasswordOut(File out, String configDir) {
  if (!out.existsSync()) {
    throw Exception(
      'The install did not finish, so there is no system service to manage. '
      'Nothing of this window was changed; its own server can be started '
      'again.',
    );
  }
  try {
    final link = SystemLink.fromJson(
      jsonDecode(out.readAsStringSync()) as Map<String, dynamic>,
    );
    saveSystemLink(configDir, link);
    return link;
  } finally {
    out.deleteSync();
  }
}

/// The fingerprint of the certificate whatever is at [address] presents, or
/// null when nothing answers over TLS. Trusted on first use: it is shown to
/// the person before it is kept, and every connection after is pinned to it.
Future<String?> presentedFingerprint(String address) async {
  String? seen;
  final client = HttpClient(context: SecurityContext(withTrustedRoots: false))
    ..connectionTimeout = const Duration(seconds: 3)
    ..badCertificateCallback = (cert, _, _) {
      seen = sha256.convert(cert.der).toString();
      return false;
    };
  try {
    final request = await client.getUrl(Uri.parse('$address/instance'));
    await (await request.close()).drain<void>();
  } on Object {
    // Refused on purpose once the certificate was seen, which is the
    // ordinary end of this; or nothing there, which leaves [seen] null.
  } finally {
    client.close(force: true);
  }
  return seen;
}

/// Whether the system service in [link] answers on the port [bind] would
/// take. The port alone: a service bound to every address holds it on each
/// of them, and two servers on one library is what this exists to prevent.
Future<bool> systemAnswers(SystemLink? link, String bind) async {
  if (link == null) return false;
  final port = Uri.parse(link.address).port;
  if ('$port' != splitBind(bind).$2.trim()) return false;
  final client = IOClient(pinnedClient(link.fingerprint));
  try {
    return await ServerApi(
          client,
          Uri.parse(link.address),
          link.password,
        ).text('/instance') !=
        null;
  } on Object {
    return false;
  } finally {
    client.close();
  }
}

/// What a pairing code for the system service is drawn from: the address it
/// binds, from its own settings, and the addresses to offer. The window's own
/// dialog offers this machine's addresses for a service bound to all of them;
/// a service bound to loopback alone is reachable on loopback alone.
({String addr, List<LanAddr> lan}) systemCodeHosts(
  String bind,
  List<LanAddr> lan,
) {
  final (host, _) = splitBind(bind);
  return (addr: bind, lan: isLoopbackHost(host) ? [LanAddr(host)] : lan);
}

/// The install dialog: where the service listens, and whether this library
/// goes with it. Null when it was cancelled.
Future<({String http, bool copy})?> askToInstallSystemService(
  BuildContext context,
) async {
  // Left to the collector rather than disposed: the dialog's route is still
  // fading out, and drawing, when showConsoleDialog returns.
  final address = TextEditingController(text: '0.0.0.0:8099');
  var copy = false;
  ({String http, bool copy})? answer;

  await showConsoleDialog(
    context,
    'Run from boot',
    StatefulBuilder(
      builder: (dialogContext, setState) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'A service of this machine rather than of your account. This '
            'window then manages it the way it would a server elsewhere: its '
            'settings are the server\'s own, and Start and Stop are the '
            'system\'s.',
            style: Ar.bodyStyle(13.5, color: Ar.dim(0.75), height: 1.6),
          ),
          const SizedBox(height: 14),
          Text('Address', style: Ar.bodyStyle(14)),
          const SizedBox(height: 6),
          ArField(controller: address, background: Ar.neutral100),
          const SizedBox(height: 10),
          Row(
            children: [
              Checkbox(
                value: copy,
                onChanged: (value) => setState(() => copy = value ?? false),
              ),
              Flexible(
                child: Text(
                  'Copy this library to it',
                  style: Ar.bodyStyle(13.5),
                ),
              ),
            ],
          ),
          Text(
            'The server this window runs is stopped first. Without the copy '
            'the service starts with an empty library.',
            style: Ar.bodyStyle(12.5, color: Ar.dim(0.6), height: 1.5),
          ),
          const SizedBox(height: 10),
          Text(
            'Needs administrator rights. The server will then run from boot, '
            'before anyone logs in.',
            style: Ar.bodyStyle(13, color: Ar.dim(0.75), height: 1.5),
          ),
          const SizedBox(height: 18),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              PillButton(
                label: 'Cancel',
                onTap: () => Navigator.of(dialogContext).pop(),
              ),
              const SizedBox(width: 9),
              PrimaryButton(
                label: 'Install',
                onTap: () {
                  final http = address.text.trim();
                  answer = (
                    http: http.isEmpty ? '0.0.0.0:8099' : http,
                    copy: copy,
                  );
                  Navigator.of(dialogContext).pop();
                },
              ),
            ],
          ),
        ],
      ),
    ),
    done: false,
  );

  return answer;
}

/// What the install made: where the web page is, and its password, once.
/// The window keeps both, so this is the person's copy rather than the only
/// one.
Future<void> showSystemPassword(BuildContext context, SystemLink link) =>
    showConsoleDialog(
      context,
      'The server runs from boot',
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'Its web page is at ${link.address}, and asks for this password:',
            style: Ar.bodyStyle(13.5, color: Ar.dim(0.75), height: 1.6),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: SelectableText(
                  link.password,
                  style: Ar.bodyStyle(14, weight: FontWeight.w600),
                ),
              ),
              PillButton(
                label: 'Copy',
                icon: Icons.copy,
                height: 34,
                onTap: () => copySecret(link.password),
              ),
            ],
          ),
          if (link.fingerprint.isNotEmpty) ...[
            const SizedBox(height: 10),
            SelectableText(
              'Certificate fingerprint (SHA-256): '
              '${displayFingerprint(link.fingerprint)}',
              style: Ar.bodyStyle(12, color: Ar.dim(0.6), height: 1.5),
            ),
          ],
        ],
      ),
    );

/// Asked once when a system service is installed and the window has no link
/// to it: an install from a terminal, or a window on a new account. The
/// address and the password are what the install printed; the certificate is
/// learned from the server, by [learn], and shown before it is kept.
///
/// Asked again, from [from], when the service runs and its link does not
/// answer: its address was changed, most likely, in its own settings.
Future<SystemLink?> askForSystemLink(
  BuildContext context, {
  Future<String?> Function(String address) learn = presentedFingerprint,
  String from = 'https://127.0.0.1:8099',
}) async {
  final address = TextEditingController(text: from);
  final password = TextEditingController();
  var shown = false;
  String? fingerprint;
  String? said;
  SystemLink? answer;

  await showConsoleDialog(
    context,
    'Connect to the system service',
    StatefulBuilder(
      builder: (dialogContext, setState) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'A system service runs the server on this machine, and this window '
            'cannot reach it. The address and the web page password are what '
            'its install printed, or what they were changed to since.',
            style: Ar.bodyStyle(13.5, color: Ar.dim(0.75), height: 1.6),
          ),
          const SizedBox(height: 14),
          Text('Address', style: Ar.bodyStyle(14)),
          const SizedBox(height: 6),
          // A certificate is learned for one address; another is asked anew.
          ArField(
            controller: address,
            background: Ar.neutral100,
            onChanged: (_) => setState(() => fingerprint = null),
          ),
          const SizedBox(height: 10),
          Text('Web page password', style: Ar.bodyStyle(14)),
          const SizedBox(height: 6),
          // Masked like the window's own password row, with the same Show.
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: password,
                  obscureText: !shown,
                  autofillHints: const [AutofillHints.password],
                ),
              ),
              const SizedBox(width: 8),
              PillButton(
                label: shown ? 'Hide' : 'Show',
                height: 34,
                onTap: () => setState(() => shown = !shown),
              ),
            ],
          ),
          if (fingerprint case final seen?) ...[
            const SizedBox(height: 12),
            SelectableText(
              'It presents this certificate (SHA-256): '
              '${displayFingerprint(seen)}. Compare it with the one the '
              'install printed before trusting it.',
              style: Ar.bodyStyle(12.5, color: Ar.dim(0.75), height: 1.5),
            ),
          ],
          if (said case final message?) ...[
            const SizedBox(height: 10),
            Text(
              message,
              style: Ar.bodyStyle(12.5, color: Ar.accent800, height: 1.5),
            ),
          ],
          const SizedBox(height: 18),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              PillButton(
                label: 'Not now',
                onTap: () => Navigator.of(dialogContext).pop(),
              ),
              const SizedBox(width: 9),
              PrimaryButton(
                label: fingerprint == null ? 'Connect' : 'Trust and save',
                onTap: () async {
                  final at = address.text.trim();
                  if (password.text.trim().isEmpty) {
                    setState(() => said = 'The password is needed too.');
                    return;
                  }
                  if (fingerprint == null) {
                    final seen = await learn(at);
                    setState(() {
                      fingerprint = seen;
                      said = seen == null
                          ? 'Nothing answered at $at over https.'
                          : null;
                    });
                    return;
                  }
                  answer = SystemLink(
                    address: at,
                    password: password.text.trim(),
                    fingerprint: fingerprint!,
                  );
                  Navigator.of(dialogContext).pop();
                },
              ),
            ],
          ),
        ],
      ),
    ),
    done: false,
  );

  return answer;
}
