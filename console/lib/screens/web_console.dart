import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:summareader_ui/summareader_ui.dart';

import 'api.dart';
import 'console_view.dart';
import 'device_dialogs.dart';
import 'pairing_dialogs.dart';
import 'session.dart';
import 'settings_section.dart';
import 'wipe_section.dart';

/// The console as the server's own web page draws it: the operator password
/// first, then the window's Status and Devices, with deleting the synced data
/// beneath them.
///
/// Storage is handed in as two functions rather than reached for, so this
/// file compiles for every platform and the tests can watch what is kept.
class WebConsole extends StatefulWidget {
  const WebConsole({
    super.key,
    required this.client,
    required this.base,
    required this.load,
    required this.save,
    this.now = DateTime.now,
  });

  final http.Client client;

  /// The server, which is wherever the page was loaded from.
  final Uri base;

  /// The kept session as [Session.encode] wrote it, or null.
  final String? Function() load;

  /// Keeps a session, or forgets it on null.
  final void Function(String? value) save;

  final DateTime Function() now;

  @override
  State<WebConsole> createState() => _WebConsoleState();
}

class _WebConsoleState extends State<WebConsole> with WidgetsBindingObserver {
  final _password = TextEditingController();

  /// Signed in when both are set.
  Session? _session;
  ServerApi? _api;

  /// A sign-in waiting for the server's answer.
  bool _busy = false;

  /// A kept password being tried, during which the login card is not drawn:
  /// it would flash up on every reload only to vanish again.
  bool _resuming = false;
  String? _loginError;

  String? _fingerprint;
  int _libraries = 0;
  List<PairedDevice> _paired = const [];
  List<ServerLibrary> _libraryRows = const [];
  int _entries = 0;
  int _bytes = 0;
  DateTime? _statsAt;

  /// Why the last refresh failed. Cleared by the next one that does not.
  String? _refreshError;

  /// Why the last button failed. Kept apart from [_refreshError] so the next
  /// refresh, a few seconds later, does not wipe it before it is read.
  String? _actionError;

  // The window reads its counts every thirty seconds; the page every five, as
  // it did before, so a device that is syncing shows its entries climb.
  late final _poll = Poll(
    () => unawaited(_refresh()),
    every: const Duration(seconds: 5),
  );
  Timer? _idleCheck;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final stored = widget.load();
    final kept = Session.decode(stored);
    if (kept == null || kept.expired(widget.now())) {
      if (stored != null) widget.save(null);
    } else {
      _resuming = _busy = true;
      unawaited(_enter(kept.password));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll.stop();
    _idleCheck?.cancel();
    _password.dispose();
    super.dispose();
  }

