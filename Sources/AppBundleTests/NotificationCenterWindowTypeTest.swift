@testable import AppBundle
import AppKit
import Common
import Testing

/// Notification Center shows notification banners and, on macOS 27.3, the "Display In Use"
/// banner of the app control indicator. AquaSpace must treat every Notification Center window
/// as a popup. As a dialog, a banner that closed moved the focus to a floating window of
/// another app.
@MainActor
@Suite(.serializedGlobally)
struct NotificationCenterWindowTypeTest {
    init() { setUpWorkspacesForTests() }

    /// A real capture of an Apple accessory app's window with a close button ("About This Mac").
    /// This is the shape that lets a banner through the accessory rule.
    private func aboutThisMacCapture() throws -> [String: Json] {
        let file = projectRoot.appending(path: "./axDumps/about_this_mac.json5")
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: file), options: [.json5Allowed])
        return Json.newOrDieRecursive(raw).asDictOrDie
    }

    @Test func theCaptureIsADialogForItsOwnApp() throws {
        let window = try aboutThisMacCapture()
        let axApp = window["Aero.AXApp"]!.asDictOrDie
        assertEquals(window.getWindowType(axApp: axApp, nil, .accessory, .normalWindow).valueOrNilIfTimeout, .dialog)
    }

    @Test(arguments: [kAXStandardWindowSubrole, kAXDialogSubrole, kAXSystemDialogSubrole, kAXFloatingWindowSubrole, kAXUnknownSubrole],
          [MacOsWindowLevel.normalWindow, .unknown(windowLevel: 25), nil])
    func theSameWindowFromNotificationCenterIsAPopup(subrole: String, windowLevel: MacOsWindowLevel?) throws {
        var window = try aboutThisMacCapture()
        window[Ax.subroleAttr.key] = .string(subrole)
        let axApp = window["Aero.AXApp"]!.asDictOrDie
        assertEquals(
            window.getWindowType(axApp: axApp, .notificationCenter, .accessory, windowLevel).valueOrNilIfTimeout,
            .popup,
            additionalMsg: "subrole \(subrole), window level \(String(describing: windowLevel))",
        )
    }

    /// A popup lives outside every workspace. When it appears and closes, the workspace
    /// keeps the window that was used last as its focus target.
    @Test func aClosedPopupLeavesTheWorkspaceFocusTargetAlone() {
        let workspace = Workspace.get(byName: name)
        let tiled = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        TestWindow.new(id: 2, parent: workspace.floatingWindowsContainer)
        tiled.markAsMostRecentChild()

        let banner = TestWindow.new(id: 3, parent: macosPopupWindowsContainer)
        banner.unbindFromParent()

        assertEquals(workspace.mostRecentWindowRecursive, tiled)
    }
}
