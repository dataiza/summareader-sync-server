import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:summareader_ui/summareader_ui.dart';

import 'api.dart';
import 'format.dart';
import 'pairing_dialogs.dart';

/// The way to empty the server, from the web page and the window: every
/// library with its entries and pictures, then every account with its paired
/// devices, join codes and recovery code, so the server is as it was when new
/// (`handleOperatorWipe`). Each device keeps its own library and must be
/// connected again. The server deletes in the background and answers how
/// far it has got, so the bar is the server's own count, and a reload halfway
/// through — or another tab — finds the same deletion and follows it.
class WipeSection extends StatefulWidget {
  const WipeSection({super.key, required this.api, required this.done});

  final ServerApi api;

  /// Called when a deletion has finished, so the page reads its counts again.
  final Future<void> Function() done;

  @override
  State<WipeSection> createState() => _WipeSectionState();
}

class _WipeSectionState extends State<WipeSection> {
  bool _following = false;

  /// How much is deleted, or null while the database is being compacted and
  /// there is no count to show.
  double? _progress = 0;

  String? _said;

  /// The next look at the server's progress. Kept so that leaving the page
  /// stops the looking.
  Timer? _next;

  @override
  void initState() {
    super.initState();
    unawaited(_resume());
  }

  @override
  void dispose() {
    _next?.cancel();
    super.dispose();
  }

  /// A deletion started before a reload, or from another tab.
  Future<void> _resume() async {
    final (status, p) = await widget.api.send('GET', '/operator/wipe');
    if (mounted && status == 200 && p?['running'] == true) _follow();
  }

  void _follow() {
    if (_following) return;
    setState(() => _following = true);
    unawaited(_look());
  }

  Future<void> _look() async {
    final (status, p) = await widget.api.send('GET', '/operator/wipe');
    if (!mounted) return;
    if (status != 200 || p == null) {
      return _stop(
        status == 0 ? 'The server did not answer.' : 'The server said $status.',
      );
    }
    int n(String key) => (p[key] as num?)?.toInt() ?? 0;
    final entries = n('entries_removed');
    final blobs = n('blobs_removed');
    if (p['running'] == true) {
      final total = n('entries_total') + n('blobs_total');
      setState(() {
        if (p['compacting'] == true) {
          // The rows are gone; the file is being rewritten without them.
          _progress = null;
          _said = 'Deleted. Compacting the database…';
        } else {
          _progress = total == 0 ? 1 : min(1, (entries + blobs) / total);
          _said =
              'Deleted $entries of ${plural(n('entries_total'), 'entry')}, '
              '$blobs of ${plural(n('blobs_total'), 'picture')}.';
        }
      });
      _next = Timer(const Duration(milliseconds: 500), () => _look());
      return;
    }
    final error = p['error'];
    // Not running and not done: the server restarted under it.
    _stop(
      p['done'] != true
          ? 'The deletion stopped before it finished. Delete again to finish '
                'it.'
          : error is String && error.isNotEmpty
          ? error
          : 'Deleted ${plural(entries, 'entry')} and '
                '${plural(blobs, 'picture')}.',
    );
    unawaited(widget.done());
  }

  void _stop(String said) => setState(() {
    _following = false;
    _progress = 0;
    _said = said;
  });

  Future<void> _ask() async {
    final word = await _askForTheWord();
    if (word == null || !mounted) return;
    if (word.trim().toLowerCase() != 'delete') {
      setState(() => _said = 'Not deleted: the word was not “delete”.');
      return;
    }
    setState(() => _said = 'Deleting…');
    final (status, answer) = await widget.api.send('POST', '/operator/wipe', {
      'confirm': 'delete',
    });
    if (!mounted) return;
    // 409 is a deletion already running: follow that one rather than start
    // another.
    if (status == 202 || (status == 409 && answer?['running'] == true)) {
      return _follow();
    }
    final error = answer?['error'];
    setState(
      () => _said = status == 0
          ? 'The server did not answer.'
          : error is String && error.isNotEmpty
          ? error
          : 'The server said $status.',
    );
  }

  /// The typed word, or null when the dialog was closed without an answer.
  Future<String?> _askForTheWord() async {
    String? typed;
    await showConsoleDialog(
      context,
      'Delete synced data?',
      _WordBody(onAnswer: (word) => typed = word),
      done: false,
    );
    return typed;
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 30),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Delete synced data',
          style: Ar.headingStyle(19, forText: 'Delete synced data'),
        ),
        const SizedBox(height: 4),
        Text(
          'Deletes everything on this server: every library, every paired '
          'device and recovery code. Each device keeps its own library and '
          'must be connected again, the first one with only the address, the '
          'others with a code.',
          style: Ar.bodyStyle(13.5, color: Ar.dim(0.6), height: 1.5),
        ),
        const SizedBox(height: 14),
        PillButton(
          label: 'Delete synced data…',
          icon: Icons.delete_outline,
          height: 40,
          onTap: _following ? null : _ask,
        ),
        if (_following) ...[
          const SizedBox(height: 14),
          LinearProgressIndicator(value: _progress),
        ],
        if (_said case final said?) ...[
          const SizedBox(height: 10),
          Text(said, style: Ar.bodyStyle(13.5)),
        ],
      ],
    ),
  );
}

/// The dialog's body. It owns its controller so that the controller lives as
/// long as the field does, exit animation included.
class _WordBody extends StatefulWidget {
  const _WordBody({required this.onAnswer});

  final ValueChanged<String> onAnswer;

  @override
  State<_WordBody> createState() => _WordBodyState();
}

class _WordBodyState extends State<_WordBody> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// Enter in the field and the button answer alike; whether the word is the
  /// right one is for the caller to say.
  void _submit() {
    // Only while still on top: the field stays mounted through the exit
    // animation, and a second Enter would pop the page under the dialog.
    if (!(ModalRoute.of(context)?.isCurrent ?? false)) return;
    widget.onAnswer(_controller.text);
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(
        'This deletes everything on this server: every library, every '
        'paired device and the recovery code. Each device keeps its own '
        'library and must be connected again. It cannot be undone.'
        '\n\nType delete to confirm.',
        style: Ar.bodyStyle(13.5, color: Ar.dim(0.7), height: 1.55),
      ),
      const SizedBox(height: 12),
      ArField(
        controller: _controller,
        background: Ar.neutral100,
        autofocus: true,
        onSubmitted: (_) => _submit(),
      ),
      const SizedBox(height: 16),
      Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [_FocusableButton(label: 'Delete', onActivate: _submit)],
      ),
    ],
  );
}

/// A `PillButton` that Tab can reach and Enter or Space press. The button
/// itself is a bare gesture detector and takes no focus, so the ring is
/// drawn here.
class _FocusableButton extends StatefulWidget {
  const _FocusableButton({required this.label, required this.onActivate});

  final String label;
  final VoidCallback onActivate;

  @override
  State<_FocusableButton> createState() => _FocusableButtonState();
}

class _FocusableButtonState extends State<_FocusableButton> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) => FocusableActionDetector(
    onShowFocusHighlight: (on) => setState(() => _focused = on),
    actions: {
      ActivateIntent: CallbackAction<ActivateIntent>(
        onInvoke: (_) {
          widget.onActivate();
          return null;
        },
      ),
    },
    child: DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(Ar.radiusLg),
        border: Border.all(
          color: _focused ? Ar.dim(0.8) : Colors.transparent,
          width: 2,
        ),
      ),
      child: PillButton(label: widget.label, onTap: widget.onActivate),
    ),
  );
}
