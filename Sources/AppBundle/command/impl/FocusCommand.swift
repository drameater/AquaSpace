import AppKit
import Common

struct FocusCommand: Command {
    let args: FocusCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        guard WindowDiscoveryInitialization.mayRunAutomaticFocus else { return .fail }
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }
        // Accepted explicit focus intent supersedes older automatic focus even
        // when native reads suspend or a workspace boundary leaves focus as-is.
        WindowDiscoveryInitialization.recordUserFocus()
        let continuation = target.windowOrNil.map { WindowCommandContinuation($0) }
        if let window = target.windowOrNil, await shouldFailBecauseFullscreen_nonCancellable(
            window: window,
            failIfFullscreen: args.failIfFullscreen,
            failIfMacosNativeFullscreen: args.failIfMacosNativeFullscreen,
        ) {
            return .fail
        }
        guard WindowDiscoveryInitialization.mayRunAutomaticFocus,
              continuation?.mayContinue != false else { return .fail }
        // todo bug: floating windows break mru
        let floatingWindows = args.floatingAsTiling ? await makeFloatingWindowsSeenAsTiling(workspace: target.workspace) : []
        defer {
            if args.floatingAsTiling {
                restoreFloatingWindows(floatingWindows: floatingWindows, workspace: target.workspace)
            }
        }
        guard WindowDiscoveryInitialization.mayRunAutomaticFocus,
              continuation?.mayContinue != false else { return .fail }
        return _run(target, io)
    }

    @MainActor private func _run(_ target: LiveFocus, _ io: CmdIo) -> BinaryExitCode {
        switch args.target {
            case .direction(let direction):
                let window = target.windowOrNil
                if let (parent, _, neighborIndex) = window?.closestParent(hasInhabitedChildrenInDirection: direction, withLayout: nil) {
                    guard let windowToFocus = parent.children[neighborIndex]
                        .findInhabitedLeafWindowRecursive(snappedTo: direction.opposite) else { return .fail(io.err(bugPrompt())) }
                    return .from(bool: windowToFocus.focusWindow())
                } else {
                    return hitWorkspaceBoundaries(target, io, args, direction)
                }
            case .windowId(let windowId):
                if let windowToFocus = Window.get(byId: windowId) {
                    return .from(bool: windowToFocus.focusWindow())
                } else {
                    return .fail(io.err("Can't find window with ID \(windowId)"))
                }
            case .dfsIndex(let dfsIndex):
                if let windowToFocus = target.workspace.rootTilingContainer.allInhabitedLeafWindowsRecursive.getOrNil(atIndex: Int(dfsIndex)) {
                    return .from(bool: windowToFocus.focusWindow())
                } else {
                    return .fail(io.err("Can't find window with DFS index \(dfsIndex)"))
                }
            case .dfsRelative(let nextPrev):
                let windows = target.workspace.rootTilingContainer.allInhabitedLeafWindowsRecursive
                guard let currentIndex = windows.firstIndex(where: { $0 == target.windowOrNil }) else {
                    return .fail
                }
                var targetIndex = switch nextPrev {
                    case .dfsNext: currentIndex + 1
                    case .dfsPrev: currentIndex - 1
                }
                if !(0 ..< windows.count).contains(targetIndex) {
                    switch args.boundariesAction {
                        case .stop: return .succ
                        case .fail: return .fail
                        case .wrapAroundTheWorkspace: targetIndex = (targetIndex + windows.count) % windows.count
                        case .wrapAroundAllMonitors: return .fail(io.err(bugPrompt("Must be discarded by args parser")))
                    }
                }
                return .from(bool: windows[targetIndex].focusWindow())
        }
    }
}

@MainActor private func hitWorkspaceBoundaries(
    _ target: LiveFocus,
    _ io: CmdIo,
    _ args: FocusCmdArgs,
    _ direction: CardinalDirection,
) -> BinaryExitCode {
    switch args.boundaries {
        case .workspace:
            return switch args.boundariesAction {
                case .stop: .succ
                case .fail: .fail
                case .wrapAroundTheWorkspace: wrapAroundTheWorkspace(target, io, direction)
                case .wrapAroundAllMonitors: .fail(io.err("Must be discarded by args parser"))
            }
        case .allMonitorsOuterFrame:
            let currentMonitor = target.workspace.workspaceMonitorInfo
            guard let (monitors, index) = currentMonitor.findRelativeMonitor(inDirection: direction) else {
                return .fail(io.err(bugPrompt("Should never happen. Can't find the current monitor")))
            }

            if let targetMonitor = monitors.getOrNil(atIndex: index) {
                return .from(bool: targetMonitor.visibleWorkspace.focusWorkspace())
            } else {
                guard let wrapped = monitors.get(wrappingIndex: index) else { return .fail(io.err(bugPrompt("\(index) \(monitors)"))) }
                return hitAllMonitorsOuterFrameBoundaries(target, io, args, direction, wrapped)
            }
    }
}

@MainActor private func hitAllMonitorsOuterFrameBoundaries(
    _ target: LiveFocus,
    _ io: CmdIo,
    _ args: FocusCmdArgs,
    _ direction: CardinalDirection,
    _ wrappedMonitor: MonitorInfo,
) -> BinaryExitCode {
    switch args.boundariesAction {
        case .stop:
            return .succ
        case .fail:
            return .fail
        case .wrapAroundTheWorkspace:
            return wrapAroundTheWorkspace(target, io, direction)
        case .wrapAroundAllMonitors:
            wrappedMonitor.visibleWorkspace.findInhabitedLeafWindowRecursive(snappedTo: direction.opposite)?.markAsMostRecentChild()
            return .from(bool: wrappedMonitor.visibleWorkspace.focusWorkspace())
    }
}

