import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:summareader_ui/summareader_ui.dart';

import 'api.dart';
import 'focusable.dart';
import 'format.dart';
import 'pairing_dialogs.dart';

/// The way to empty the server, from the web page and the window: every
/// library with its entries and pictures, then every account with its paired
/// devices, join codes and recovery code, so the server is as it was when new
/// (`handleOperatorWipe`). Each device keeps its own library and must be
/// connected again. The server deletes in the background and answers how
/// far it has got, so the bar is the server's own count, and a reload halfway
/// through — or another tab — finds the same deletion and follows it.
///
/// Given a [library], it deletes that library alone, with its devices, and
/// asks for its short ID rather than the word, so the wrong library cannot be
/// deleted by habit (`DELETE /operator/libraries/{id}`). Both kinds share the
/// server's one progress, which names the library; each section follows only
/// its own. Card 1203.
class WipeSection extends StatefulWidget {
  const WipeSection({
    super.key,
    required this.api,
    required this.done,
    this.library,
    this.onDeleted,
  });

  /// Told what went when a library's deletion ends well, so the list it
  /// returns to can say so.
  final ValueChanged<String>? onDeleted;

  final ServerApi api;

  /// The library to delete, or null for the whole server.
  final ServerLibrary? library;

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

  /// What must be typed to confirm.
  String get _word => switch (widget.library) {
    final library? => shortId(library.id),
    null => 'delete',
  };

  /// Whether a progress answer is this section's deletion rather than the
  /// other kind.
  bool _mine(Map<String, dynamic>? p) => p?['library'] == widget.library?.id;

  /// A deletion started before a reload, or from another tab.
  Future<void> _resume() async {
    final (status, p) = await widget.api.send('GET', '/operator/wipe');
    if (mounted && status == 200 && p?['running'] == true && _mine(p)) {
      _follow();
    }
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
    if (widget.library case final library?
        when p['done'] == true && !(error is String && error.isNotEmpty)) {
      final name = library.label.isEmpty ? shortId(library.id) : library.label;
      widget.onDeleted?.call('Deleted $name (${plural(entries, 'entry')}).');
    }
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
    // The short ID as shown or typed without its dot, in either case; the
    // server checks it the same way.
    String plain(String s) =>
        s.trim().toLowerCase().replaceAll(RegExp('[·\\- ]'), '');
    if (plain(word) != plain(_word)) {
      setState(() => _said = 'Not deleted: that was not “$_word”.');
      return;
    }
    setState(() => _said = 'Deleting…');
    final (status, answer) = switch (widget.library) {
      final library? => await widget.api.send(
        'DELETE',
        '/operator/libraries/${Uri.encodeComponent(library.id)}',
        {'confirm': word.trim()},
      ),
      null => await widget.api.send('POST', '/operator/wipe', {
        'confirm': 'delete',
      }),
    };
    if (!mounted) return;
    // 409 is a deletion already running: follow it when it is this one
    // rather than start another, and say so when it is the other kind.
    if (status == 202 ||
        (status == 409 && answer?['running'] == true && _mine(answer))) {
      return _follow();
    }
    final error = answer?['error'];
    setState(
      () => _said = status == 0
          ? 'The server did not answer.'
          : status == 409
          ? 'Another deletion is running. Try again when it has finished.'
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
      widget.library == null
          ? 'Delete synced data?'
          : 'Delete this library from the server?',
      _WordBody(
        warning: widget.library == null
            ? 'This deletes everything on this server: every library, every '
                  'paired device and the recovery code. Each device keeps its '
                  'own library and must be connected again. It cannot be '
                  'undone.\n\nType delete to confirm.'
            : 'This deletes this library from the server: its entries, its '
                  'pictures, its paired devices and its recovery code. The '
                  'other libraries stay. Each of its devices keeps its own '
                  'copy and must be connected again to sync here. It cannot '
                  'be undone.\n\nType $_word to confirm.',
        onAnswer: (word) => typed = word,
      ),
      done: false,
    );
    return typed;
  }

  @override
  Widget build(BuildContext context) {
    final whole = widget.library == null;
    final title = whole
        ? 'Delete synced data'
        : 'Delete this library from the server';
    return Padding(
      padding: const EdgeInsets.only(bottom: 30),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Ar.headingStyle(19, forText: title)),
          const SizedBox(height: 4),
          Text(
            whole
                ? 'Deletes everything on this server: every library, every '
                      'paired device and recovery code. Each device keeps its '
                      'own library and must be connected again, the first one '
                      'with a server code, the others with a code from the app.'
                : 'Deletes this library and its paired devices from the '
                      'server; the other libraries stay. Its devices keep their '
                      'own copies, and show as unpaired.',
            style: Ar.bodyStyle(13.5, color: Ar.dim(0.6), height: 1.5),
          ),
          const SizedBox(height: 14),
          PillButton(
            label: '$title…',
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
}

/// The dialog's body. It owns its controller so that the controller lives as
/// long as the field does, exit animation included.
class _WordBody extends StatefulWidget {
  const _WordBody({required this.warning, required this.onAnswer});

  /// What is deleted, and what to type.
  final String warning;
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
        widget.warning,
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
        children: [
          FocusableActivate(
            onActivate: _submit,
            child: PillButton(label: 'Delete', onTap: _submit),
          ),
        ],
      ),
    ],
  );
}
