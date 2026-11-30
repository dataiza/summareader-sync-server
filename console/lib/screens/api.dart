import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:http/http.dart' as http;

/// One paired device, as /overview reports it.
class PairedDevice {
  const PairedDevice({
    required this.id,
    this.label = '',
    this.revoked = false,
    this.lastSeen = '',
    this.client = '',
    this.entries = 0,
  });

  factory PairedDevice.fromJson(Map<String, dynamic> json) => PairedDevice(
    id: json['id'] as String? ?? '',
    label: json['label'] as String? ?? '',
    revoked: json['revoked'] as bool? ?? false,
    lastSeen: json['last_seen'] as String? ?? '',
    client: json['client'] as String? ?? '',
    entries: (json['entries'] as num?)?.toInt() ?? 0,
  );

  final String id;
  final String label;
  final bool revoked;
  final String lastSeen;

  /// Which build of the app it last said it was, already as the server
  /// words it (card 1004); empty until it has said.
  final String client;
  final int entries;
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
    Map<String, String>? body,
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
    Map<String, String>? body,
  ) async {
    final post = method == 'POST';
    try {
      final url = _base.replace(path: path);
      final headers = {
        'Authorization': 'Bearer $_token',
        if (post) 'Content-Type': 'application/json',
      };
      final response =
          await (post
                  ? _client.post(url, headers: headers, body: jsonEncode(body))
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
