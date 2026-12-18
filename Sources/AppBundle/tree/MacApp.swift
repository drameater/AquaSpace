import AppKit
import Common

// Potential alternative implementation
// https://github.com/swiftlang/swift-evolution/blob/main/proposals/0392-custom-actor-executors.md
// (only available since #macos14)
final class MacApp: AbstractApp {
    /*conforms*/ let pid: Int32
    /*conforms*/ let rawAppBundleId: String?
    let appId: KnownBundleId?
    let nsApp: NSRunningApplication
    private let axApp: ThreadGuardedValue<AXUIElement>
    private let appAxSubscriptions: ThreadGuardedValue<[AxSubscription]> // keep subscriptions in memory
    private let windows: ThreadGuardedValue<[UInt32: AxWindow]> = .init([:])
    private let nativeTabs: ThreadGuardedValue<AxNativeTabState> // AquaSpace native tab detector
    private var windowsCount = 0
    var lastFocusedNativeWindowOpaqueId: OpaqueWindowId? = nil
    private var thread: Thread?
    private var setFrameJobs: [OpaqueWindowId: RunLoopJob] = [:]
    private var windowIdMapping = BiDictionary<OpaqueWindowId, UInt32>()
    @MainActor private static var focusJob: RunLoopJob? = nil

    /*conforms*/ var name: String? { nsApp.localizedName }
    /*conforms*/ var execPath: String? { nsApp.executableURL?.path }
    /*conforms*/ var bundlePath: String? { nsApp.bundleURL?.path }

    // todo think if it's possible to integrate this global mutable state to https://github.com/nikitabobko/AeroSpace/issues/1215
    //      and make deinitialization automatic in deinit
    @MainActor static var allAppsMap: [pid_t: MacApp] = [:]
    @MainActor private static var wipPids: [pid_t: AwaitableOneTimeBroadcastLatch] = [:]

    private init(
        _ nsApp: NSRunningApplication,
        _ axApp: AXUIElement,
        _ axSubscriptions: [AxSubscription],
        _ thread: Thread,
        _ windowServerIds: [Int32: Set<UInt32>]?,
    ) {
        self.nsApp = nsApp
        self.axApp = .init(axApp)
        self.pid = nsApp.processIdentifier
        self.nativeTabs = .init(AxNativeTabState(pid: nsApp.processIdentifier, serverIds: windowServerIds))
        self.rawAppBundleId = nsApp.bundleIdentifier
        self.appId = nsApp.bundleIdentifier.flatMap { KnownBundleId.init(rawValue: $0) }
        assert(!axSubscriptions.isEmpty)
        self.appAxSubscriptions = .init(axSubscriptions)
        self.thread = thread
    }

    @MainActor @discardableResult static func getOrRegister(
        _ nsApp: NSRunningApplication,
        windowServerIds: [Int32: Set<UInt32>]? = nil,
    ) async throws -> MacApp? {
        // Don't perceive any of the lock screen windows as real windows
        // Otherwise, false positive ax notifications might trigger that lead to gcWindows
        if nsApp.bundleIdentifier == lockScreenAppBundleId { return nil }
        let pid = nsApp.processIdentifier
        // AX requests crash if you send them to yourself
        if pid == myPid { return nil }

        if let existing = allAppsMap[pid] { return existing }
        try checkCancellation(.cancellable)
        if let wip = wipPids[pid] {
            try await wip.await(.cancellable)
            return allAppsMap[pid]
        }
        let wip = AwaitableOneTimeBroadcastLatch()
        wipPids[pid] = wip

        let thread = Thread {
            $axTaskLocalAppThreadToken.withValue(AxAppThreadToken(pid: pid, idForDebug: nsApp.idForDebug)) {
                let axApp = AXUIElementCreateApplication(nsApp.processIdentifier)
                let handlers: HandlerToNotifKeyMapping = unsafe [
                    (refreshObs, [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification] + (experimentalNativeTabs ? [kAXMainWindowChangedNotification] : [])),
                ]
                let job = RunLoopJob(.cancellable)
                let subscriptions = (try? unsafe AxSubscription.bulkSubscribe(nsApp, axApp, job, handlers)) ?? []
                let isGood = !subscriptions.isEmpty
                let app = isGood ? MacApp(nsApp, axApp, subscriptions, Thread.current, windowServerIds) : nil

                let appAxSubscriptionsThreadGuarded = app?.appAxSubscriptions
                let windowsThreadGuarded = app?.windows
                let nativeTabsThreadGuarded = app?.nativeTabs
                let axAppThreadGuarded = app?.axApp

                Task.startUnstructured { @MainActor in
                    allAppsMap[pid] = app
                    wipPids[pid] = nil
                    await wip.signalToAll()
                }
                if isGood {
                    CFRunLoopRun()

                    // Destroy AX objects in reverse order of their creation
                    appAxSubscriptionsThreadGuarded?.destroy()
                    nativeTabsThreadGuarded?.destroy()
                    windowsThreadGuarded?.destroy()
                    axAppThreadGuarded?.destroy()
                }
            }
        }
        thread.name = "AxAppThread \(nsApp.idForDebug)"
        thread.start()

        try await wip.await(.cancellable)
        return allAppsMap[pid]
    }

