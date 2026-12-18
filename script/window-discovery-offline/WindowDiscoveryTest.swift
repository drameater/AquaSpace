@testable import WindowDiscoveryReplay
import Testing
import Foundation

@Suite(.serialized) struct OfflineWindowDiscoveryTests {}

extension OfflineWindowDiscoveryTests {
@Suite(.serialized) @MainActor struct WindowDiscoveryTest {
    @Test func stockWarmCacheAndAquaColdStartReproduceExactlySevenMissingIDs() async throws {
        var stockIds: Set<UInt32> = [], aquaIds: Set<UInt32> = []
        for fixture in capturedFixtures {
            let roots = fixture.roots(), stock = ReplayStockApp(), aqua = ReplayAquaApp()
            stock.seed(fixture.retained.map { roots[$0]! })
            let live = fixture.exposed.map { (windowId: $0, ax: roots[$0]!) }
            stock.axApp.threadGuarded.set(Ax.windowsAttr, live)
            aqua.axApp.threadGuarded.set(Ax.windowsAttr, live)
            stockIds.formUnion(try await stock.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil))
            let update = try await aqua.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil, windowServerIds: Set(roots.keys))
            aquaIds.formUnion(update.aliveWindowIds)
            #expect(update.nativeTabUpdate.replacements.isEmpty)
            #expect(update.nativeTabUpdate.absorptions.isEmpty)
            #expect(update.nativeTabUpdate.inheritances.isEmpty)
        }
        #expect(stockIds.subtracting(aquaIds) == [30583, 29724, 30197, 29754, 29598, 30290, 30682])
        #expect(aquaIds == [30881])
    }

    // Under the lock screen the refresh takes no WindowServer snapshot, and the
    // tab state machine does not run, so it must not read one either.
    @Test func lockScreenRefreshReadsNoWindowServerInventory() async throws {
        let fixture = capturedFixtures[0]
        let roots = fixture.roots(), aqua = ReplayAquaApp()
        aqua.axApp.threadGuarded.set(Ax.windowsAttr, fixture.exposed.map { (windowId: $0, ax: roots[$0]!) })
        let reads = ReplayDesktop.ReadCounter()
        try await ReplayDesktop.$reads.withValue(reads) {
            _ = try await aqua.refreshAndGetAliveWindowIds(frontmostAppBundleId: lockScreenAppBundleId, windowServerIds: nil)
        }
        #expect(reads.count == 0)
        #expect(aqua.nativeTabs.threadGuarded.observations.isEmpty)
        // The same refresh outside the lock screen does read and observe.
        try await ReplayDesktop.$reads.withValue(reads) {
            _ = try await aqua.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil, windowServerIds: nil)
        }
        #expect(reads.count == 1)
        #expect(!aqua.nativeTabs.threadGuarded.observations.isEmpty)
    }

    @Test(arguments: capturedFixtures)
    func bothImplementationsRetainTheSameWarmReferences(fixture: DiscoveryFixture) async throws {
        let roots = fixture.roots(), stock = ReplayStockApp(), aqua = ReplayAquaApp()
        let warm = fixture.retained.map { roots[$0]! }
        stock.seed(warm); aqua.seed(warm)
        let live = fixture.exposed.map { (windowId: $0, ax: roots[$0]!) }
        stock.axApp.threadGuarded.set(Ax.windowsAttr, live)
        aqua.axApp.threadGuarded.set(Ax.windowsAttr, live)
        let stockIds = try await stock.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil)
        let aquaUpdate = try await aqua.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil, windowServerIds: Set(roots.keys))
        #expect(Set(stockIds) == Set(aquaUpdate.aliveWindowIds))
        #expect(Set(stockIds) == Set(fixture.retained + fixture.exposed))
    }

    @Test func reversingWhichManagerHasWarmReferencesReversesTheDifference() async throws {
        let fixture = capturedFixtures[0], roots = fixture.roots()
        let stock = ReplayStockApp(), aqua = ReplayAquaApp()
        aqua.seed(fixture.retained.map { roots[$0]! })
        let live = fixture.exposed.map { (windowId: $0, ax: roots[$0]!) }
        stock.axApp.threadGuarded.set(Ax.windowsAttr, live)
        aqua.axApp.threadGuarded.set(Ax.windowsAttr, live)
        let stockIds = try await stock.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil)
        let aquaUpdate = try await aqua.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil, windowServerIds: Set(roots.keys))
        #expect(Set(aquaUpdate.aliveWindowIds).subtracting(stockIds) == Set(fixture.retained))
    }

    @Test func windowServerIDsAloneDoNotDiscoverAnAccessibilityWindow() async throws {
        let stock = ReplayStockApp(), aqua = ReplayAquaApp()
        stock.axApp.threadGuarded.set(Ax.windowsAttr, [WindowIdAndAxUiElement]())
        aqua.axApp.threadGuarded.set(Ax.windowsAttr, [WindowIdAndAxUiElement]())
        #expect(try await stock.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil).isEmpty)
        let update = try await aqua.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil, windowServerIds: [30197, 29754])
        #expect(update.aliveWindowIds.isEmpty)
        #expect(update.nativeTabUpdate.replacements.isEmpty)
        #expect(update.nativeTabUpdate.absorptions.isEmpty)
    }

    @Test func reExposingTheSameRootsLetsBothColdManagersDiscoverThem() async throws {
        for fixture in capturedFixtures {
            let roots = fixture.roots(), stock = ReplayStockApp(), aqua = ReplayAquaApp()
            let live = roots.map { (windowId: $0.key, ax: $0.value) }
            stock.axApp.threadGuarded.set(Ax.windowsAttr, live)
            aqua.axApp.threadGuarded.set(Ax.windowsAttr, live)
            #expect(Set(try await stock.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil)) == Set(roots.keys))
            let update = try await aqua.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil, windowServerIds: Set(roots.keys))
            #expect(Set(update.aliveWindowIds) == Set(roots.keys))
        }
    }

    @Test func confirmedInvalidReferencesAreCollectedByBothManagers() async throws {
        let root = AXUIElement(owner: 30197), stock = ReplayStockApp(), aqua = ReplayAquaApp()
        stock.seed([root]); aqua.seed([root]); root.owner = nil
        stock.axApp.threadGuarded.set(Ax.windowsAttr, [WindowIdAndAxUiElement]())
        aqua.axApp.threadGuarded.set(Ax.windowsAttr, [WindowIdAndAxUiElement]())
        #expect(try await stock.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil).isEmpty)
        let update = try await aqua.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil, windowServerIds: [30197])
        #expect(update.aliveWindowIds.isEmpty)
    }

    @Test func absentAXWindowsAttributeHasTheSameColdDiscoveryLimit() async throws {
        let stock = ReplayStockApp(), aqua = ReplayAquaApp()
        #expect(try await stock.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil).isEmpty)
        let update = try await aqua.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil, windowServerIds: [29598])
        #expect(update.aliveWindowIds.isEmpty)
    }
    // Upstream v0.22 maps opaque window IDs to macOS window IDs only when its experimental
    // native tabs are on. AquaSpace keeps them off: the production refresh reports every
    // window under the opaque ID that equals its macOS window ID.
    @Test func upstreamOpaqueIdMappingStaysOff() async throws {
        let fixture = capturedFixtures[0]
        let roots = fixture.roots(), aqua = ReplayAquaApp()
        aqua.axApp.threadGuarded.set(Ax.windowsAttr, fixture.exposed.map { (windowId: $0, ax: roots[$0]!) })
        let update = try await aqua.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil, windowServerIds: Set(roots.keys))
        let windows = try #require(update.windows.valueOrNilIfTimeout)
        #expect(Set(windows.keys.map(\.rawId)) == Set(fixture.exposed.map(UInt64.init)))
        #expect(windows.values.allSatisfy { $0 == .alive })
        for id in fixture.exposed {
            #expect(aqua.opaqueWindowId(of: id) == OpaqueWindowId(UInt64(id)))
            #expect(aqua.nativeWindowId(of: OpaqueWindowId(UInt64(id))) == id)
        }
    }

    // Upstream's swap heuristic maps a window that left AXWindows to one that joined it in
    // the same refresh. It must not run: a one-out, one-in change keeps both macOS IDs, and
    // only AquaSpace's detector may report a tab switch (here it has no tab bar to match).
    @Test func upstreamSwapHeuristicDoesNotRun() async throws {
        let aqua = ReplayAquaApp()
        let first = AXUIElement(owner: 501), second = AXUIElement(owner: 502)
        for root in [first, second] {
            root.set(Ax.roleAttr, kAXWindowRole); root.set(Ax.subroleAttr, kAXStandardWindowSubrole)
            root.set(Ax.childrenAttr, [AXUIElement]())
        }
        aqua.axApp.threadGuarded.set(Ax.windowsAttr, [(windowId: UInt32(501), ax: first)])
        _ = try await aqua.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil, windowServerIds: [501, 502])
        aqua.axApp.threadGuarded.set(Ax.windowsAttr, [(windowId: UInt32(502), ax: second)])
        let update = try await aqua.refreshAndGetAliveWindowIds(frontmostAppBundleId: nil, windowServerIds: [501, 502])
        #expect(Set(update.aliveWindowIds) == [501, 502])
        #expect(aqua.opaqueWindowId(of: 502) == OpaqueWindowId(502))
        #expect(aqua.nativeWindowId(of: OpaqueWindowId(501)) == 501)
        #expect(update.nativeTabUpdate.replacements.isEmpty)
    }

    // A session row names a window by its macOS window ID. Startup restoration sends the
    // model's ID to the local commands, so it works also when the two IDs differ.
    @Test func startupRestorationMapsMacosWindowIdsToModelIds() async {
        ReplayHandoff.commands = []
        ReplayHandoff.onCommand = nil
        let window = MacWindow(42, app: ReplayAquaApp()); window.nativeIdForTest = 777
        MacWindow.allWindowsMap = [42: window]
        ReplayHandoff.startupSession = WindowManagerSession(windows: "777\tsaved\tfloating\ttrue\n42\tother\th_tiles\tfalse",
            workspaces: "", workspace: "saved", focusedWindow: "777")
        await ReplayHandoff.restoreStartupSession()
        #expect(ReplayHandoff.commands == [
            ["move-node-to-workspace", "--window-id", "42", "saved"],
            ["layout", "--window-id", "42", "floating"],
            ["fullscreen", "on", "--window-id", "42"],
            ["workspace", "saved"],
            ["focus", "--window-id", "42"],
        ])
    }

    @Test func handoffRetainsIdentityBackedUndiscoveredAssignments() async {
        let missing: [UInt32] = [30583, 29724, 30197, 29754, 29598, 30290, 30682]
        let lines = missing.map { "\($0)\t1\th_tiles\tfalse" }.joined(separator: "\n")
        ReplayHandoff.commands = []
        ReplayHandoff.startupSession = WindowManagerSession(windows: lines,
            workspaces: "1\th_tiles", workspace: "1", focusedWindow: "")
        let owner = WindowRestorationOwner(pid: 9, uid: 501, startedSeconds: 100, startedMicroseconds: 1,
            executable: "/fixture/app", uniqueId: 7, execVersion: 1, imageUUID: Array(repeating: 1, count: 16))
        ReplayHandoff.startupSession?.owners = Dictionary(uniqueKeysWithValues: missing.map { (String($0), owner) })
        MacWindow.allWindowsMap = [30881: MacWindow(30881, app: ReplayAquaApp())]
        await ReplayHandoff.restoreStartupSession()
        #expect(ReplayHandoff.startupSession == nil)
        #expect(Set(ReplayHandoff.pendingRestoration.assignments.keys) == Set(missing))
        #expect(!ReplayHandoff.commands.contains { $0.first == "move-node-to-workspace" })
        let issued = ReplayHandoff.commands
        for id in missing { MacWindow.allWindowsMap[OpaqueWindowId(UInt64(id))] = MacWindow(OpaqueWindowId(UInt64(id)), app: ReplayAquaApp()) }
        await ReplayHandoff.restoreStartupSession()
        #expect(ReplayHandoff.commands == issued)
    }
    @Test func discoveryDuringStartupCommandsIsNotMistakenForCompletedRestoration() async {
        let owner = WindowRestorationOwner(pid: 9, uid: 501, startedSeconds: 100, startedMicroseconds: 1,
            executable: "/fixture/app", uniqueId: 7, execVersion: 1, imageUUID: Array(repeating: 1, count: 16))
        var session = WindowManagerSession(windows: "42\tsaved\tfloating\tfalse", workspaces: "saved\th_tiles", workspace: "current", focusedWindow: "")
        session.owners = ["42": owner]
        ReplayHandoff.startupSession = session
        ReplayHandoff.commands = []
        MacWindow.allWindowsMap = [:]
        ReplayHandoff.onCommand = { _ in MacWindow.allWindowsMap[42] = MacWindow(42, app: ReplayAquaApp()) }
        defer { ReplayHandoff.onCommand = nil }
        await ReplayHandoff.restoreStartupSession()
        #expect(ReplayHandoff.pendingRestoration.assignments[42]?.workspace == "saved")
        #expect(!ReplayHandoff.commands.contains { $0.first == "move-node-to-workspace" })
    }
    @Test func startupCommandFailureRetainsIdentityBackedAssignmentButLegacyCannotDefer() async {
        let owner = WindowRestorationOwner(pid: 9, uid: 501, startedSeconds: 100, startedMicroseconds: 1,
            executable: "/fixture/app", uniqueId: 7, execVersion: 1, imageUUID: Array(repeating: 1, count: 16))
        var session = WindowManagerSession(windows: "42\tsaved\tfloating\tfalse", workspaces: "", workspace: "", focusedWindow: "")
        session.owners = ["42": owner]
        ReplayHandoff.startupSession = session
        MacWindow.allWindowsMap = [42: MacWindow(42, app: ReplayAquaApp())]
        ReplayHandoff.onCommand = { _ in throw CancellationError() }
        defer { ReplayHandoff.onCommand = nil }
        await ReplayHandoff.restoreStartupSession()
        #expect(ReplayHandoff.pendingRestoration.assignments[42] != nil)
        session.owners = nil; ReplayHandoff.startupSession = session
        await ReplayHandoff.restoreStartupSession()
        #expect(ReplayHandoff.pendingRestoration.assignments.isEmpty)
    }

}
}
