import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  // False: closing the window hides it in the menu bar, and the server the
  // window started has to outlive it. Quit in the menu bar's menu ends both.
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  // The Dock icon brings back a window hidden in the menu bar, which is what
  // launching the app again does on macOS.
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag {
      mainFlutterWindow?.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
    }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
