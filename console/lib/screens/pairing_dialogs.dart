import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:summareader_ui/summareader_ui.dart';

import 'addresses.dart';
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

/// A copy button that says it copied. Without it a tap on Copy left nothing
/// behind to show it had worked, and the clipboard is invisible.
///
/// The label turns to "Copied" with a tick for two seconds, then back.
class CopyButton extends StatefulWidget {
  const CopyButton({
    super.key,
    required this.label,
    required this.onCopy,
    this.height = 34,
  });

  final String label;
  final VoidCallback? onCopy;
  final double height;

  @override
  State<CopyButton> createState() => _CopyButtonState();
}

class _CopyButtonState extends State<CopyButton> {
  Timer? _done;

  @override
  void dispose() {
    _done?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final copied = _done?.isActive ?? false;
    return PillButton(
      label: copied ? 'Copied' : widget.label,
      icon: copied ? Icons.check : Icons.copy,
      height: widget.height,
      onTap: widget.onCopy == null
          ? null
          : () {
              widget.onCopy!();
              _done?.cancel();
              setState(() {
                _done = Timer(const Duration(seconds: 2), () {
                  if (mounted) setState(() {});
                });
              });
            },
    );
  }
}

/// A one-time server code, as a QR and as text, with when it stops working.
/// Card 1199.
///
/// The web page hands in the [payload] the server drew, whose address is the
/// one the browser reached the server on: the only one the page can know is
/// right. The window builds its own from [addr] and [lan], with a chooser,
/// because which network the phone is on is a question only the person in
/// front of the screen can answer.
Future<void> showInvite(
  BuildContext context, {
  required String code,
  required DateTime expires,
  String? payload,
  String addr = '',
  List<LanAddr> lan = const [],
  String? fingerprint,
}) {
  final (_, port) = splitBind(addr);
  return showConsoleDialog(
    context,
    addButtonText,
    _InviteBody(
      code: code,
      expires: expires,
      payload: payload,
      hosts: payload != null ? const [] : pairingHosts(addr, lan),
      port: port,
      fingerprint: fingerprint,
    ),
  );
}

class _InviteBody extends StatefulWidget {
  const _InviteBody({
    required this.code,
    required this.expires,
    required this.payload,
    required this.hosts,
    required this.port,
    this.fingerprint,
  });

  final String code;
  final DateTime expires;

  /// The code as the server drew it, when it is already known. Skips the
  /// chooser.
  final String? payload;
  final List<LanAddr> hosts;
  final String port;

  /// The server's certificate, which the code carries and the dialog shows.
  /// Card 713.
  final String? fingerprint;

  @override
  State<_InviteBody> createState() => _InviteBodyState();
}

class _InviteBodyState extends State<_InviteBody> {
  // Redrawn on every change of the choice rather than drawn once from a guess.
  late var _chosen = widget.hosts.isEmpty ? null : widget.hosts.first;

  /// Whether every address is offered rather than the chosen one alone. A
  /// desktop with Docker or Kubernetes on it has a dozen, and the first is
  /// the one a phone should use; the rest are there for when it is not.
  var _allHosts = false;

  @override
  Widget build(BuildContext context) {
    final chosen = _chosen;
    final where = chosen == null
        ? ''
        : reachableUrl(
            '${chosen.ip}:${widget.port}',
            widget.hosts,
            secure: widget.fingerprint != null,
          );
    // With no certificate the QR would name http://, and the code in it would
    // cross the network unencrypted. The server makes its certificate on its
    // first start, so this is only an old data folder; loopback never leaves
    // the machine and stays allowed. Card 1033.
    final unencrypted =
        widget.payload == null &&
        widget.fingerprint == null &&
        chosen != null &&
        !isLoopbackHost(chosen.ip);
    final payload =
        widget.payload ??
        (where.isEmpty || unencrypted
            ? null
            : invitePayload(
                where,
                widget.code,
                fingerprint: widget.fingerprint,
              ));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'In SummaReader, on the device whose library should sync here, scan '
          'this code or paste it. It makes that library on this server and '
          'pairs the device with it. A device joining a library that is '
          'already here uses a code from SummaReader on a device that has it '
          'instead, because that code carries the library\'s key.',
          style: Ar.bodyStyle(13, color: Ar.dim(0.7), height: 1.55),
        ),
        const SizedBox(height: 16),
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
                  SelectableText(
                    groupedInvite(widget.code),
                    style: Ar.bodyStyle(22, weight: FontWeight.w600),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Works once, until ${clock(widget.expires)}.',
                    style: Ar.bodyStyle(12.5, color: Ar.dim(0.7)),
                  ),
                  const SizedBox(height: 10),
                  // The whole code, because it is what a desktop needs: it
                  // cannot scan its own screen. Card 723.
                  if (payload != null)
                    CopyButton(
                      label: 'Copy code',
                      height: 36,
                      onCopy: () => copySecret(payload),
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
                if (_allHosts || host == chosen)
                  Segment(
                    label: host.toString(),
                    selected: host == chosen,
                    onTap: () => setState(() => _chosen = host),
                  ),
              if (!_allHosts)
                PillButton(
                  label: 'Other addresses',
                  height: 32,
                  onTap: () => setState(() => _allHosts = true),
                ),
            ],
          ),
          const SizedBox(height: 14),
        ],
        if (payload == null)
          Text(
            unencrypted
                ? 'No QR code yet: this server has no certificate, so the '
                      'code would cross the network unencrypted. The server '
                      'makes its certificate on its first start; start it '
                      'once and open this again.'
                : 'No address on this network to put in a QR code — the '
                      'server is on loopback, so give the app this '
                      'machine\'s address and the code by hand.',
            style: Ar.bodyStyle(12.5, color: Ar.dim(0.7), height: 1.5),
          ),
        if (widget.fingerprint case final fingerprint?) ...[
          const SizedBox(height: 10),
          // For the case the QR cannot cover: an address typed in by hand.
          // The app then shows the fingerprint it was handed on first
          // contact, and this is what to compare it with.
          Text(
            'The server\'s certificate fingerprint (SHA-256). The QR code '
            'carries it; if you type the address in instead, the app shows a '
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
          'Whoever spends this code before it runs out makes a library on this '
          'server, so until then it is worth what a password is worth.',
          style: Ar.bodyStyle(12.5, color: Ar.accent800, height: 1.5),
        ),
      ],
    );
  }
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