@MainActor private func wrapAroundTheWorkspace(_ target: LiveFocus, _ io: CmdIo, _ direction: CardinalDirection) -> BinaryExitCode {
    guard let windowToFocus = target.workspace.findInhabitedLeafWindowRecursive(snappedTo: direction.opposite) else {
        return .fail(io.err(noWindowIsFocused))
    }
    return .from(bool: windowToFocus.focusWindow())
}

@MainActor private func makeFloatingWindowsSeenAsTiling(workspace: Workspace) async -> [FloatingWindowData] {
    let mruBefore = workspace.mostRecentWindowRecursive
    let mruContinuation = mruBefore.map { WindowCommandContinuation($0, optionalProbe: true) }
    defer {
        if WindowDiscoveryInitialization.mayRunAutomaticFocus, mruContinuation?.mayContinue != false {
            mruBefore?.markAsMostRecentChild()
        }
    }
    let candidates = workspace.floatingWindows.map { ($0, WindowCommandContinuation($0, optionalProbe: true)) }
    let floatingWindowsWithTheirCenters = try? await candidates
        .mapConcurrentlyOnMain(.nonCancellable) { @MainActor @Sendable candidate in
            // todo bug: we shouldn't access ax api here. What if the window was moved but it wasn't committed to ax yet?
            (try? await candidate.0.getCenter(.nonCancellable)).map { (candidate.0, $0, candidate.1) }
        }
        .filterNotNil()
    // All reads are complete before the first window is unbound below. A newer
    // user change or a lost write gate during a read stops the whole command.
    guard WindowDiscoveryInitialization.mayRunAutomaticFocus, let floatingWindowsWithTheirCenters else { return [] }

    var floatingWindows: [FloatingWindowData] = floatingWindowsWithTheirCenters
        .filter { window, _, continuation in continuation.mayContinue && window.parent === workspace.floatingWindowsContainer }
        .compactMap { (window, center, _) -> FloatingWindowData? in
            let tilingParent: TilingContainer
            let index: Int
            if let target = center.coerce(in: workspace.workspaceMonitorInfo.visibleRectPaddedByOuterGaps)?
                .findWindowRecursively(in: workspace.rootTilingContainer, virtual: true, fullscreenCoversAll: false)
            {
                guard let targetCenter = target.lastAppliedLayoutVirtualRect?.center else { return nil }
                guard let _tilingParent = target.parent as? TilingContainer else { return nil }
                tilingParent = _tilingParent
                index = switch tilingParent.layout {
                    case .tiles:
                        center.getProjection(tilingParent.orientation) >= targetCenter.getProjection(tilingParent.orientation)
                            ? target.ownIndex(in: .all).orDie() + 1
                            : target.ownIndex(in: .all).orDie()
                    case .accordion:
                        center.getProjection(tilingParent.orientation) >= targetCenter.getProjection(tilingParent.orientation)
                            ? tilingParent.children.count
                            : 0
                }
            } else {
                index = 0
                tilingParent = workspace.rootTilingContainer
            }

            let data = window.unbindFromParent()
            return FloatingWindowData(
                window: window,
                center: center,
                tilingParent: tilingParent,
                adaptiveWeight: data.adaptiveWeight,
                index: index,
                userMutationToken: window.userMutationToken,
            )
        }
        .sortedBy { $0.center.getProjection($0.tilingParent.orientation) }
        .reversed()

    for index in floatingWindows.indices { // Make floating windows be seen as tiling
        let floating = floatingWindows[index]
        floating.window.bind(to: floating.tilingParent, adaptiveWeight: 1, index: floating.index)
        floatingWindows[index].userMutationToken = floating.window.userMutationToken
    }
    return floatingWindows
}

@MainActor private func restoreFloatingWindows(floatingWindows: [FloatingWindowData], workspace: Workspace) {
    let mruBefore = workspace.mostRecentWindowRecursive
    defer {
        if WindowDiscoveryInitialization.mayRunAutomaticFocus { mruBefore?.markAsMostRecentChild() }
    }
    for floating in floatingWindows {
        // Undo only our untouched temporary binding, preserving newer user choices.
        guard Window.get(byId: floating.window.windowId) === floating.window,
              floating.window.parent === floating.tilingParent,
              floating.window.userMutationToken == floating.userMutationToken else { continue }
        floating.window.bind(to: workspace.floatingWindowsContainer, adaptiveWeight: floating.adaptiveWeight, index: INDEX_BIND_LAST)
    }
}

private struct FloatingWindowData {
    let window: Window
    let center: Point

    let tilingParent: TilingContainer
    let adaptiveWeight: CGFloat
    let index: Int
    var userMutationToken: UUID
}

extension TreeNode {
    @MainActor func findInhabitedLeafWindowRecursive(snappedTo direction: CardinalDirection) -> Window? {
        switch nodeCases {
            case .workspace(let workspace):
                return workspace.rootTilingContainer.findInhabitedLeafWindowRecursive(snappedTo: direction)
            case .window(let window):
                return window.lifeStatus.isInhabited ? window : nil
            case .tilingContainer(let container):
                if direction.orientation == container.orientation {
                    return (direction.isPositive ? container.inhabitedChildren.last : container.inhabitedChildren.first)?
                        .findInhabitedLeafWindowRecursive(snappedTo: direction)
                } else {
                    return container.mostRecentInhabitedChild?.findInhabitedLeafWindowRecursive(snappedTo: direction)
                }
            case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer,
                 .macosPopupWindowsContainer, .macosHiddenAppsWindowsContainer,
                 .monitor, .workspacesContainer,
                 .floatingWindowsContainer:
                die("Impossible")
        }
    }
}
