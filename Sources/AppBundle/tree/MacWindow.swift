import AppKit
import Common

final class MacWindow: Window {
    let macApp: MacApp
    private var prevUnhiddenProportionalPositionInsideWorkspaceRect: Point?

    @MainActor private init(
        _ id: OpaqueWindowId,
        _ actor: MacApp,
        lastFloatingSize: CGSize?,
        parent: NonLeafTreeNodeObject,
        adaptiveWeight: CGFloat,
        index: Int,
    ) {
        self.macApp = actor
        super.init(id: id, actor, lastFloatingSize: lastFloatingSize, parent: parent, adaptiveWeight: adaptiveWeight, index: index)
    }

    @MainActor static var allWindowsMap: [OpaqueWindowId: MacWindow] = [:]
    @MainActor static var allWindows: [MacWindow] { Array(allWindowsMap.values) }

    /// `replacingNativeTabWindowId` and `nativeTabWorkspace` come from AquaSpace's native tab
    /// detector (nativeTabs.swift, MacApp.applyNativeTabUpdate). Upstream's own native tab
    /// support stays off in AquaSpace; see dev-docs/native-tabs.md.
    @MainActor
    @discardableResult
    static func getOrRegister(
        windowId: OpaqueWindowId,
        macApp: MacApp,
        replacingNativeTabWindowId: OpaqueWindowId? = nil,
        nativeTabWorkspace: Workspace? = nil,
    ) async throws -> MacWindow? {
        if let replacedId = replacingNativeTabWindowId,
           let previous = allWindowsMap[replacedId], previous.macApp === macApp, let parent = previous.parent
        {
            let wasFocused = allWindowsMap[windowId].map { globalFocus.windowOrNil === $0 } == true
            // This is a continuation of the same physical window. Do not fire new-window
            // rules or restore a closed-window snapshot on each tab selection.
            let current = allWindowsMap[windowId] ?? MacWindow(
                windowId, macApp, lastFloatingSize: previous.lastFloatingSize,
                parent: parent, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST,
            )
            transferNativeTabState(from: previous, to: current)
            current.prevUnhiddenProportionalPositionInsideWorkspaceRect = previous.prevUnhiddenProportionalPositionInsideWorkspaceRect
            allWindowsMap.removeValue(forKey: replacedId)
            allWindowsMap[windowId] = current
            if wasFocused { _ = current.focusWindow() }
            try await debugWindowsIfRecording(current, .cancellable)
            return current
        }
        if let existing = allWindowsMap[windowId] {
            if existing.macApp === macApp, let nativeTabWorkspace {
                inheritNativeTabWorkspace(existing, on: nativeTabWorkspace)
            }
            return existing
        }
        let rect = try await macApp.getAxRect(windowId, .cancellable)
        let data = try await unbindAndGetBindingDataForNewWindow(
            windowId,
            macApp,
            isStartup
                ? (rect?.center.monitorApproximation ?? mainMonitorInfo).visibleWorkspace
                : nativeTabWorkspace ?? globalFocus.workspace,
            window: nil,
            .cancellable,
        )
        guard let data = data.valueOrNilIfTimeout else { return nil }

        // atomic synchronous section
        if let existing = allWindowsMap[windowId] {
            if existing.macApp === macApp, let nativeTabWorkspace {
                inheritNativeTabWorkspace(existing, on: nativeTabWorkspace)
            }
            return existing
        }
        let window = MacWindow(windowId, macApp, lastFloatingSize: rect?.size, parent: data.parent, adaptiveWeight: data.adaptiveWeight, index: data.index)
        try await initializeRegistered(window)
        return window
    }

    /// Registers a new window, then restores its closed-window state or runs its
    /// new-window rules. The initialization barrier ends even when this throws.
    @MainActor
    private static func initializeRegistered(_ window: MacWindow) async throws {
        let initialization = WindowDiscoveryInitialization(window)
        allWindowsMap[window.windowId] = window
        defer { initialization.finish() }

        try await WindowRestorationMutation.$discoveryInitialization.withValue(initialization) {
            try await debugWindowsIfRecording(window, .cancellable)
            guard initialization.mayContinue else { return }
            if try await !restoreClosedWindowsCacheIfNeeded(newlyDetectedWindow: window) {
                await runOnWindowDetected(ifConventional: window)
            }
        }
    }

