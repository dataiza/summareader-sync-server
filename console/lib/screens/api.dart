import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:http/http.dart' as http;

/// One paired device, as /overview reports it.
class PairedDevice {
  const PairedDevice({
    required this.id,
    this.account = '',
    this.label = '',
    this.revoked = false,
    this.lastSeen = '',
    this.client = '',
    this.entries = 0,
  });

  factory PairedDevice.fromJson(Map<String, dynamic> json) => PairedDevice(
    id: json['id'] as String? ?? '',
    account: json['account'] as String? ?? '',
    label: json['label'] as String? ?? '',
    revoked: json['revoked'] as bool? ?? false,
    lastSeen: json['last_seen'] as String? ?? '',
    client: json['client'] as String? ?? '',
    entries: (json['entries'] as num?)?.toInt() ?? 0,
  );

  final String id;

  /// The library it syncs, by the server's id for it.
  final String account;
  final String label;
  final bool revoked;
  final String lastSeen;

  /// Paired once the server has heard from it: a code that was shown and
  /// closed has a token and a row, and nothing else, so `last_seen` is still
  /// empty. A device that was stopped before it ever connected is the same.
  bool get paired => lastSeen.isNotEmpty;

  /// A code that was shown and never used, and has not been stopped.
  bool get unused => !paired && !revoked;

  /// Which build of the app it last said it was, already as the server
  /// words it (card 1004); empty until it has said.
  final String client;
  final int entries;
}

/// One library on the server, as `/operator/devices` lists them, in the order
/// they were made. [label] is the app's name for it, empty until the app sends
/// one and always empty from `/overview`. [devices] counts every row, an unused
/// code included; the screens count the paired ones from the device list.
class ServerLibrary {
  const ServerLibrary({
    required this.id,
    this.label = '',
    this.devices = 0,
    this.entries = 0,
    this.bytes = 0,
  });

  factory ServerLibrary.fromJson(Map<String, dynamic> json) => ServerLibrary(
    id: json['id'] as String? ?? '',
    label: json['label'] as String? ?? '',
    devices: (json['devices'] as num?)?.toInt() ?? 0,
    entries: (json['entries'] as num?)?.toInt() ?? 0,
    bytes: (json['bytes'] as num?)?.toInt() ?? 0,
  );

  /// The libraries in an answer from `/overview` or `/operator/devices`.
  static List<ServerLibrary> listIn(Map<String, dynamic> body) => [
    for (final row in body['libraries'] as List? ?? const [])
      if (row is Map<String, dynamic>) ServerLibrary.fromJson(row),
  ];

  final String id;
  final String label;
  final int devices;
  final int entries;
  final int bytes;
}

/// What `first-device --json` prints: an account, a device, and the one token
/// that device will ever be shown.
class FirstDevice {
  const FirstDevice({
    required this.accountId,
    required this.deviceId,
    required this.token,
  });

  factory FirstDevice.fromJson(Map<String, dynamic> json) => FirstDevice(
    accountId: json['account_id'] as String? ?? '',
    deviceId: json['device_id'] as String? ?? '',
    token: json['token'] as String? ?? '',
  );

  final String accountId;
  final String deviceId;
  final String token;
}

/// One line of `GET /operator/config`. A token's [value] is always null and
/// [set] says whether there is one.
class SettingRow {
  const SettingRow({
    required this.key,
    this.value,
    this.source = 'default',
    this.editable = false,
    this.set,
  });

  factory SettingRow.fromJson(Map<String, dynamic> json) => SettingRow(
    key: json['key'] as String? ?? '',
    value: json['value'],
    source: json['source'] as String? ?? 'default',
    editable: json['editable'] as bool? ?? false,
    set: json['set'] as bool?,
  );

  final String key;
  final Object? value;
  final String source;
  final bool editable;
  final bool? set;
}

class ServerConfig {
  const ServerConfig({required this.path, required this.settings});

  factory ServerConfig.fromJson(Map<String, dynamic> json) => ServerConfig(
    path: json['path'] as String? ?? '',
    settings: [
      for (final row in json['settings'] as List? ?? const [])
        if (row is Map<String, dynamic>) SettingRow.fromJson(row),
    ],
  );

  final String path;
  final List<SettingRow> settings;
}

/// Every request the console and the web page make of the server, over one
/// [http.Client]. The desktop hands it an IOClient wrapped around a client
/// pinned to the server's certificate; a browser hands it its own. Nothing here
/// may reach for dart:io, because the web build compiles this file.
class ServerApi {
  ServerApi(this._client, this._base, this._token, {this.onUnauthorized});