  /// A hidden tab has nobody reading it, as a minimised window has not.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_api != null) _poll.lifecycle(state);
  }

  /// Asks the server who we are with the password in hand, and opens the page
  /// when it agrees. Used by Continue and by a reload that found a kept
  /// password.
  Future<void> _enter(String password) async {
    final (status, body) = await ServerApi(
      widget.client,
      widget.base,
      password,
    ).send('GET', '/operator/pairing');
    if (!mounted) return;
    if (status != 200 || body == null) {
      if (status == 401) widget.save(null);
      setState(() {
        _busy = false;
        _resuming = false;
        _loginError = switch (status) {
          401 => 'Wrong password.',
          0 => 'The server did not answer.',
          _ => 'The server said $status.',
        };
      });
      return;
    }
    final minutes = (body['idle_minutes'] as num?)?.toInt() ?? 0;
    final session = Session(
      password,
      Duration(minutes: minutes > 0 ? minutes : 60),
      widget.now(),
    );
    widget.save(session.encode());
    _password.clear();
    setState(() {
      _busy = false;
      _resuming = false;
      _session = session;
      _fingerprint = body['fingerprint'] as String?;
      _libraries = (body['libraries'] as num?)?.toInt() ?? 0;
      _api = ServerApi(
        widget.client,
        widget.base,
        password,
        // A password that stopped working, because the token was changed,
        // logs out rather than leaving every button failing.
        onUnauthorized: _logout,
      );
    });
    await _refresh();
    // A 401 on that first refresh has already logged out, and a timer started
    // now would outlive the session.
    if (!mounted || _api == null) return;
    _poll.start();
    _idleCheck?.cancel();
    _idleCheck = Timer.periodic(
      const Duration(seconds: 30),
      (_) => _checkIdle(),
    );
  }

  /// Read from storage rather than from memory, so that use of the page in
  /// another tab keeps this one signed in, and Log out in another tab signs
  /// this one out too.
  void _checkIdle() {
    final kept = Session.decode(widget.load());
    if (kept == null || kept.expired(widget.now())) _logout();
  }

  /// A click or a key press. A refresh is not one: it must not hold off the
  /// idle logout of a tab left open and unattended.
  void _touch() {
    final session = _session?.touched(widget.now());
    if (session == null) return;
    _session = session;
    widget.save(session.encode());
  }

  void _logout() {
    if (_api == null) return;
    widget.save(null);
    _poll.stop();
    _idleCheck?.cancel();
    // A dialog left open would outlive the sign-in, and the pairing one shows
    // a live token.
    Navigator.of(context).popUntil((route) => route.isFirst);
    setState(() {
      _session = null;
      _api = null;
      _paired = const [];
      _refreshError = null;
      _actionError = null;
    });
  }

  Future<void> _refresh() async {
    final api = _api;
    if (api == null) return;
    final (status, body) = await api.send('GET', '/operator/devices');
    // The label depends on it and a library can appear or empty out from
    // another device; kept as it was when the answer is not one.
    final count = (await api.getJson('/operator/pairing'))?['libraries'];
    // Signed out while it was asked, by this answer's own 401 or otherwise.
    if (!mounted || _api != api) return;
    if (status != 200 || body == null) {
      setState(
        () => _refreshError = status == 0
            ? 'The server did not answer.'
            : 'The server said $status.',
      );
      return;
    }
    setState(() {
      _refreshError = null;
      if (count is num) _libraries = count.toInt();
      _paired = [
        for (final device in body['devices'] as List? ?? const [])
          if (device is Map<String, dynamic>) PairedDevice.fromJson(device),
      ];
      _libraryRows = ServerLibrary.listIn(body);
      _entries = (body['entries'] as num?)?.toInt() ?? 0;
      _bytes = (body['bytes'] as num?)?.toInt() ?? 0;
      _statsAt = DateTime.tryParse(body['computed_at'] as String? ?? '');
    });
  }

  /// A Cancel unused codes in progress, during which another press is ignored.
  bool _cancelling = false;

  /// Forgets every code that was shown and never used, one by one through the
  /// route a single Forget uses; a failure is shown once, on the error line.
  ///
  /// The list is asked for afresh rather than taken from the screen, which can
  /// be seconds old: a removal cannot be undone, and a phone that used its code
  /// since the last refresh would lose its token.
  Future<void> _cancelUnused(ServerApi api) async {
    if (_cancelling) return;
    _cancelling = true;
    String? failed;
    try {
      final (status, body) = await api.send('GET', '/operator/devices');
      if (status != 200 || body == null) {
        failed = status == 0
            ? 'The server did not answer.'
            : 'The server said $status.';
      } else {
        for (final device in body['devices'] as List? ?? const []) {
          if (device is! Map<String, dynamic>) continue;
          final row = PairedDevice.fromJson(device);
          if (!row.unused) continue;
          // Every device is tried; the first failure is the one that is shown.
          final error = await api.remove(row.id);
          failed ??= error;
        }
      }
    } finally {
      _cancelling = false;
    }
    if (!mounted || _api != api) return;
    await _refresh();
    if (failed != null && mounted) setState(() => _actionError = failed);
  }

  /// The server makes the library or the token, and the code with it; the
  /// page has no name field, so every device starts as "A new device" and is
  /// renamed from its row.
  Future<void> _pair() async {
    final api = _api;
    if (api == null) return;
    setState(() => _actionError = null);
    final (status, body) = await api.send('POST', '/operator/pairing', {
      'label': 'A new device',
    });
    // A 401 logs out; its body must not outlive the session as an error.
    if (!mounted || _api != api) return;
    final token = status == 200 ? _deviceToken(body?['payload']) : null;
    if (body == null || token == null) {
      final error = body?['error'];
      setState(
        () => _actionError = error is String && error.isNotEmpty
            ? error
            : status == 0
            ? 'The server did not answer.'
            : 'The server said $status.',
      );
      return;
    }
    unawaited(_refresh());
    await showServerCode(
      context,
      server: body['server'] as String? ?? '',
      token: token,
      fingerprint: body['fingerprint'] as String?,
      first: body['first'] == true,
    );
  }

  /// The token inside the code the server drew, which the dialog shows on its
  /// own for typing in by hand.
  static String? _deviceToken(Object? payload) {
    if (payload is! String) return null;
    try {
      return switch (jsonDecode(payload)) {
        {'device_token': final String token} => token,
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }

  void _submit() {
    final password = _password.text;
    if (password.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _loginError = null;
    });
    unawaited(_enter(password));
  }

  @override
  Widget build(BuildContext context) {
    final api = _api;
    if (api != null) return _page(api);
    if (_resuming) return const SizedBox.shrink();
    return _login();
  }

  Widget _page(ServerApi api) => Listener(
    onPointerDown: (_) => _touch(),
    child: Focus(
      autofocus: true,
      onKeyEvent: (_, _) {
        _touch();
        return KeyEventResult.ignored;
      },
      child: ConsoleView(
        state: ConsoleState(
          dir: '',
          addr: widget.base.authority,
          desktop: false,
          running: true,
          fingerprint: _fingerprint,
          devices: _paired.where((d) => d.paired).length,
          libraries: _libraries,
          entries: _entries,
          bytes: _bytes,
          statsAt: _statsAt,
          paired: _paired,
          libraryRows: _libraryRows,
          error: _refreshError ?? _actionError,
        ),
        onPair: _pair,
        onRename: (device) => askRename(
          context,
          device,
          rename: (label) => api.rename(device.id, label),
          done: _refresh,
        ),
        onRevoke: (device) => askRevoke(
          context,
          device,
          revoke: () => api.revoke(device.id),
          done: _refresh,
        ),
        // No question asked, as in the window: it undoes something, and one
        // press undoes it again.
        onResume: (device) async {
          await api.resume(device.id);
          await _refresh();
        },
        onRemove: (device) => askRemove(
          context,
          device,
          remove: () => api.remove(device.id),
          done: _refresh,
        ),
        onCancelUnused: () => _cancelUnused(api),
        onLogout: _logout,
        // The page has no separate settings view, so the section sits with
        // the other things that are not the device list.
        footer: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SettingsSection(api: api, onUnauthorized: _logout),
            WipeSection(api: api, done: _refresh),
          ],
        ),
      ),
    ),
  );

  Widget _login() => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(26),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: AutofillGroup(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'SummaReader Sync Server',
                style: Ar.headingStyle(28, forText: 'SummaReader Sync Server'),
              ),
              const SizedBox(height: 18),
              Text('Operator password', style: Ar.bodyStyle(14)),
              const SizedBox(height: 8),
              TextField(
                controller: _password,
                obscureText: true,
                autofocus: true,
                autofillHints: const [AutofillHints.password],
                onSubmitted: (_) => _submit(),
              ),
              const SizedBox(height: 16),
              PrimaryButton(label: 'Continue', onTap: _busy ? null : _submit),
              if (_loginError case final error?) ...[
                const SizedBox(height: 12),
                Text(error, style: Ar.bodyStyle(13.5, color: Ar.accent800)),
              ],
            ],
          ),
        ),
      ),
    ),
  );
}
