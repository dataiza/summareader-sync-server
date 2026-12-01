import 'package:flutter/material.dart';
import 'package:summareader_ui/summareader_ui.dart';

import 'api.dart';

const _labels = {
  'http': 'Address and port',
  'public_url': 'Public address',
  'pair_idle_minutes': 'Log out after (minutes)',
  'name': 'Name',
  'dir': 'Data folder',
  'operator_token': 'Web page password',
  'metrics_token': 'Metrics password',
  'tls_cert': 'Certificate',
  'tls_key': 'Certificate key',
  'insecure_http': 'Plain http too',
  'no_announce': 'Not announced on the network',
  'announce_ip': 'Announced address',
  'hold_seconds': 'Hold (seconds)',
};

/// The server's settings, read from and saved to its config file over the
/// operator API. The server decides what may change; this only asks, and says
/// who owns what it will not change. Shared by the web page and the window.
class SettingsSection extends StatefulWidget {
  const SettingsSection({
    super.key,
    required this.api,
    required this.onUnauthorized,
    this.omit = const {},
  });

  final ServerApi api;

  /// Called on a 401, so the screen can send the person back to sign in.
  final VoidCallback onUnauthorized;

  /// Keys not drawn at all. The window edits the address in its own control,
  /// and two editors for one value on one screen disagree.
  final Set<String> omit;

  @override
  State<SettingsSection> createState() => _SettingsSectionState();
}

class _SettingsSectionState extends State<SettingsSection> {
  ServerConfig? _config;
  bool _failed = false;
  final _fields = <String, TextEditingController>{};
  String? _said;
  String? _error;
  String? _errorKey;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final field in _fields.values) {
      field.dispose();
    }
    super.dispose();
  }

  /// [keep] are fields just saved, left as typed: the server answers with
  /// what it runs, which is the old value until it restarts.
  Future<void> _load({Set<String> keep = const {}}) async {
    final config = await widget.api.config(
      onUnauthorized: widget.onUnauthorized,
    );
    if (!mounted) return;
    setState(() {
      _config = config;
      _failed = config == null;
      for (final row in config?.settings ?? const <SettingRow>[]) {
        if (!row.editable || keep.contains(row.key)) continue;
        (_fields[row.key] ??= TextEditingController()).text = _text(row);
      }
    });
  }

  static String _text(SettingRow row) => '${row.value ?? ''}';

  Future<void> _save() async {
    final changed = <String, Object?>{};
    for (final row in _config!.settings) {
      final text = _fields[row.key]?.text.trim();
      if (!row.editable || text == null || text == _text(row)) continue;
      // A number the server wants as a number; anything else goes as typed and
      // is refused with a sentence.
      changed[row.key] = row.value is num ? (int.tryParse(text) ?? text) : text;
    }
    if (changed.isEmpty) return;
    final error = await widget.api.saveConfig(
      changed,
      onUnauthorized: widget.onUnauthorized,
    );
    if (!mounted) return;
    setState(() {
      _error = error?.$1;
      _errorKey = error?.$2;
      _said = null;
    });
    if (error != null) return;
    await _load(keep: changed.keys.toSet());
    if (!mounted) return;
    final running = [
      for (final row in _config?.settings ?? const <SettingRow>[])
        if (changed.containsKey(row.key))
          '${_labels[row.key] ?? row.key} ${_text(row).isEmpty ? 'unset' : _text(row)}',
    ];
    setState(
      () => _said =
          'Saved. Takes effect when the server restarts; until then it runs '
          'with ${running.join(', ')}.',
    );
  }

  Widget _row(SettingRow row) {
    final label = _labels[row.key] ?? row.key;
    final note = switch (row.source) {
      _ when row.editable => null,
      'env' => 'Set by the environment — on Kubernetes, the Helm chart.',
      'flag' => 'Set on the command line.',
      _ when row.set != null => null,
      _ =>
        'Change this on the machine itself: in the window, the config file '
            'or the command line.',
    };
    final shown = row.set != null
        ? (row.set! ? 'Set' : 'Not set')
        : '${row.value ?? ''}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: Ar.bodyStyle(14)),
        const SizedBox(height: 6),
        if (row.editable)
          ArField(controller: _fields[row.key]!, background: Ar.neutral100)
        else ...[
          Text(shown, style: Ar.bodyStyle(13.5)),
          if (note != null)
            Text(note, style: Ar.bodyStyle(12.5, color: Ar.dim(0.6))),
        ],
        if (_error != null && _errorKey == row.key)
          Text(_error!, style: Ar.bodyStyle(12.5, color: Ar.accent800)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final config = _config;
    return Padding(
      padding: const EdgeInsets.only(bottom: 30),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Settings', style: Ar.headingStyle(19, forText: 'Settings')),
          const SizedBox(height: 4),
          Text(
            'What this server runs with, and which of it this page may change.',
            style: Ar.bodyStyle(13.5, color: Ar.dim(0.6), height: 1.5),
          ),
          const SizedBox(height: 14),
          if (config == null)
            Text(
              _failed ? 'The settings could not be read.' : 'Reading…',
              style: Ar.bodyStyle(13.5),
            )
          else ...[
            for (final row in config.settings.where(
              (row) => !widget.omit.contains(row.key),
            )) ...[_row(row), const SizedBox(height: 14)],
            if (config.settings.any(
              (row) => row.editable && !widget.omit.contains(row.key),
            ))
              PillButton(label: 'Save', height: 40, onTap: _save),
            if (_said case final said?) ...[
              const SizedBox(height: 10),
              Text(said, style: Ar.bodyStyle(13.5)),
            ],
            if (_error case final error? when _errorKey == null) ...[
              const SizedBox(height: 10),
              Text(error, style: Ar.bodyStyle(13.5, color: Ar.accent800)),
            ],
          ],
        ],
      ),
    );
  }
}