  final http.Client _client;
  final Uri _base;
  final String _token;

  /// Called on every 401, so a screen can send the person back to sign in.
  final VoidCallback? onUnauthorized;

  /// One request. Status 0 when the server cannot be reached or stops talking;
  /// the body is null when it is not a JSON object.
  ///
  /// The deadline covers the body as well as the headers: an address that
  /// answers and then goes quiet would otherwise leave a poll tick, or a
  /// button, waiting for as long as it cared to.
  Future<(int, Map<String, dynamic>?)> send(
    String method,
    String path, [
    Map<String, Object?>? body,
  ]) async {
    final (status, text) = await _exchange(method, path, body);
    if (status == 401) onUnauthorized?.call();
    return (status, _object(text));
  }

  /// The body of a 200, else null. For `/metrics` and `/instance`, which are
  /// not JSON.
  Future<String?> text(String path) async {
    final (status, text) = await _exchange('GET', path, null);
    if (status == 401) onUnauthorized?.call();
    return status == 200 ? text : null;
  }

  /// The decoded body of a 200, else null.
  Future<Map<String, dynamic>?> getJson(String path) async {
    final (status, body) = await send('GET', path);
    return status == 200 ? body : null;
  }

  /// Renames a device. Null when the server took it, otherwise a sentence to
  /// show: somebody pressed a button and "the name is already used" is the
  /// answer they most need.
  Future<String?> rename(String device, String label) =>
      _operate('/operator/rename', {'device': device, 'label': label});

  /// Stops a device syncing. Reversible, see [resume].
  Future<String?> revoke(String device) =>
      _operate('/operator/revoke', {'device': device});

  /// Lets a stopped device sync again.
  Future<String?> resume(String device) =>
      _operate('/operator/resume', {'device': device});

  /// Forgets a device entirely. Its token goes with it.
  Future<String?> remove(String device) =>
      _operate('/operator/remove', {'device': device});

  /// Enrols another device and hands back its token.
  Future<FirstDevice?> enrol(String label) async {
    final (status, body) = await send('POST', '/operator/enroll', {
      'label': label,
    });
    return status == 200 && body != null ? FirstDevice.fromJson(body) : null;
  }

  /// The server's settings and which layer decided each, or null when it
  /// cannot be read. [onUnauthorized] is for a caller that is not the one the
  /// api was built for: it hears of a 401 as well.
  Future<ServerConfig?> config({VoidCallback? onUnauthorized}) async {
    final (status, body) = await send('GET', '/operator/config');
    if (status == 401) onUnauthorized?.call();
    return status == 200 && body != null ? ServerConfig.fromJson(body) : null;
  }

  /// Saves settings to the config file. Null when the server took them,
  /// otherwise the sentence it gave, or one of ours, with the key the server
  /// says it is about (null when it names none).
  Future<(String, String?)?> saveConfig(
    Map<String, Object?> values, {
    VoidCallback? onUnauthorized,
  }) async {
    final (status, json) = await send('PUT', '/operator/config', values);
    if (status == 401) onUnauthorized?.call();
    if (status == 200) return null;
    if (status == 0) return ('could not reach the server', null);
    final message = json?['error'];
    final key = json?['key'];
    if (message is String && message.isNotEmpty) {
      return (message, key is String && key.isNotEmpty ? key : null);
    }
    return ('the server refused that ($status)', null);
  }

  Future<String?> _operate(String path, Map<String, String> body) async {
    final (status, json) = await send('POST', path, body);
    if (status == 200) return null;
    if (status == 0) return 'could not reach the server';
    final message = json?['error'];
    if (message is String && message.isNotEmpty) return message;
    return 'the server refused that ($status)';
  }

  Future<(int, String)> _exchange(
    String method,
    String path,
    Map<String, Object?>? body,
  ) async {
    final post = method != 'GET';
    try {
      final url = _base.replace(path: path);
      final headers = {
        'Authorization': 'Bearer $_token',
        if (post) 'Content-Type': 'application/json',
      };
      final response =
          await (post
                  ? _client
                        .send(
                          http.Request(method, url)
                            ..headers.addAll(headers)
                            ..body = jsonEncode(body),
                        )
                        .then(http.Response.fromStream)
                  : _client.get(url, headers: headers))
              .timeout(Duration(seconds: post ? 5 : 4));
      return (response.statusCode, utf8.decode(response.bodyBytes));
    } on Exception {
      return (0, '');
    }
  }

  static Map<String, dynamic>? _object(String text) {
    try {
      final decoded = jsonDecode(text);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }
}
