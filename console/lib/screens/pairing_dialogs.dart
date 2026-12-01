import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:summareader_ui/summareader_ui.dart';

import 'addresses.dart';
import 'api.dart';
import 'focusable.dart';
import 'format.dart';
import 'pairing.dart';

/// The shell every dialog in this console sits in, so they read as pages of it
/// rather than as whatever the platform's dialog looks like.
///
/// [done] is the shell's own dismiss button, which is right for a dialog that
/// only shows something — a token, a QR code — and wrong for one that asks a
/// question. Those supply their own buttons, and a Done beside them is a third
/// button meaning "whichever of these two is the quiet one", which is exactly
/// the thing a dialog must not leave anybody guessing about.
Future<void> showConsoleDialog(
  BuildContext context,
  String title,
  Widget body, {
  bool done = true,
}) => showDialog<void>(
  context: context,
  builder: (context) => Dialog(
    backgroundColor: Ar.bg,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(Ar.radiusLg),
    ),
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 560),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(26, 26, 26, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(title, style: Ar.headingStyle(22, forText: title)),
            const SizedBox(height: 16),
            body,
            if (done) ...[
              const SizedBox(height: 20),
              Align(
                alignment: Alignment.centerRight,
                child: PrimaryButton(
                  label: 'Done',
                  onTap: () => Navigator.of(context).pop(),
                ),
              ),
            ],
          ],
        ),
      ),
    ),
  ),
);

/// Puts the token somewhere it can be selected and copied, and beside it the
/// same token as a QR code.
///
/// It is shown once and is not recoverable, which is the whole reason this
/// exists: printing it to a terminal nobody has open helps nobody. Two ways
/// into one library — a desktop copies the text, a phone scans the code rather
/// than typing forty-three characters off another screen.
Future<void> showFirstDeviceToken(
  BuildContext context,
  FirstDevice device,
  String addr,
  List<LanAddr> lan, {
  String? fingerprint,
}) {
  final (_, port) = splitBind(addr);
  final hosts = pairingHosts(addr, lan);
  return showConsoleDialog(
    context,
    'Paste this into SummaReader',
    _TokenBody(
      device: device,
      hosts: hosts,
      port: port,
      fingerprint: fingerprint,
    ),
  );
}

/// A code for a device being let back in.
///
/// The same code as the first device's, drawn the same way, under copy that
/// says what it does and does not carry. This button used to print a `curl`
/// line for somebody to copy into a terminal, on the reasoning that a code
/// from here would be useless without the key — which is true of a device
/// that has never held the key, and not true of one that has. Re-pairing a
/// device after a server was rebuilt needs exactly this and nothing else.
Future<void> showDeviceCode(
  BuildContext context,
  FirstDevice device,
  String addr,
  List<LanAddr> lan, {
  String? fingerprint,
}) {
  final (_, port) = splitBind(addr);
  return showConsoleDialog(
    context,
    'For a device that already has this library',
    _TokenBody(
      device: device,
      hosts: pairingHosts(addr, lan),
      port: port,
      keyless: true,
      fingerprint: fingerprint,
    ),
  );
}

/// Copies [secret], and takes it off the clipboard a minute later unless
/// something else has been copied since. Card 1033.
///
/// The clipboard hands its contents to any program that asks, and a pairing
/// code or a token is worth what a password is worth. A minute is enough to
/// paste it; whatever the person copied after it is theirs, and stays.
Future<void> copySecret(String secret) async {
  await Clipboard.setData(ClipboardData(text: secret));
  Timer(const Duration(seconds: 60), () async {
    final now = await Clipboard.getData(Clipboard.kTextPlain);
    if (now?.text == secret) {
      await Clipboard.setData(const ClipboardData(text: ''));
    }
  });
}

/// A code the server has already made, drawn as it sent it.
///
/// The web page has no chooser to offer: the address in the code is the one
/// the browser reached the server on, which is the only address the page can
/// know is right.
Future<void> showServerCode(
  BuildContext context, {
  required String server,
  required String token,
  String? fingerprint,
  required bool first,
}) => showConsoleDialog(
  context,
  first
      ? 'Paste this into SummaReader'
      : 'For a device that already has this library',
  _TokenBody(
    device: FirstDevice(accountId: '', deviceId: '', token: token),
    hosts: const [],
    port: '',
    server: server,
    keyless: !first,
    fingerprint: fingerprint,
  ),
);

class _TokenBody extends StatefulWidget {
  const _TokenBody({
    required this.device,
    required this.hosts,
    required this.port,
    this.server,
    this.keyless = false,
    this.fingerprint,
  });

  final FirstDevice device;
  final List<LanAddr> hosts;
  final String port;

  /// The address to put in the code, when it is already known. Skips the
  /// chooser.
  final String? server;

