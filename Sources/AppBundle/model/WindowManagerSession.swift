import Foundation

/// Only session metadata crosses between managers; terminal/window contents are never read.
/// A session names each window by its macOS window ID (CGWindowID), never by a manager's
/// `%{window-id}`. Upstream AeroSpace 0.22 and later can print an opaque `%{window-id}`
/// that is new in each run. Each receiver maps the macOS window ID to its own command ID.
struct WindowManagerSession: Codable, Equatable, Sendable {
    static func windowQuery(_ ids: StockWindowIdQuery) -> [String] {
        ["list-windows", "--all", "--format", "\(ids.nativeIdFormat)\t%{workspace}\t%{window-layout}\t%{window-is-fullscreen}"]
    }
    static let workspaceQuery = ["list-workspaces", "--all", "--format", "%{workspace}\t%{workspace-root-container-layout}"]
    let windows: [[String]]
    let workspaces: [[String]]
    let workspace: String
    let focusedWindow: String
    var owners: [String: WindowRestorationOwner]? = nil

    init(windows: String, workspaces: String, workspace: String, focusedWindow: String) {
        self.windows = windows.split(separator: "\n").map { $0.components(separatedBy: "\t") }.filter { $0.count == 4 && UInt32($0[0]) != nil }
        self.workspaces = workspaces.split(separator: "\n").map { $0.components(separatedBy: "\t") }.filter { $0.count == 2 }
        self.workspace = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        self.focusedWindow = focusedWindow.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Carry authenticated unresolved intent through subsequent updates. Existing
    /// rows may be replaced only when their captured process identity agrees.
    func retainingPending(_ pending: [UInt32: PendingWindowAssignment]) -> WindowManagerSession {
        var rows = windows
        var identities = owners ?? [:]
        var workspaceRows = workspaces
        for (id, assignment) in pending.sorted(by: { $0.key < $1.key }) {
            let key = String(id)
            let matches = rows.indices.filter { rows[$0].first == key }
            guard assignment.owner.isValid, matches.count <= 1,
                  matches.isEmpty || identities[key] == assignment.owner else { continue }
            let row = [key, assignment.workspace, assignment.floating ? "floating" : "h_tiles", String(assignment.fullscreen)]
            if let index = matches.first { rows[index] = row } else { rows.append(row) }
            identities[key] = assignment.owner
            if let layout = assignment.rootLayout, !workspaceRows.contains(where: { $0.first == assignment.workspace }) {
                workspaceRows.append([assignment.workspace, layout])
            }
        }
        var result = WindowManagerSession(windows: rows.map { $0.joined(separator: "\t") }.joined(separator: "\n"),
            workspaces: workspaceRows.map { $0.joined(separator: "\t") }.joined(separator: "\n"),
            workspace: workspace, focusedWindow: focusedWindow)
        result.owners = identities
        return result
    }

    /// `windowIds` maps the macOS window ID of each available window to the ID that the
    /// receiving manager's `--window-id` accepts. Rows of other windows are skipped.
    func restorationCommands(windowIds: [String: String]) -> [[String]] {
        let surviving = windows.compactMap { row -> [String]? in
            guard row.count == 4, let id = windowIds[row[0]] else { return nil }
            return [id] + row.dropFirst()
        }
        var commands = surviving.map { ["move-node-to-workspace", "--window-id", $0[0], $0[1]] }
        commands += workspaces.filter { $0.count == 2 }.map { ["layout", "--workspace", $0[0], "--root", $0[1]] }
        commands += surviving.filter { $0[2] == "floating" }.map { ["layout", "--window-id", $0[0], "floating"] }
        commands += surviving.filter { $0[3] == "true" }.map { ["fullscreen", "on", "--window-id", $0[0]] }
        if !workspace.isEmpty { commands.append(["workspace", workspace]) }
        if let focused = windowIds[focusedWindow] { commands.append(["focus", "--window-id", focused]) }
        return commands
    }
}

/// How to read macOS window IDs from a running stock AeroSpace.
enum StockWindowIdQuery: Equatable, Sendable {
    /// AeroSpace 0.22.0 and later. `%{window-id}` is opaque when the config turns on
    /// `experimental-native-tabs`; `%{window-id-native}` is always the macOS window ID.
    case nativeVariable
    /// Earlier releases. `%{window-id}` is the macOS window ID and
    /// `%{window-id-native}` is an unknown variable.
    case windowIdIsNative

    /// `versionAndHash` is a server answer's `serverVersionAndHash`, for example
    /// "0.22.1-Beta 0123abcd". Returns nil if the version cannot be read.
    init?(serverVersionAndHash versionAndHash: String) {
        guard let version = versionAndHash.split(separator: " ").first?.split(separator: "-").first else { return nil }
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 3, let major = parts[0], let minor = parts[1], parts[2] != nil else { return nil }
        self = (major, minor) >= (0, 22) ? .nativeVariable : .windowIdIsNative
    }

    /// The format variable that prints the macOS window ID.
    var nativeIdFormat: String {
        switch self {
            case .nativeVariable: "%{window-id-native}"
            case .windowIdIsNative: "%{window-id}"
        }
    }

    /// Parses `list-windows` rows of `"\(nativeIdFormat)\t%{window-id}"` into
    /// macOS window ID -> the ID that the same manager's `--window-id` accepts.
    /// A row without a valid macOS window ID, or a duplicate, is dropped.
    static func commandIds(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        var duplicates: Set<String> = []
        for row in output.split(separator: "\n").map({ $0.components(separatedBy: "\t") }) {
            guard row.count == 2, let native = UInt32(row[0]), native > 0, String(native) == row[0], !row[1].isEmpty else { continue }
            if result.updateValue(row[1], forKey: row[0]) != nil { duplicates.insert(row[0]) }
        }
        for id in duplicates { result.removeValue(forKey: id) }
        return result
    }
}
