import 'dart:convert';

/// What the QR code carries: the address of this server, its certificate's
/// fingerprint, and a one-time server code. Never a token, and never a key.
///
/// A device that scans it spends the code on `POST /accounts`, which makes its
/// library on this server and pairs it in the same step (card 1199). The app's
/// own pairing code carries the library's master key, and scanning one of
/// those means "join this library"; the server has never held that key, so a
/// device joins an existing library with the app's code and not with this.
///
/// The shape is a contract with the app and with the server's own copy in
/// invites.go; a renamed field is a phone that refuses to scan. Version 3,
/// because an app that only knows version 2 would look for a token here and
/// should say it does not know the code rather than misread it.
String invitePayload(String serverUrl, String code, {String? fingerprint}) =>
    jsonEncode({
      'version': 3,
      'server': serverUrl,
      'invite': code,
      'server_fingerprint': ?fingerprint,
    });

/// The code as a person reads it off the screen: two groups of four.
String groupedInvite(String code) =>
    code.length == 8 ? '${code.substring(0, 4)}-${code.substring(4)}' : code;

/// The one pairing button, on both screens, whatever the server holds. A
/// server code always makes a new library, so the button names that rather
/// than the device. Card 1201.
const addButtonText = 'Connect a library';

/// The line under it.
const addButtonHint =
    'Shows a code a device spends to bring one of its libraries to this '
    'server.';
