import Foundation

// Memory-only substitutes for the Accessibility API, shared by the offline replays.
// Nothing here calls ApplicationServices. The names and value types mirror
// Sources/AppBundle/util/accessibility.swift, so production code compiles unchanged.
// When a production attribute changes its type, change it here once.
// The replays also compile the production AxUiElementMock.swift and Point.swift.

typealias CGWindowID = UInt32

protocol ReadableAttr: Sendable {
    associatedtype T
    var key: String { get }
}
struct ReplayAttribute<T>: ReadableAttr { let key: String }

/// A tree node with in-memory attributes. `owner` is the window ID that
/// `containingNativeWindowId()` reports; nil models an element with no window.
/// `timesOut` models an app that does not answer in time (AXErrorCannotComplete).
final class AXUIElement: NSObject, AxUiElementMock {
    var owner: UInt32?
    var timesOut = false
    var attributes: [String: Any] = [:]
    init(owner: UInt32? = nil) { self.owner = owner }
    func containingNativeWindowId() -> AxResult<CGWindowID> {
        if timesOut { return .timeout }
        return owner.map(AxResult.succ) ?? .fail
    }
    func getIndividual<Attr: ReadableAttr>(_ attr: Attr) -> AxResult<Attr.T> {
        if timesOut { return .timeout }
        return (attributes[attr.key] as? Attr.T).map(AxResult.succ) ?? .fail
    }
    func set<Attr: ReadableAttr>(_ attr: Attr, _ value: Attr.T) { attributes[attr.key] = value }
}

/// Mirrors AxResult in Sources/AppBundle/util/accessibility.swift. The production
/// type maps an AXError, which the replays cannot import. The runners cut
/// ResOrTimeout itself from production (offline_harness.res_or_timeout_source).
enum AxResult<T> {
    case succ(T)
    case fail
    case timeout

    var valueOrNil: T? {
        switch self {
            case .succ(let value): value
            case .fail, .timeout: nil
        }
    }

    var asResOrTimeout: ResOrTimeout<T?> {
        switch self {
            case .succ(let value): .succ(value)
            case .fail: .succ(nil)
            case .timeout: .timeout
        }
    }
}

typealias WindowIdAndAxUiElement = (windowId: UInt32, ax: AXUIElement)
typealias WindowIdAndAxUiElementMock = (windowId: UInt32, ax: any AxUiElementMock)

enum Ax {
    typealias ReadableAttrImpl<T> = ReplayAttribute<T>
    static let childrenAttr = ReplayAttribute<[AXUIElement]>(key: "AXChildren")
    static let tabsAttr = ReplayAttribute<[AXUIElement]>(key: "AXTabs")
    static let titleAttr = ReplayAttribute<String>(key: "AXTitle")
    static let roleAttr = ReplayAttribute<String>(key: "AXRole")
    static let subroleAttr = ReplayAttribute<String>(key: "AXSubrole")
    static let identifierAttr = ReplayAttribute<String>(key: "AXIdentifier")
    static let enabledAttr = ReplayAttribute<Bool>(key: "AXEnabled")
    static let isFocused = ReplayAttribute<Bool>(key: "AXFocused")
    static let isMainAttr = ReplayAttribute<Bool>(key: "AXMain")
    static let sizeAttr = ReplayAttribute<CGSize>(key: "AXSize")
    static let topLeftCornerAttr = ReplayAttribute<Point>(key: "AXPosition")
    static let windowsAttr = ReplayAttribute<[WindowIdAndAxUiElement]>(key: "AXWindows")
    static let focusedWindowAttr = ReplayAttribute<WindowIdAndAxUiElementMock>(key: "AXFocusedWindow")
    static let closeButtonAttr = ReplayAttribute<any AxUiElementMock>(key: "AXCloseButton")
    static let fullscreenButtonAttr = ReplayAttribute<any AxUiElementMock>(key: "AXFullScreenButton")
    static let zoomButtonAttr = ReplayAttribute<any AxUiElementMock>(key: "AXZoomButton")
    static let minimizeButtonAttr = ReplayAttribute<any AxUiElementMock>(key: "AXMinimizeButton")
}
let kAXWindowRole = "AXWindow"
let kAXTabGroupRole = "AXTabGroup"
let kAXStandardWindowSubrole = "AXStandardWindow"
let kAXDialogSubrole = "AXDialog"
let kAXFloatingWindowSubrole = "AXFloatingWindow"

func AXUIElementCreateApplication(_ pid: Int32) -> AXUIElement { AXUIElement(owner: nil) }

enum ReplayAXError { case success, failure }
/// Reads the "pid" attribute that a test sets; fails when the test sets none.
func AXUIElementGetPid(_ element: AXUIElement, _ pid: inout Int32) -> ReplayAXError {
    guard let value = element.attributes["pid"] as? Int32 else { return .failure }
    pid = value
    return .success
}