    func nativeWindowId(of windowId: OpaqueWindowId) -> UInt32? { experimentalNativeTabs ? windowIdMapping.forward[windowId] : UInt32.init(windowId.rawId) }

    func opaqueWindowId(of nativeWindowId: UInt32) -> OpaqueWindowId? { experimentalNativeTabs ? windowIdMapping.backward[nativeWindowId] : OpaqueWindowId(UInt64(nativeWindowId)) }

    @MainActor private func getOrRegisterOpaqueWindowId(_ nativeWindowId: UInt32) -> OpaqueWindowId {
        if !experimentalNativeTabs { return OpaqueWindowId(UInt64(nativeWindowId)) }
        if let existing = windowIdMapping.backward[nativeWindowId] { return existing }
        let windowId = OpaqueWindowId.nextUniqId()
        windowIdMapping.put(windowId, nativeWindowId)
        return windowId
    }

    func closeAndUnregisterAxWindow(_ windowId: OpaqueWindowId) {
        if serverArgs.isReadOnly { return }
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        guard let nativeWindowId = nativeWindowId(of: windowId) else { return }
        _ = withWindowAsync(windowId, .cancellable) { [windows] window, job in
            guard let closeButton = window.getIndividual(Ax.closeButtonAttr).valueOrNil else { return }
            if AXUIElementPerformAction(closeButton.cast, kAXPressAction as CFString) == .success {
                windows.threadGuarded.removeValue(forKey: nativeWindowId)
            }
        }
    }

