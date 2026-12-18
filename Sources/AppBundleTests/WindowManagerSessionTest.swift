@testable import AppBundle
import Testing

struct WindowManagerSessionTest {
    @Test func windowControlIsFrozenUntilOriginalHasStopped() {
        var ownership = WindowManagerOwnership.preparing
        let refused = ownership.claim(originalIsRunning: true)
        #expect(!refused)
        #expect(ownership == .preparing)
        let acquired = ownership.claim(originalIsRunning: false)
        #expect(acquired)
        #expect(ownership == .controlling)
    }

    @Test func yieldingCannotReacquireWindowControl() {
        var ownership = WindowManagerOwnership.preparing
        let acquired = ownership.claim(originalIsRunning: false)
        #expect(acquired)
        ownership.yield()
        let reacquired = ownership.claim(originalIsRunning: false)
        #expect(!reacquired)
        #expect(ownership == .yielding)
    }

    @Test func handoffPreservesWorkspaceNamesFloatingFullscreenAndFocus() {
        let session = WindowManagerSession(
            windows: "12\twork's space\tfloating\tfalse\n23\t5\th_tiles\ttrue\n99\told\th_tiles\tfalse",
            workspaces: "work's space\tv_tiles\n5\th_accordion",
            workspace: "5\n", focusedWindow: "23\n",
        )
        let commands = session.restorationCommands(windowIds: ["12": "12", "23": "23"])
        #expect(commands.contains(["move-node-to-workspace", "--window-id", "12", "work's space"]))
        #expect(commands.contains(["layout", "--window-id", "12", "floating"]))
        #expect(commands.contains(["fullscreen", "on", "--window-id", "23"]))
        #expect(commands.contains(["layout", "--workspace", "5", "--root", "h_accordion"]))
        #expect(!commands.contains { $0.contains("99") })
        #expect(commands.suffix(2) == [["workspace", "5"], ["focus", "--window-id", "23"]])
    }

    @Test func handoffIgnoresClosedFocusAndMalformedWindowRows() {
        let session = WindowManagerSession(windows: "bad\trow\ninvalid\t1\tfloating\tfalse", workspaces: "", workspace: "", focusedWindow: "9")
        #expect(session.restorationCommands(windowIds: [:]).isEmpty)
    }

    /// Session rows hold macOS window IDs. A receiver with opaque window IDs (stock
    /// AeroSpace 0.22 with experimental native tabs) gets its own IDs in every command.
    @Test func handoffMapsMacosWindowIdsToTheReceiversWindowIds() {
        let session = WindowManagerSession(
            windows: "12\tone\tfloating\tfalse\n23\ttwo\th_tiles\ttrue\n99\told\th_tiles\tfalse",
            workspaces: "", workspace: "two", focusedWindow: "23",
        )
        let commands = session.restorationCommands(windowIds: ["12": "7", "23": "8"])
        #expect(commands == [
            ["move-node-to-workspace", "--window-id", "7", "one"],
            ["move-node-to-workspace", "--window-id", "8", "two"],
            ["layout", "--window-id", "7", "floating"],
            ["fullscreen", "on", "--window-id", "8"],
            ["workspace", "two"],
            ["focus", "--window-id", "8"],
        ])
    }

    @Test func stockVersionDecidesHowToReadMacosWindowIds() {
        #expect(StockWindowIdQuery(serverVersionAndHash: "0.22.1-Beta 0123abcd") == .nativeVariable)
        #expect(StockWindowIdQuery(serverVersionAndHash: "0.22.0-Beta 0123abcd") == .nativeVariable)
        #expect(StockWindowIdQuery(serverVersionAndHash: "1.0.0 0123abcd") == .nativeVariable)
        #expect(StockWindowIdQuery(serverVersionAndHash: "0.21.3-Beta 0123abcd") == .windowIdIsNative)
        #expect(StockWindowIdQuery(serverVersionAndHash: "0.9.10-Beta 0123abcd") == .windowIdIsNative)
        #expect(StockWindowIdQuery(serverVersionAndHash: "0.22-Beta 0123abcd") == nil)
        #expect(StockWindowIdQuery(serverVersionAndHash: "SNAPSHOT") == nil)
        #expect(StockWindowIdQuery(serverVersionAndHash: "") == nil)
        #expect(StockWindowIdQuery.nativeVariable.nativeIdFormat == "%{window-id-native}")
        #expect(StockWindowIdQuery.windowIdIsNative.nativeIdFormat == "%{window-id}")
        #expect(WindowManagerSession.windowQuery(.nativeVariable)[3].hasPrefix("%{window-id-native}\t"))
        #expect(WindowManagerSession.windowQuery(.windowIdIsNative)[3].hasPrefix("%{window-id}\t"))
    }

    @Test func stockCommandIdsDropRowsWithoutAUniqueMacosWindowId() {
        let output = "12\t7\nNULL-WINDOW-ID\t9\n0\t10\n013\t11\n23\t8\n23\t12\n31\t\nbad"
        #expect(StockWindowIdQuery.commandIds(output) == ["12": "7"])
    }
}
