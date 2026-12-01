/// The tray icon, and the window that closes into it.
///
/// A server the window started ends with the window's process — see
/// `supervisedArgv` — so closing the window used to be the end of the server
/// too, and somebody who wanted it running had to leave a window open. With a
/// tray the close button hides the window instead: the process stays, the
/// server with it, and the icon brings the window back or quits for real.
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

/// The console's own icon, the same artwork the AppImage and the macOS bundle
/// carry. Declared as an asset in pubspec.yaml under this name.
const _iconAsset =
    'macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_64.png';

/// Whether this desktop shows tray icons.
///
/// macOS and Windows always do. A Linux desktop does when something on the
/// session bus collects status icons; without one an icon would be put up
/// where nobody can see it, and a window closed into it could not be found
/// again. Anything that goes wrong asking is the same answer as no.
Future<bool> trayAvailable({
  Future<ProcessResult> Function(String, List<String>)? run,
}) async {
  if (Platform.isMacOS || Platform.isWindows) return true;
  if (!Platform.isLinux) return false;
  try {
    final answer = await (run ?? Process.run)('gdbus', [
      'call',
      '--session',
      '--dest',
      'org.freedesktop.DBus',
      '--object-path',
      '/org/freedesktop/DBus',
      '--method',
      'org.freedesktop.DBus.NameHasOwner',
      'org.kde.StatusNotifierWatcher',
    ]);
    return answer.exitCode == 0 && '${answer.stdout}'.trim() == '(true,)';
  } catch (_) {
    return false;
  }
}

/// The icon and its menu: Open and Quit.
class Tray {
  /// The icon, its menu and the menu's items, held for as long as the icon
  /// should be shown: the plugin removes an icon whose object has been
  /// collected, and an item's listener is what the item does.
  final List<Object> _held = [];

  /// False when the plugin could not make the icon or its menu, in which case
  /// nothing is shown.
  Future<bool> show({
    required VoidCallback onOpen,
    required Future<void> Function() onQuit,
  }) async {
    final icon = TrayIcon.create();
    final menu = Menu.create();
    if (icon == null || menu == null) return false;
    icon.icon = ImageAsset.fromAsset(_iconAsset);
    icon.setTooltip('SummaReader Sync Server');
    for (final (label, action) in [
      ('Open', () async => onOpen()),
      ('Quit', onQuit),
    ]) {
      final item = MenuItem.createWithLabelAndType(label, MenuItemType.normal);
      if (item == null) continue;
      item.addListener((event) {
        if (event is MenuItemClickedEvent) return action();
      });
      menu.addItem(item);
      _held.add(item);
    }
    icon.setContextMenu(menu);
    // Linux panels open the menu themselves; elsewhere a click has to be
    // told to.
    icon.setContextMenuTrigger(ContextMenuTrigger.clicked);
    icon.setVisible(true);
    _held.addAll([icon, menu]);
    return true;
  }
}

/// Hands the close button to the tray, in that order: only an icon that is
/// actually up may take it, or closing would hide the window where nothing
/// can bring it back. False, with [hookClose] never called, otherwise.
Future<bool> closeIntoTray({
  required Future<bool> Function() available,
  required Future<bool> Function() showTray,
  required VoidCallback hookClose,
}) async {
  if (!await available() || !await showTray()) return false;
  hookClose();
  return true;
}

/// The window's own controls, as the console screen uses them. One class so
/// a test can stand in for both plugins at once.
class WindowControls {
  final _tray = Tray();

  Window? get _window => WindowManager.instance.getCurrent();

  /// Puts up the tray icon, and from then on the close button calls [onClose]
  /// instead of closing. False, with nothing changed, where there is no tray:
  /// closing then ends the console as it always has.
  Future<bool> keepInTray({
    required VoidCallback onOpen,
    required Future<void> Function() onQuit,
    required VoidCallback onClose,
  }) async {
    final window = _window;
    if (window == null) return false;
    return closeIntoTray(
      available: trayAvailable,
      showTray: () => _tray.show(onOpen: onOpen, onQuit: onQuit),
      hookClose: () => window.addListener((event) {
        if (event is WindowCloseRequestedEvent) {
          event.request.cancel();
          onClose();
        }
      }),
    );
  }

  void hide() => _window?.hide();

  /// Shown and in front. A window hidden in the tray is not brought forward
  /// by the runner, which only raises a window that is already visible.
  void bringBack() => _window
    ?..show()
    ..focus();

  void quit() => exit(0);
}