    @MainActor
    static func absorbNativeTabWindow(_ oldId: OpaqueWindowId, into newId: OpaqueWindowId, macApp: MacApp) {
        guard oldId != newId, let old = allWindowsMap[oldId], let current = allWindowsMap[newId],
              old.macApp === macApp, current.macApp === macApp else { return }
        absorbNativeTabState(from: old, into: current)
        allWindowsMap.removeValue(forKey: oldId)
    }

    /// The macOS window ID (CGWindowID). Sessions, pending restoration and the
    /// WindowServer inventory name windows by this ID, not by the opaque model ID.
    @MainActor var nativeWindowId: UInt32? { macApp.nativeWindowId(of: windowId) }

    // var description: String {
    //     let description = [
    //         ("title", title),
    //         ("role", axWindow.get(Ax.roleAttr)),
    //         ("subrole", axWindow.get(Ax.subroleAttr)),
    //         ("identifier", axWindow.get(Ax.identifierAttr)),
    //         ("modal", axWindow.get(Ax.modalAttr).map { String($0) } ?? ""),
    //         ("windowId", String(windowId)),
    //     ].map { "\($0.0): '\(String(describing: $0.1))'" }.joined(separator: ", ")
    //     return "Window(\(description))"
    // }

    func isWindowHeuristic(_ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> ResOrTimeout<Bool> { // todo cache
        try await macApp.isWindowHeuristic(windowId, windowLevel, cm)
    }

    func isDialogHeuristic(_ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> ResOrTimeout<Bool> { // todo cache
        try await macApp.isDialogHeuristic(windowId, windowLevel, cm)
    }

    func dumpAxInfo(_ cm: CancellationMode) async throws -> [String: Json] {
        try await macApp.dumpWindowAxInfo(windowId: windowId, cm)
    }

    @MainActor func getWindowLevel(_ cm: CancellationMode) async throws -> MacOsWindowLevel? {
        try await macApp.getWindowLevel(windowId, cm)
    }

    func setNativeFullscreen(_ value: Bool) {
        macApp.setNativeFullscreen(windowId, value)
    }

    func setNativeMinimized(_ value: Bool) {
        macApp.setNativeMinimized(windowId, value)
    }

    // skipClosedWindowsCache is an optimization when it's definitely not necessary to cache closed window.
    //                        If you are unsure, it's better to pass `false`
    @MainActor
    func garbageCollect(skipClosedWindowsCache: Bool) {
        if MacWindow.allWindowsMap.removeValue(forKey: windowId) == nil {
            return
        }
        if !skipClosedWindowsCache { cacheClosedWindowIfNeeded() }
        let parent = unbindFromParent().parent
        let deadWindowWorkspace = parent.nodeWorkspace
        let focus = globalFocus
        if let deadWindowWorkspace, deadWindowWorkspace == focus.workspace ||
            deadWindowWorkspace == prevFocusedWorkspace && prevFocusedWorkspaceDate.distance(to: .now) < 1
        {
            switch parent.cases {
                case .tilingContainer, .floatingWindowsContainer, .macosHiddenAppsWindowsContainer, .macosFullscreenWindowsContainer:
                    let deadWindowFocus = deadWindowWorkspace.toLiveFocus()
                    _ = setFocus(to: deadWindowFocus)
                    // Guard against "Apple Reminders popup" bug: https://github.com/nikitabobko/AeroSpace/issues/201
                    if focus.windowOrNil?.app.pid != app.pid {
                        // Force focus to fix macOS annoyance with focused apps without windows.
                        //   https://github.com/nikitabobko/AeroSpace/issues/65
                        deadWindowFocus.windowOrNil?.nativeFocus()
                    }
                case .macosPopupWindowsContainer, // Don't switch back on popup destruction
                     .workspace, // Workspace is invalid parent for windows
                     .monitor, // Monitor is invalid parent for windows
                     .workspacesContainer, // WorkspacesContainer is invalid parent for windows
                     .macosMinimizedWindowsContainer: // Don't switch back on minimized windows destruction
                    break
            }
        }
    }

    override func getTitle(_ cm: CancellationMode) async throws -> String { try await macApp.getAxTitle(windowId, cm) ?? "" }

    override func isMacosFullscreen(_ cm: CancellationMode) async throws -> Bool { try await macApp.isMacosNativeFullscreen(windowId, cm) == true }
    override func isMacosMinimized(_ cm: CancellationMode) async throws -> Bool { try await macApp.isMacosNativeMinimized(windowId, cm) == true }
    override func getMacosWindowNativeState(_ cm: CancellationMode) async throws -> MacosWindowNativeState {
        try await macApp.getMacosWindowNativeState(windowId, cm) ?? .normal
    }

    @MainActor override func nativeFocus() {
        macApp.nativeFocus(windowId)
    }

    override func closeAxWindow() {
        garbageCollect(skipClosedWindowsCache: true)
        macApp.closeAndUnregisterAxWindow(windowId)
    }

    // todo it's part of the window layout and should be moved to layoutRecursive.swift
    @MainActor
    func hideInCorner(_ corner: OptimalHideCorner) async throws {
        guard let nodeMonitorInfo else { return }
        // Don't accidentally override prevUnhiddenEmulationPosition in case of subsequent `hideInCorner` calls
        if !isHiddenInCorner {
            guard let windowRect = try await getAxRect(.cancellable) else { return }
            noAwait {
                // Check for isHiddenInCorner for the second time because of the suspension point above
                if isHiddenInCorner { return }
                let topLeftCorner = windowRect.topLeftCorner
                let monitorRect = windowRect.center.monitorApproximation.rect // Similar to layoutFloatingWindow. Non idempotent
                let absolutePoint = topLeftCorner - monitorRect.topLeftCorner
                prevUnhiddenProportionalPositionInsideWorkspaceRect =
                    Point(x: absolutePoint.x / monitorRect.width, y: absolutePoint.y / monitorRect.height)
                if isFloating {
                    lastFloatingSize = windowRect.size
                }
            }
        }
        let p: Point
        switch corner {
            case .bottomLeftCorner:
                guard let s = try await getAxSize(.cancellable) else { fallthrough }
                // Zoom will jump off if you do one pixel offset https://github.com/nikitabobko/AeroSpace/issues/527
                // todo this ad hoc won't be necessary once I implement optimization suggested by Zalim
                let onePixelOffset = macApp.appId == .zoom ? .zero : Point(x: 1, y: -1)
                p = nodeMonitorInfo.visibleRect.bottomLeftCorner + onePixelOffset + Point(x: -s.width, y: 0)
            case .bottomRightCorner:
                // Zoom will jump off if you do one pixel offset https://github.com/nikitabobko/AeroSpace/issues/527
                // todo this ad hoc won't be necessary once I implement optimization suggested by Zalim
                let onePixelOffset = macApp.appId == .zoom ? .zero : Point(x: 1, y: 1)
                p = nodeMonitorInfo.visibleRect.bottomRightCorner - onePixelOffset
        }
        setAxFrame(p, nil)
    }

    @MainActor
    func unhideFromCorner() {
        guard let prevUnhiddenProportionalPositionInsideWorkspaceRect else { return }
        guard let nodeWorkspace else { return } // hiding only makes sense for workspace windows
        guard let parent else { return }

        switch getChildParentRelation(child: self, parent: parent) {
            // Just a small optimization to avoid unnecessary AX calls for non floating windows
            // Tiling windows should be unhidden with layoutRecursive anyway
            case .floatingWindow:
                let workspaceRect = nodeWorkspace.workspaceMonitorInfo.rect
                var newX = workspaceRect.topLeftX + workspaceRect.width * prevUnhiddenProportionalPositionInsideWorkspaceRect.x
                var newY = workspaceRect.topLeftY + workspaceRect.height * prevUnhiddenProportionalPositionInsideWorkspaceRect.y
                // todo we probably should replace lastFloatingSize with proper floating window sizing
                // https://github.com/nikitabobko/AeroSpace/issues/1519
                let windowWidth = lastFloatingSize?.width ?? 0
                let windowHeight = lastFloatingSize?.height ?? 0
                newX = newX.coerce(in: workspaceRect.minX ... max(workspaceRect.minX, workspaceRect.maxX - windowWidth))
                newY = newY.coerce(in: workspaceRect.minY ... max(workspaceRect.minY, workspaceRect.maxY - windowHeight))

                setAxFrame(Point(x: newX, y: newY), nil)
            case .macosNativeFullscreenWindow, .macosNativeHiddenAppWindow, .macosNativeMinimizedWindow,
                 .macosPopupWindow, .tiling, .rootTilingContainer, .shimContainerRelation: break
        }

        self.prevUnhiddenProportionalPositionInsideWorkspaceRect = nil
    }

    override var isHiddenInCorner: Bool {
        prevUnhiddenProportionalPositionInsideWorkspaceRect != nil
    }

    override func getAxSize(_ cm: CancellationMode) async throws -> CGSize? {
        try await macApp.getAxSize(windowId, cm)
    }

    @MainActor override func setAxFrame(_ topLeft: Point?, _ size: CGSize?) {
        macApp.setAxFrame(windowId, topLeft, size)
    }

    override func getAxRect(_ cm: CancellationMode) async throws -> Rect? {
        try await macApp.getAxRect(windowId, cm)
    }
}

extension Window {
    @MainActor
    func relayoutWindow(on workspace: Workspace, _ cm: CancellationMode, forceTile: Bool = false) async throws -> ResOrTimeout<Void> {
        guard WindowDiscoveryInitialization.mayRunAutomaticCommand else { throw CancellationError() }
        let data: ResOrTimeout<BindingData> = forceTile
            ? .succ(unbindAndGetBindingDataForNewTilingWindow(workspace, window: self))
            : try await unbindAndGetBindingDataForNewWindow(self.asMacWindow().windowId, self.asMacWindow().macApp, workspace, window: self, cm)
        guard let data = data.valueOrNilIfTimeout else { return .timeout }
        bind(to: data.parent, adaptiveWeight: data.adaptiveWeight, index: data.index)
        return .succ(())
    }
}

// The function is private because it's unsafe. It leaves the window in unbound state
@MainActor
private func unbindAndGetBindingDataForNewWindow(_ windowId: OpaqueWindowId, _ macApp: MacApp, _ workspace: Workspace, window: Window?, _ cm: CancellationMode) async throws -> ResOrTimeout<BindingData> {
    let continuation = window.map { WindowCommandContinuation.beforeMutation($0) }
    let windowLevel = try await macApp.getWindowLevel(windowId, cm)
    let windowType = try await macApp.getAxUiElementWindowType(windowId, windowLevel, cm)
    guard WindowDiscoveryInitialization.mayRunAutomaticCommand,
          continuation?.mayContinue != false else { throw CancellationError() }
    return windowType.map { windowType in
        switch windowType {
            case .popup: BindingData(parent: macosPopupWindowsContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
            case .dialog: BindingData(parent: workspace.floatingWindowsContainer, adaptiveWeight: WEIGHT_AUTO, index: INDEX_BIND_LAST)
            case .window: unbindAndGetBindingDataForNewTilingWindow(workspace, window: window)
        }
    }
}

// The function is private because it's unsafe. It leaves the window in unbound state
@MainActor
private func unbindAndGetBindingDataForNewTilingWindow(_ workspace: Workspace, window: Window?) -> BindingData {
    window?.unbindFromParent() // It's important to unbind to get correct data from below
    if let (tilingParent, index) = workspace.mostRecentWindowRecursive?.nearestAliveTilingParent() {
        return BindingData(parent: tilingParent, adaptiveWeight: WEIGHT_AUTO, index: index + 1)
    } else {
        return BindingData(
            parent: workspace.rootTilingContainer,
            adaptiveWeight: WEIGHT_AUTO,
            index: INDEX_BIND_LAST,
        )
    }
}

@MainActor
func runOnWindowDetected(ifConventional window: Window) async {
    // Reapplying saved discovery rules is automatic initialization. A separate
    // input task (or an explicit run-callback command) still supersedes pending
    // restoration; it must not inherit this registration-only scope.
    await WindowDiscoveryInitialization.run(for: window) {
        await WindowRestorationMutation.$isAutomaticDiscovery.withValue(true) {
            switch window.windowParentCases {
                case .tilingContainer, .floatingWindowsContainer, .macosMinimizedWindowsContainer,
                     .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer:
                    let layout = global_layoutForNextDetectedWindow
                    global_layoutForNextDetectedWindow = nil
                    if let layout {
                        await LayoutCommand(args: LayoutCmdArgs(rawArgs: [], toggleBetween: [layout]))
                            .run(.defaultEnv.withWindowId(window.windowId), .emptyStdin)
                    }
                    _ = await onWindowDetected(.defaultEnv, CmdIoImpl.emptyStdinIgnoringOut, window)
                    // Upstream uses a `defer` here. Nothing above throws or returns early, so this
                    // is the same order. Swift 6.4 runs a `defer` that awaits inside a closure off
                    // the main actor; this code reads main-actor state.
                    if let layout, WindowDiscoveryInitialization.mayRunAutomaticCommand {
                        await LayoutCommand(args: LayoutCmdArgs(rawArgs: [], toggleBetween: [layout]))
                            .run(.defaultEnv.withWindowId(window.windowId), .emptyStdin)
                    }
                case .macosPopupWindowsContainer, nil:
                    break
            }
        }
    }
}

@MainActor
func onWindowDetected(_ env: CmdEnv, _ io: CmdIo, _ window: Window) async -> Int32ExitCode {
    broadcastEvent(.windowDetected(
        windowId: window.windowId,
        workspace: window.nodeWorkspace?.name,
        appBundleId: window.app.rawAppBundleId,
        appName: window.app.name,
    ))
    var lastExitCode = Int32ExitCode.succ
    for callback in config.onWindowDetected {
        guard WindowDiscoveryInitialization.mayRunAutomaticCommand else { return .fail }
        let matches = await callback.matches(window)
        guard WindowDiscoveryInitialization.mayRunAutomaticCommand else { return .fail }
        if !matches { continue }
        lastExitCode = await callback.run.run(env.withWindowId(window.windowId), io)
        if !callback.checkFurtherCallbacks {
            return lastExitCode
        }
    }
    return lastExitCode
}

extension WindowDetectedCallback {
    @MainActor
    func matches(_ window: Window) async -> Bool {
        switch self.matcher {
            case .legacy(let matcher):
                if let startupMatcher = matcher.duringAeroSpaceStartup, startupMatcher != isStartup {
                    return false
                }
                if let regex = matcher.windowTitleRegexSubstring, (try? await window.getTitle(.nonCancellable))?.contains(caseInsensitiveRegex: regex) != true {
                    return false
                }
                if let appId = matcher.appId, appId != window.app.rawAppBundleId {
                    return false
                }
                if let regex = matcher.appNameRegexSubstring, !(window.app.name ?? "").contains(caseInsensitiveRegex: regex) {
                    return false
                }
                if let workspace = matcher.workspace, workspace != window.nodeWorkspace?.name {
                    return false
                }
                return true
            case .command(let command):
                return await command.run(.defaultEnv.withWindowId(window.windowId), .emptyStdin).exitCode.rawValue == 0
        }
    }
}
