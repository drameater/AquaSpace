import AppKit
import Common
import Foundation

@MainActor public func initAppBundle() {
    Task.startUnstructured {
        initTerminationHandler()
        unsafe _isCli = false
        unsafe _isUnitTest = false
        initServerArgs()
        await waitForAccessibilityPermission_nonCancellable()
        // The default is 6 seconds. Change it to 1 second
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1)
        await WindowManagerHandoff.prepareForStartup()
        if isDebug {
            interceptTermination(SIGINT)
            interceptTermination(SIGKILL)
        }

        await bootstrapConfig_nonCancellable()
        _ = await reloadConfig_nonCancellable()
        // AquaSpace keeps native tab groups with its own detector. Upstream's
        // experimental native tabs stay off, whatever the config says.
        unsafe _experimentalNativeTabs = aquaSpaceUpstreamNativeTabs

        startUnixSocketServer()
        GlobalObserver.initObserver()
        Workspace.garbageCollectUnusedWorkspaces() // init workspaces
        for monitor in Monitor.all {
            _ = monitor.getWorkspacesContainerOrCreate().children.filterIsInstance(of: Workspace.self)
                .min()?
                .focusWorkspace()
        }
        await runHeavyCompleteRefreshSession(
            .startup,
            // It's important for the first initialization to be non cancellable
            // to make sure that isStartup propagates to all places
            assumeCancellable: false,
            layoutWorkspaces: false,
        )
        await WindowManagerHandoff.runFinalStartupSession {
            try await runLightSession(.startup, .forceRun) {
                smartLayoutAtStartup()
                _ = await config.afterStartupCommand.run(.defaultEnv, .emptyStdin)
                await WindowManagerHandoff.restoreStartupSession()
                await WindowManagerHandoff.finishStartup()
            }
        }
    }
}

@MainActor private func bootstrapConfig_nonCancellable() async {
    let result = await reloadConfig_nonCancellable(forceConfigUrl: defaultConfigUrl)
    let msg = """
        Can't load default config. Your installation is probably corrupted.
        Please don't modify \(defaultConfigUrl.description.singleQuoted)

        \(result.stdout)
        """
    check(result.isOk, msg)
}

@MainActor
private func smartLayoutAtStartup() {
    let workspace = globalFocus.workspace
    let root = workspace.rootTilingContainer
    switch root.children.count <= 3 {
        case true: root.layout = .tiles
        case false: root.layout = .accordion
    }
}

var isStartup: Bool { refreshSessionEvent?.isStartup == true }

struct ServerArgs: Sendable {
    var configLocation: String? = nil
    var isReadOnly: Bool = false
    var restoreSessionPath: String? = nil
}

private let serverHelp = """
    USAGE: \(CommandLine.arguments.first ?? "AquaSpace.app/Contents/MacOS/AquaSpace") [<options>]

    OPTIONS:
      -h, --help              Print help
      -v, --version           Print AquaSpace.app version
      --config-path <path>    Config path. It will take priority over ~/.aerospace.toml
                              and ${XDG_CONFIG_HOME}/aerospace/aerospace.toml
      --read-only             Disable window management.
                              Useful if you want to use only debug-windows or other query commands.
      --restore-session <path> Restore saved workspace metadata after a controlled restart.
    """

nonisolated(unsafe) private var _serverArgs = ServerArgs()
var serverArgs: ServerArgs { unsafe _serverArgs }
private func initServerArgs() {
    let args = CommandLine.arguments.slice(1...) ?? []
    if args.contains(where: { $0 == "-h" || $0 == "--help" }) {
        exit(EXIT_CODE_ZERO, out: serverHelp)
    }
    var index = 0
    while index < args.count {
        let current = args[index]
        index += 1
        switch current {
            case "--version", "-v":
                exit(EXIT_CODE_ZERO, out: "\(aeroSpaceAppVersion) \(gitHash)")
            case "--config-path":
                switch args.getOrNil(atIndex: index) {
                    case let arg?: unsafe _serverArgs.configLocation = arg
                    case nil: exit(EXIT_CODE_TWO, err: "Missing <path> in --config-path flag")
                }
                index += 1
            case "--read-only": // todo rename to '--disabled' and unite with disabled feature
                unsafe _serverArgs.isReadOnly = true
            case "--restore-session":
                guard let path = args.getOrNil(atIndex: index) else { exit(EXIT_CODE_TWO, err: "Missing session path") }
                unsafe _serverArgs.restoreSessionPath = path
                index += 1
            case "-NSDocumentRevisionsDebugMode" where isDebug:
                // Skip Xcode CLI args.
                // Usually it's '-NSDocumentRevisionsDebugMode NO'/'-NSDocumentRevisionsDebugMode YES'
                while args.getOrNil(atIndex: index)?.starts(with: "-") == false { index += 1 }
            default:
                exit(EXIT_CODE_TWO, err: "Unrecognized flag \(args.first.orDie().singleQuoted)")
        }
    }
    if let path = serverArgs.configLocation, !FileManager.default.fileExists(atPath: path) {
        exit(EXIT_CODE_TWO, err: "\(path) doesn't exist")
    }
}
