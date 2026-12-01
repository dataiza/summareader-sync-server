import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  // False: closing the window hides it in the menu bar, and the server the
  // window started has to outlive it. Quit in the menu bar's menu ends both.
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