  /// The server's certificate, which the code carries and the dialog shows.
  /// Null for a server from before certificates. Card 713.
  final String? fingerprint;

  /// Whether to say that this code carries no key. True for every device
  /// after the first, where it is the one thing worth being clear about.
  final bool keyless;

  @override
  State<_TokenBody> createState() => _TokenBodyState();
}

class _TokenBodyState extends State<_TokenBody> {
  // Which address the code names is a question only the person in front of the
  // screen can answer — the machine cannot tell which network the phone is on.
  // So the code is redrawn on every change of the choice rather than drawn
  // once from a guess.
  late var _chosen = widget.hosts.isEmpty ? null : widget.hosts.first;

  @override
  Widget build(BuildContext context) {
    final chosen = _chosen;
    final where = widget.server != null
        ? widget.server!
        : chosen == null
        ? ''
        : reachableUrl(
            '${chosen.ip}:${widget.port}',
            widget.hosts,
            secure: widget.fingerprint != null,
          );
    // With no certificate the code would name http://, and the token in it
    // would cross the network unencrypted. The server makes its certificate
    // on its first start, so this is only an old data folder; loopback never
    // leaves the machine and stays allowed. Card 1033.
    final unencrypted =
        widget.server == null &&
        widget.fingerprint == null &&
        chosen != null &&
        !isLoopbackHost(chosen.ip);
    final payload = where.isEmpty || unencrypted
        ? null
        : pairingPayload(
            where,
            widget.device.token,
            fingerprint: widget.fingerprint,
          );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.keyless) ...[
          Text(
            'This code carries an address and a token. It does not carry the '
            'key — this server has never held one, and cannot.\n\n'
            'So it lets a device back in that already has this library: one '
            'whose server was rebuilt, or that was stopped and is coming '
            'back. A device that has never seen this library still needs a '
            'code from an app that has.',
            style: Ar.bodyStyle(13, color: Ar.dim(0.7), height: 1.55),
          ),
          const SizedBox(height: 16),
        ],
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (payload != null) ...[
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: PairingQr.ground,
                  borderRadius: BorderRadius.circular(Ar.radiusSm),
                ),
                child: FocusableActivate(
                  radius: Ar.radiusSm,
                  cursor: SystemMouseCursors.zoomIn,
                  onActivate: () => _enlarge(context, payload),
                  child: GestureDetector(
                    onTap: () => _enlarge(context, payload),
                    child: Tooltip(
                      message: 'Enlarge the code',
                      child: Semantics(
                        button: true,
                        label: 'Enlarge the code',
                        child: PairingQr(data: payload, size: 180),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 18),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (widget.device.accountId.isNotEmpty) ...[
                    Eyebrow('Account ${widget.device.accountId}'),
                    const SizedBox(height: 8),
                  ],
                  SelectableText(
                    widget.device.token,
                    style: Ar.bodyStyle(13, height: 1.5),
                  ),
                  const SizedBox(height: 10),
                  // The whole code first, because it is what a desktop needs:
                  // it cannot scan its own screen, and the app's pairing-code
                  // box refuses a bare token. The token stays for the case of
                  // typing one in by hand. Card 723.
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (payload != null)
                        PillButton(
                          label: 'Copy code',
                          icon: Icons.copy_all_outlined,
                          onTap: () => copySecret(payload),
                        ),
                      PillButton(
                        label: 'Copy token',
                        icon: Icons.copy_all_outlined,
                        onTap: () => copySecret(widget.device.token),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        if (widget.hosts.length > 1) ...[
          Text(
            'Which address the code names:',
            style: Ar.bodyStyle(12.5, color: Ar.dim(0.6)),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final host in widget.hosts)
                Segment(
                  label: host.toString(),
                  selected: host == chosen,
                  onTap: () => setState(() => _chosen = host),
                ),
            ],
          ),
          const SizedBox(height: 14),
        ],
        Text(
          unencrypted
              ? 'Shown once. No code yet: this server has no certificate, so '
                    'a code would carry the token across the network '
                    'unencrypted. The server makes its certificate on its '
                    'first start; start it once and open this again.'
              : payload == null
              ? 'Shown once. No address on this network to put in a code — '
                    'the server is on loopback, so type the token in by hand.'
              : 'Scan on a phone. On a desktop, use Copy code and paste it '
                    'into the app. Shown once, for $where.',
          style: Ar.bodyStyle(12.5, color: Ar.dim(0.7), height: 1.5),
        ),
        if (widget.fingerprint case final fingerprint?) ...[
          const SizedBox(height: 10),
          // Shown for the case the code cannot cover: a token typed in by
          // hand. The app then shows the fingerprint it was handed on first
          // contact, and this is what to compare it with.
          Text(
            'The server\'s certificate fingerprint (SHA-256). The code '
            'carries it; if you type the token in instead, the app shows a '
            'fingerprint to compare with this one:',
            style: Ar.bodyStyle(12.5, color: Ar.dim(0.7), height: 1.5),
          ),
          const SizedBox(height: 6),
          SelectableText(
            displayFingerprint(fingerprint),
            style: Ar.bodyStyle(12, height: 1.5),
          ),
        ],
        const SizedBox(height: 10),
        Text(
          'This code carries an address and a token, and no key. Anyone who '
          'scans it can append to this library and read what is already '
          'there, so it is worth what a password is worth.',
          style: Ar.bodyStyle(12.5, color: Ar.accent800, height: 1.5),
        ),
      ],
    );
  }
}

