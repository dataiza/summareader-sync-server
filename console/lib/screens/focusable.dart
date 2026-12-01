import 'package:flutter/material.dart';
import 'package:summareader_ui/summareader_ui.dart';

/// Makes a tappable child reachable by Tab and pressable with Enter or Space.
/// `PillButton` and the other tap targets here are bare gesture detectors and
/// take no focus, so the ring is drawn here.
class FocusableActivate extends StatefulWidget {
  const FocusableActivate({
    super.key,
    required this.onActivate,
    required this.child,
    this.radius = Ar.radiusLg,
    this.cursor = MouseCursor.defer,
  });

  final VoidCallback onActivate;
  final Widget child;
  final double radius;
  final MouseCursor cursor;

  @override
  State<FocusableActivate> createState() => _FocusableActivateState();
}

class _FocusableActivateState extends State<FocusableActivate> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) => FocusableActionDetector(
    mouseCursor: widget.cursor,
    onShowFocusHighlight: (on) => setState(() => _focused = on),
    actions: {
      ActivateIntent: CallbackAction<ActivateIntent>(
        onInvoke: (_) {
          widget.onActivate();
          return null;
        },
      ),
      // What Enter sends on the web, and not a kind of ActivateIntent, so
      // without it only Space pressed anything on the page.
      ButtonActivateIntent: CallbackAction<ButtonActivateIntent>(
        onInvoke: (_) {
          widget.onActivate();
          return null;
        },
      ),
    },
    child: DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(widget.radius),
        border: Border.all(
          color: _focused ? Ar.dim(0.8) : Colors.transparent,
          width: 2,
        ),
      ),
      child: widget.child,
    ),
  );
}