    func getAxSize(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> CGSize? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.sizeAttr).valueOrNil
        }
    }

    // todo merge together with detectNewWindows
    @MainActor func getFocusedWindow(_ cm: CancellationMode) async throws -> Window? {
        let previousFocusedId = lastFocusedNativeWindowOpaqueId.flatMap { nativeWindowId(of: $0) }
        let previousIsManaged = lastFocusedNativeWindowOpaqueId.flatMap { MacWindow.allWindowsMap[$0] }?.macApp === self
        let focused = try await thread?.runInLoop(cm) { [nsApp, axApp, windows, nativeTabs, previousFocusedId, previousIsManaged] job -> (UInt32, NativeTabUpdate)? in
            guard let focused = axApp.threadGuarded.getIndividual(Ax.focusedWindowAttr).valueOrNil,
                  let window = try windows.threadGuarded.getOrRegisterAxWindow(windowId: focused.windowId, focused.ax.cast, nsApp, job)
            else { return nil }
            if !previousIsManaged || previousFocusedId != window.windowId {
                _ = try nativeTabs.threadGuarded.reconcile(axApp.threadGuarded.getIndividual(Ax.windowsAttr).valueOrNil, job, isAppHidden: nsApp.isHidden)
            }
            for oldId in nativeTabs.threadGuarded.inactiveWindowIds {
                windows.threadGuarded.removeValue(forKey: oldId)
            }
            return (nativeTabs.threadGuarded.focusedRepresentative(window.windowId), nativeTabs.threadGuarded.update)
        }
        guard let (nativeWindowId, update) = focused else { return nil }
        try await applyNativeTabUpdate(update)
        return try await MacWindow.getOrRegister(windowId: getOrRegisterOpaqueWindowId(nativeWindowId), macApp: self)
    }

    struct RestorationWindowProof: Sendable {
        let token: UUID
        let type: AxUiElementWindowType
        let isNativeTab: Bool
        let focused: Bool
    }

    /// Uses the existing registered root AND a fresh exposed root. Never guesses
    /// an AX object from WindowServer IDs or promotes an inactive tab to a window.
    /// `id` is the macOS window ID: pending restoration rows name windows by it.
    func restorationWindowProof(_ id: UInt32, level: MacOsWindowLevel?) async throws -> RestorationWindowProof? {
        try await thread?.runInLoop(.cancellable) { [nsApp, axApp, windows, nativeTabs] job in
            guard let window = windows.threadGuarded[id], window.ax.containingNativeWindowId().valueOrNil == id,
                  !nativeTabs.threadGuarded.inactiveWindowIds.contains(id),
                  let exposed = axApp.threadGuarded.getIndividual(Ax.windowsAttr).valueOrNil
            else { return nil }
            let matches = exposed.filter { $0.windowId == id }
            guard matches.count == 1, CFEqual(matches[0].ax, window.ax) else { return nil }
            var pid: Int32 = 0
            guard unsafe AXUIElementGetPid(window.ax, &pid) == .success, pid == nsApp.processIdentifier,
                  let children = window.ax.getIndividual(Ax.childrenAttr).valueOrNil else { return nil }
            var isNativeTab = false
            for child in children {
                guard let role = child.getIndividual(Ax.roleAttr).valueOrNil else { return nil }
                if role == kAXTabGroupRole {
                    guard let tabs = child.getIndividual(Ax.tabsAttr).valueOrNil, !tabs.isEmpty,
                          tabs.allSatisfy({ $0.getIndividual(Ax.subroleAttr).valueOrNil == "AXTabButton" }) else { return nil }
                    isNativeTab = isNativeTab || tabs.count > 1
                }
            }
            try job.checkCancellation()
            // A timed-out read is no proof. The assignment stays pending for a later attempt.
            guard case .succ(let type) = window.ax.getWindowType(axApp: axApp.threadGuarded,
                nsApp.bundleIdentifier.flatMap(KnownBundleId.init(rawValue:)), nsApp.activationPolicy, level) else { return nil }
            return RestorationWindowProof(token: window.restorationToken,
                type: type,
                isNativeTab: isNativeTab,
                focused: nsApp.isActive && axApp.threadGuarded.getIndividual(Ax.focusedWindowAttr).valueOrNil?.windowId == id)
        }
    }

    /// Applies one native tab update of AquaSpace's detector to the model tree.
    /// The update names windows by macOS window ID; the model uses opaque IDs.
    @MainActor
    func applyNativeTabUpdate(_ update: NativeTabUpdate) async throws {
        WindowManagerHandoff.cancelPendingNativeTabAssignments(update, pid: pid)
        let replacements = update.replacements
        let exposedWindowIds = update.exposedWindowIds
        func model(_ nativeId: UInt32) -> MacWindow? {
            opaqueWindowId(of: nativeId).flatMap { MacWindow.allWindowsMap[$0] }
        }
        func managedOwner(_ id: UInt32) -> MacWindow? {
            var queue = [id]
            var seen: Set<UInt32> = []
            while let next = queue.popLast() {
                guard seen.insert(next).inserted else { continue }
                if let window = model(next), window.macApp === self { return window }
                if let old = replacements[next] { queue.append(old) }
                queue += replacements.filter { $0.value == next }.map(\.key)
                if let destination = update.absorptions[next] { queue.append(destination) }
            }
            return nil
        }
        func managedNativeIds() -> Set<UInt32> {
            Set(MacWindow.allWindows.filter { $0.macApp === self }.compactMap(\.nativeWindowId))
        }
        for (newId, sourceId) in update.inheritances where exposedWindowIds.contains(newId) {
            if let workspace = managedOwner(sourceId)?.nodeWorkspace {
                try await MacWindow.getOrRegister(windowId: getOrRegisterOpaqueWindowId(newId), macApp: self, nativeTabWorkspace: workspace)
            }
        }
        let plan = nativeTabTransferPlan(replacements: replacements, managedWindowIds: managedNativeIds(), exposedWindowIds: exposedWindowIds)
        for (newId, oldId) in plan {
            guard let oldWindowId = opaqueWindowId(of: oldId) else { continue }
            setFrameJobs.removeValue(forKey: oldWindowId)?.cancel()
            try await MacWindow.getOrRegister(windowId: getOrRegisterOpaqueWindowId(newId), macApp: self, replacingNativeTabWindowId: oldWindowId)
        }
        for (oldId, destination) in update.absorptions where !exposedWindowIds.contains(oldId) {
            guard let oldWindowId = opaqueWindowId(of: oldId), let destinationWindowId = opaqueWindowId(of: destination) else { continue }
            setFrameJobs.removeValue(forKey: oldWindowId)?.cancel()
            MacWindow.absorbNativeTabWindow(oldWindowId, into: destinationWindowId, macApp: self)
        }
        let completedAbsorptions = update.absorptions.filter { model($0.key) == nil && model($0.value) != nil }
        let completedInheritances = update.inheritances.filter { model($0.key) != nil }
        let managedIds = managedNativeIds().intersection(exposedWindowIds)
        let remaining = replacements.filter {
            !nativeTabReplacementHasManagedSuccessor($0.key, replacements: replacements, managedWindowIds: managedIds)
        }
        // Keep the handoff queued across cancellation and chained rapid tab selections.
        let completed = Set(replacements.keys).subtracting(remaining.keys)
        try await thread?.runInLoop(.nonCancellable) { [nativeTabs] _ in
            nativeTabs.threadGuarded.acknowledge(replacements.filter { completed.contains($0.key) })
            nativeTabs.threadGuarded.acknowledgeTopology(absorptions: completedAbsorptions, inheritances: completedInheritances)
        }
    }

    @MainActor func nativeFocus(_ windowId: OpaqueWindowId) {
        if !WindowManagerHandoff.canControlWindows { return }
        if serverArgs.isReadOnly { return }
        MacApp.focusJob?.cancel()
        // Performance optimization. If possible avoid doing AX requests
        // (important for apps which are slow at responding even such basic AX requests. E.g. Godot)
        // Beware of the macOS bug: https://github.com/nikitabobko/AeroSpace/issues/101
        if (!NSScreen.screensHaveSeparateSpaces || globalUnsortedMonitorInfos.count == 1) &&
            (lastFocusedNativeWindowOpaqueId == windowId || windowsCount == 1)
        {
            if #available(macOS 14, *) {
                nsApp.activate()
            } else {
                // Deprecated since #macos14
                nsApp.activate(options: .activateIgnoringOtherApps)
            }
        } else {
            MacApp.focusJob = withWindowAsync(windowId, .cancellable) { [nsApp] window, job in
                // Raise firstly to make sure that by the time we activate the app, the window would be already on top
                window.set(Ax.isMainAttr, true)
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                if #available(macOS 14, *) {
                    nsApp.activate()
                } else {
                    // Deprecated since #macos14
                    nsApp.activate(options: .activateIgnoringOtherApps)
                }
            }
        }
    }

    @MainActor func setAxFrame(_ windowId: OpaqueWindowId, _ topLeft: Point?, _ size: CGSize?) {
        if !WindowManagerHandoff.canControlWindows { return }
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { [axApp] window, job in
            try disableAnimations(app: axApp.threadGuarded, job) {
                try setFrame(window, topLeft, size, job)
            }
        }
    }

    @MainActor func cancelPendingFrames() {
        Self.focusJob?.cancel()
        Self.focusJob = nil
        for job in setFrameJobs.values { job.cancel() }
        setFrameJobs.removeAll()
    }

    @MainActor func drainWindowWrites() async {
        _ = try? await thread?.runInLoop(.nonCancellable) { _ in true }
    }

    @MainActor func setAxFrameForTermination(_ windowId: OpaqueWindowId, _ topLeft: Point?, _ size: CGSize?) {
        if !WindowManagerHandoff.canControlWindows { return }
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        let semaphore = DispatchSemaphore(value: 0)
        let job = withWindowAsync(windowId, .nonCancellable) { [axApp] window, job in
            try? disableAnimations(app: axApp.threadGuarded, job) {
                try setFrame(window, topLeft, size, job)
            }
            semaphore.signal()
        }
        switch job.isCancelled {
            case true: return
            case false: semaphore.wait()
        }
    }

    func getAxWindowsCount(_ cm: CancellationMode) async throws -> Int? {
        try await thread?.runInLoop(cm) { [axApp] job in
            axApp.threadGuarded.getIndividual(Ax.windowsAttr).valueOrNil?.count
        }
    }

    func getAxRect(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Rect? {
        try await withWindow(windowId, cm) { window, _ in
            AppBundle::getAxRect(window: window)
        }
    }

    func getAxRectForTermination(_ windowId: OpaqueWindowId) -> Rect? {
        let future = CompletableFuture<Rect?>()
        let job = withWindowAsync(windowId, .nonCancellable) { window, _ in
            future.complete(AppBundle::getAxRect(window: window))
        }
        return switch job.isCancelled {
            case true: nil
            case false: future.blockingGet()
        }
    }

    func isWindowHeuristic(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> ResOrTimeout<Bool> {
        return try await withWindow(windowId, cm) { [nsApp, axApp, appId] window, job in
            window.isWindowHeuristic(axApp: axApp.threadGuarded, appId, nsApp.activationPolicy, windowLevel)
        } ?? .succ(false)
    }

    func getAxUiElementWindowType(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> ResOrTimeout<AxUiElementWindowType> {
        return try await withWindow(windowId, cm) { [nsApp, axApp, appId] window, job in
            window.getWindowType(axApp: axApp.threadGuarded, appId, nsApp.activationPolicy, windowLevel)
        } ?? .succ(.window)
    }

    func isDialogHeuristic(_ windowId: OpaqueWindowId, _ windowLevel: MacOsWindowLevel?, _ cm: CancellationMode) async throws -> ResOrTimeout<Bool> {
        try await withWindow(windowId, cm) { [appId] window, job in
            window.isDialogHeuristic(appId, windowLevel)
        } ?? .succ(false)
    }

    func setNativeFullscreen(_ windowId: OpaqueWindowId, _ value: Bool) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { window, job in
            window.set(Ax.isFullscreenAttr, value)
        }
    }

    func setNativeMinimized(_ windowId: OpaqueWindowId, _ value: Bool) {
        setFrameJobs.removeValue(forKey: windowId)?.cancel()
        setFrameJobs[windowId] = withWindowAsync(windowId, .cancellable) { window, job in
            window.set(Ax.minimizedAttr, value)
        }
    }

    func dumpWindowAxInfo(windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> [String: Json] {
        try await withWindow(windowId, cm) { window, job in
            dumpAxRecursive(window, .window)
        } ?? [:]
    }

    func dumpAppAxInfo(_ cm: CancellationMode) async throws -> [String: Json] {
        try await thread?.runInLoop(cm) { [axApp] job in
            dumpAxRecursive(axApp.threadGuarded, .app)
        } ?? [:]
    }

    func getAxTitle(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> String? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.titleAttr).valueOrNil
        }
    }

    func isMacosNativeFullscreen(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Bool? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.isFullscreenAttr).valueOrNil
        }
    }

    func isMacosNativeMinimized(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> Bool? {
        try await withWindow(windowId, cm) { window, job in
            window.getIndividual(Ax.minimizedAttr).valueOrNil
        }
    }

    func getMacosWindowNativeState(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> MacosWindowNativeState? {
        try await withWindow(windowId, cm) { window, job in
            let (isFullscreen, isMinimized) = window.getMultiple(Ax.isFullscreenAttr, Ax.minimizedAttr)
            if isFullscreen.valueOrNil == true { return .nativeFullscreen }
            if isMinimized.valueOrNil == true { return .nativeMinimized }
            return .normal
        }
    }

    @MainActor func getWindowLevel(_ windowId: OpaqueWindowId, _ cm: CancellationMode) async throws -> MacOsWindowLevel? {
        guard let nativeWindowId = nativeWindowId(of: windowId) else { return nil }
        return try await AppBundle::getWindowLevel(forNativeId: nativeWindowId, cm)
    }

    @MainActor static func refreshAllAndGetAliveWindowIds(
        frontmostAppBundleId: String?,
    ) async throws -> [MacApp: WindowRefresh] {
        // One WindowServer read per refresh, off the main actor, shared by every app.
        // Tab reconciliation never uses it under the lock screen or while the left
        // mouse button is down. If the button is released meanwhile, a reconciliation
        // given nil reads its own copy on its AX thread, as before.
        let needsWindowServerIds = frontmostAppBundleId != lockScreenAppBundleId && !isLeftMouseButtonDown
        async let windowServerRead = needsWindowServerIds ? readWindowServerWindowIdsByPid() : nil
        for app in MacApp.allAppsMap.values { // gc dead apps
            try checkCancellation(.cancellable)
            if app.nsApp.isTerminated {
                await app.destroy()
            }
        }
        let windowServerIds = await windowServerRead
        return try await withThrowingTaskGroup(
            of: (MainActorRef<MacApp>, WindowRefresh).self,
            returning: [MacApp: WindowRefresh].self,
        ) { group in
            @MainActor func refreshTheApp(_ app: MacApp) {
                group.addTask { @Sendable @MainActor in
                    return (MainActorRef.init(app), try await app.refreshAndGetAliveWindowIds(
                        frontmostAppBundleId: frontmostAppBundleId,
                        windowServerIds: windowServerIds.map { $0[app.pid] ?? [] },
                    ))
                }
            }
            // Register new apps
            for nsApp in NSWorkspace.shared.runningApplications {
                try checkCancellation(.cancellable)
                if nsApp.activationPolicy == .regular, let app = try await MacApp.getOrRegister(nsApp, windowServerIds: windowServerIds) {
                    refreshTheApp(app)
                }
            }
            for app in MacApp.allAppsMap.values {
                try checkCancellation(.cancellable)
                // "About this Mac" window, TouchID, and a lot of other utility windows
                // We don't monitor them actively as we do for regular apps, but if a window of one of those utility
                // apps got focused it will end up in allAppsMap
                if app.nsApp.activationPolicy != .regular {
                    refreshTheApp(app)
                }
            }
            var result: [MacApp: WindowRefresh] = [:]
            for try await (macAppRef, windowIds) in group {
                result[macAppRef.value] = windowIds
            }
            return result
        }
    }

    /// The windows of one app after a refresh, and the native tab changes that
    /// AquaSpace's detector found in the same AX read.
    struct WindowRefresh: Sendable {
        var windows: ResOrTimeout<[OpaqueWindowId: WindowLifeStatus]> = .succ([:])
        var nativeTabUpdate = NativeTabUpdate()
    }

    @MainActor private func refreshAndGetAliveWindowIds(frontmostAppBundleId: String?, windowServerIds: Set<UInt32>?) async throws -> WindowRefresh {
        if nsApp.isTerminated {
            await destroy()
            return WindowRefresh()
        }
        guard let thread else { return WindowRefresh() }
        let refreshed = try await thread
            .runInLoop(.cancellable) { [nsApp, windows, axApp, nativeTabs, bgTabsScheduledForPrune] (job) -> ResOrTimeout<([UInt32: WindowLifeStatus], [UInt32: AxNativeTabGroupFingerprint], NativeTabUpdate)> in
                let axWindows: [WindowIdAndAxUiElement]
                switch axApp.threadGuarded.getIndividual(Ax.windowsAttr) {
                    case .succ(let it): axWindows = it
                    case .fail: axWindows = []
                    case .timeout: return .timeout
                }
                // AquaSpace native tabs: find tab switches, merges and detaches before the
                // window list is built. An inactive tab leaves the list; its group keeps one slot.
                if frontmostAppBundleId != lockScreenAppBundleId {
                    _ = try nativeTabs.threadGuarded.reconcile(axWindows, job, isAppHidden: nsApp.isHidden, windowServerIds: windowServerIds)
                }
                for oldId in nativeTabs.threadGuarded.inactiveWindowIds {
                    windows.threadGuarded.removeValue(forKey: oldId)
                }
                var aliveOrInvisible: [UInt32: AxWindow] = windows.threadGuarded.filter { !bgTabsScheduledForPrune.contains($0.key) }
                // Second line of defence against lock screen. See the first line of defence: closedWindowsCache
                // Second and third lines of defence are technically needed only to avoid potential flickering
                if frontmostAppBundleId != lockScreenAppBundleId {
                    aliveOrInvisible = try aliveOrInvisible.filter {
                        try job.checkCancellation()
                        return switch $0.value.ax.containingNativeWindowId() {
                            case .succ, .timeout: true
                            case .fail: false
                        }
                    }
                }

                var aliveWindowIds: Set<UInt32> = []
                for (id, window) in axWindows {
                    try job.checkCancellation()
                    try aliveOrInvisible.getOrRegisterAxWindow(windowId: id, window, nsApp, job)
                    aliveWindowIds.insert(id)
                }

                windows.threadGuarded = aliveOrInvisible
                nativeTabs.threadGuarded.observations = nativeTabs.threadGuarded.observations.filter { aliveOrInvisible[$0.key] != nil }
                return .succ((
                    aliveOrInvisible.keys.associate(with: { it in !experimentalNativeTabs || aliveWindowIds.contains(it) ? .alive : .invisible }),
                    aliveOrInvisible.mapValues(\.fingerprint),
                    nativeTabs.threadGuarded.update,
                ))
            }
        guard case .succ((var aliveOrInvisible, let fingerprints, let nativeTabUpdate)) = refreshed else {
            return WindowRefresh(windows: .timeout)
        }
        bgTabsScheduledForPrune = []
        windowsCount = aliveOrInvisible.count

        nonidempotentNativeTabSwapHeuristic(&aliveOrInvisible, fingerprints)

        var aliveOrInvisibleMap: [OpaqueWindowId: WindowLifeStatus] = [:]
        for (id, lifeStatus) in aliveOrInvisible {
            aliveOrInvisibleMap[getOrRegisterOpaqueWindowId(id)] = lifeStatus
        }
        for windowId in setFrameJobs.keys {
            if !aliveOrInvisibleMap.keys.contains(windowId) {
                setFrameJobs.removeValue(forKey: windowId)?.cancel()
            }
        }
        windowIdMapping.removeAll { windowId, _ in
            aliveOrInvisibleMap[windowId] == nil && MacWindow.allWindowsMap[windowId] == nil && !isInClosedWindowsCache(windowId)
        }
        return WindowRefresh(windows: .succ(aliveOrInvisibleMap), nativeTabUpdate: nativeTabUpdate)
    }

    @MainActor
    func invalidateNativeTabObservations() {
        thread?.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { [nativeTabs] _ in
            nativeTabs.threadGuarded.invalidateObservations()
        }
    }

    private var bgTabsScheduledForPrune: Set<UInt32> = []
    private var lifeStatusesOfLastRefresh: [UInt32: WindowLifeStatus] = [:]
    private var fingerprintsOfLastRefresh: [UInt32: AxNativeTabGroupFingerprint] = [:]
    @MainActor private func nonidempotentNativeTabSwapHeuristic(
        _ aliveOrInvisible: inout [UInt32: WindowLifeStatus],
        _ fingerprints: [UInt32: AxNativeTabGroupFingerprint],
    ) {
        if !experimentalNativeTabs { return }
        let noLongerAlive = lifeStatusesOfLastRefresh.filter { (id, lifeStatus) in lifeStatus == .alive && aliveOrInvisible[id] != .alive }
        let becameAlive = aliveOrInvisible.filter { (id, lifeStatus) in lifeStatus == .alive && lifeStatusesOfLastRefresh[id] != .alive }
        if let backgroundTabId = noLongerAlive.singleOrNil()?.key,
           let frontmostTabId = becameAlive.singleOrNil()?.key,
           let backgroundTabFingerprint = fingerprintsOfLastRefresh[backgroundTabId],
           backgroundTabFingerprint == fingerprints[frontmostTabId]
        {
            let tabGroupWindowId = getOrRegisterOpaqueWindowId(backgroundTabId)
            windowIdMapping.put(tabGroupWindowId, frontmostTabId)
            aliveOrInvisible[backgroundTabId] = nil
            bgTabsScheduledForPrune.insert(backgroundTabId)
        }

        lifeStatusesOfLastRefresh = aliveOrInvisible
        fingerprintsOfLastRefresh = fingerprints
    }

    private func destroy() async {
        _ = await Task.startUnstructured { @MainActor [pid] in _ = MacApp.allAppsMap.removeValue(forKey: pid) }.result
        for (_, job) in setFrameJobs {
            job.cancel()
        }
        setFrameJobs = [:]
        thread?.runInLoopAsync(job: RunLoopJob(.nonCancellable)) { job in CFRunLoopStop(CFRunLoopGetCurrent()) }
        thread = nil // Disallow all future job submissions
    }

    private func withWindow<T>(
        _ windowId: OpaqueWindowId,
        _ cm: CancellationMode,
        _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> T?,
    ) async throws -> T? {
        guard let nativeWindowId = nativeWindowId(of: windowId) else { return nil }
        return try await thread?.runInLoop(cm) { [windows] job in
            guard let window = windows.threadGuarded[nativeWindowId] else { return nil }
            return try body(window.ax, job)
        }
    }

    private func withWindowAsync(_ windowId: OpaqueWindowId, _ cm: CancellationMode, _ body: @Sendable @escaping (AXUIElement, RunLoopJob) throws -> ()) -> RunLoopJob {
        guard WindowManagerHandoff.permitsAXWrites else { return .cancelled }
        guard let nativeWindowId = nativeWindowId(of: windowId) else { return .cancelled }
        return thread?.runInLoopAsync(job: RunLoopJob(cm)) { [windows] job in
            guard WindowManagerHandoff.permitsAXWrites, let window = windows.threadGuarded[nativeWindowId] else { return }
            try? body(window.ax, job)
        } ?? .cancelled
    }
}

// periphery:ignore - Equatable
private struct AxNativeTabGroupFingerprint: Equatable, Sendable {
    var axSubrole: String
    var hasCloseButton: Bool
    var hasFullscreenButton: Bool
    var hasMinimizeButton: Bool
}

private final class AxWindow {
    let restorationToken = UUID()
    let windowId: UInt32
    let ax: AXUIElement
    let fingerprint: AxNativeTabGroupFingerprint
    // periphery:ignore
    private let axSubscriptions: [AxSubscription] // keep subscriptions in memory

    private init(windowId: UInt32, _ ax: AXUIElement, _ fingerprint: AxNativeTabGroupFingerprint, _ axSubscriptions: [AxSubscription]) {
        self.windowId = windowId
        self.ax = ax
        self.fingerprint = fingerprint
        assert(!axSubscriptions.isEmpty)
        self.axSubscriptions = axSubscriptions
    }

    static func new(windowId: UInt32, _ ax: AXUIElement, _ nsApp: NSRunningApplication, _ job: RunLoopJob) throws -> AxWindow? {
        let (subrole, closeButton, fullscreenButton, minimizeButton) = ax.getMultiple(
            Ax.subroleAttr,
            Ax.closeButtonAttr,
            Ax.fullscreenButtonAttr,
            Ax.minimizeButtonAttr,
        )
        guard case .succ(let subrole) = subrole.asResOrTimeout,
              case .succ(let closeButton) = closeButton.asResOrTimeout,
              case .succ(let fullscreenButton) = fullscreenButton.asResOrTimeout,
              case .succ(let minimizeButton) = minimizeButton.asResOrTimeout
        else { return nil }
        let fingerprint = AxNativeTabGroupFingerprint(
            axSubrole: subrole ?? "",
            hasCloseButton: closeButton != nil,
            hasFullscreenButton: fullscreenButton != nil,
            hasMinimizeButton: minimizeButton != nil,
        )
        let handlers: HandlerToNotifKeyMapping = unsafe [
            (refreshObs, [kAXUIElementDestroyedNotification, kAXWindowDeminiaturizedNotification, kAXWindowMiniaturizedNotification]),
            (movedObs, [kAXMovedNotification]),
            (resizedObs, [kAXResizedNotification]),
        ]
        let subscriptions = try unsafe AxSubscription.bulkSubscribe(nsApp, ax, job, handlers)
        if subscriptions.isEmpty { return nil }
        return AxWindow(windowId: windowId, ax, fingerprint, subscriptions)
    }
}

extension [UInt32: AxWindow] {
    @discardableResult fileprivate mutating func getOrRegisterAxWindow(
        windowId id: UInt32,
        _ axWindow: AXUIElement,
        _ nsApp: NSRunningApplication,
        _ job: RunLoopJob,
    ) throws -> AxWindow? {
        if let existing = self[id] { return existing }
        // Delay new window detection if mouse is down
        // It helps with apps that allow dragging their tabs out to create new windows
        // https://github.com/nikitabobko/AeroSpace/issues/1001
        if isLeftMouseButtonDown { return nil }

        if let window = try AxWindow.new(windowId: id, axWindow, nsApp, job) {
            self[id] = window
            return window
        } else {
            return nil
        }
    }
}

private func getAxRect(window: AXUIElement) -> Rect? {
    let (topLeftCorner, size) = window.getMultiple(Ax.topLeftCornerAttr, Ax.sizeAttr)
    guard let topLeftCorner = topLeftCorner.valueOrNil, let size = size.valueOrNil else { return nil }
    return Rect(topLeftX: topLeftCorner.x, topLeftY: topLeftCorner.y, width: size.width, height: size.height)
}

private func setFrame(_ window: AXUIElement, _ topLeft: Point?, _ size: CGSize?, _ job: RunLoopJob) throws {
    // Set size and then the position. The order is important https://github.com/nikitabobko/AeroSpace/issues/143
    //                                                        https://github.com/nikitabobko/AeroSpace/issues/335
    if let size { window.set(Ax.sizeAttr, size) }
    try job.checkCancellation()
    if let topLeft { window.set(Ax.topLeftCornerAttr, topLeft) } else { return }
    try job.checkCancellation()
    if let size { window.set(Ax.sizeAttr, size) }
}

// Some undocumented magic
// References: https://github.com/koekeishiya/yabai/commit/3fe4c77b001e1a4f613c26f01ea68c0f09327f3a
//             https://github.com/rxhanson/Rectangle/pull/285
private func disableAnimations<T>(app: AXUIElement, _ job: RunLoopJob, _ body: () throws -> T) throws -> T {
    let wasEnabled = app.getIndividual(Ax.enhancedUserInterfaceAttr).valueOrNil == true
    if wasEnabled {
        app.set(Ax.enhancedUserInterfaceAttr, false)
    }
    defer {
        if wasEnabled {
            app.set(Ax.enhancedUserInterfaceAttr, true)
        }
    }
    try job.checkCancellation()
    return try body()
}