/// Answers the question this button used to answer wrongly.
///
/// Pressing it a second time used to mint a second library — a new account, a
/// new token, and no relation to the one the devices are already sharing. It
/// looked like it worked and it synced nothing. What actually adds a device is
/// a pairing code from an app, because that code carries the master key and
/// this server has never held one.
Future<void> showAddDevice(
  BuildContext context,
  int devices,
  String addr,
  List<LanAddr> lan, {
  bool secure = false,
}) {
  final where = reachableUrl(addr, lan, secure: secure).isEmpty
      ? '${secure ? 'https' : 'http'}://$addr'
      : reachableUrl(addr, lan, secure: secure);
  final command =
      'curl -X POST $where/enroll \\\n'
      "  -H 'Authorization: Bearer <a token this account already has>' \\\n"
      '  -d \'{"label":"Phone"}\'';

  return showConsoleDialog(
    context,
    'Add a device',
    Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'This server already holds a library — ${plural(devices, 'device')}.'
          '\n\nA new device joins it by scanning a pairing code in '
          'SummaReader, on a device that is already set up. That code carries '
          'the master key, and the key is what makes the library readable. '
          'This server has never held it and is not supposed to, so there is '
          'nothing here that can replace it.\n\nThe app also asks the server '
          'for the new device\'s own token while it does that. By hand, that '
          'request is:',
          style: Ar.bodyStyle(13, height: 1.6),
        ),
        const SizedBox(height: 14),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: Ar.neutral100,
            borderRadius: BorderRadius.circular(Ar.radiusSm),
          ),
          child: SelectableText(command, style: Ar.bodyStyle(12, height: 1.6)),
        ),
        const SizedBox(height: 10),
        PillButton(
          label: 'Copy',
          icon: Icons.copy_all_outlined,
          onTap: () => Clipboard.setData(ClipboardData(text: command)),
        ),
        const SizedBox(height: 14),
        Text(
          'Creating a first device again would make a second, separate '
          'library — which is why this button is no longer offering to.',
          style: Ar.bodyStyle(12.5, color: Ar.dim(0.7), height: 1.5),
        ),
      ],
    ),
  );
}

/// The one place a pairing QR code is drawn, at both its sizes, so the two
/// cannot drift apart.
class PairingQr extends StatelessWidget {
  const PairingQr({super.key, required this.data, required this.size});

  final String data;
  final double size;

  /// Black on white in both themes, and never taken from the palette. The
  /// dark theme reverses the neutral ramp, so a code drawn from it came out
  /// light on dark, which phone cameras did not recognise as a code at all.
  static const ground = Color(0xFFFFFFFF);
  static const ink = Color(0xFF000000);

  @override
  Widget build(BuildContext context) => QrImageView(
    data: data,
    size: size,
    backgroundColor: ground,
    eyeStyle: const QrEyeStyle(eyeShape: QrEyeShape.square, color: ink),
    dataModuleStyle: const QrDataModuleStyle(
      dataModuleShape: QrDataModuleShape.square,
      color: ink,
    ),
  );
}

/// Shows the code large over the pairing dialog, for a camera that is further
/// away than the small one allows. 0.4 of the shorter side is plenty for a
/// phone held across a desk, and leaves the dialog behind it in view.
Future<void> _enlarge(BuildContext context, String payload) {
  final side = MediaQuery.sizeOf(context).shortestSide * 0.4;
  return showDialog<void>(
    context: context,
    builder: (context) => Focus(
      autofocus: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          // Only while still on top: a second click or Escape during the exit
          // animation would otherwise pop the pairing dialog underneath.
          if (ModalRoute.of(context)?.isCurrent ?? false) {
            Navigator.of(context).pop();
          }
        },
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: PairingQr.ground,
                  borderRadius: BorderRadius.circular(Ar.radiusSm),
                ),
                child: PairingQr(data: payload, size: side - 20),
              ),
              const SizedBox(height: 12),
              Text(
                'Click anywhere to close',
                style: Ar.bodyStyle(13, color: Colors.white),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
