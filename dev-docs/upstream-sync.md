# Following upstream AeroSpace

This guide tells you how to check upstream AeroSpace for changes, which rule the
fork uses to take them, and what the fork does differently from upstream. The
facts below were checked on 2026-12-17 against the tag `v0.22.2-Beta`
(`fe2dc612`). Check them again before you act on them.

## Where the fork stands

- The fork merged the release tag `v0.22.2-Beta` on 2026-12-17 (branch
  `merge/upstream-v0.22.2`). The merge base for the next merge is `fe2dc612`.
  `git diff v0.22.2-Beta..HEAD` shows the whole fork.
- The earlier fork point was upstream commit `74a1bf17` (21 commits after
  `v0.21.3-Beta`).
- Upstream publishes only pre-releases (`-Beta` tags). It has no stable channel.
- On 2026-12-17, `upstream/main` (`1bca9751`) was 2 refactoring commits after
  `v0.22.2-Beta`.
- The `upstream` remote has a disabled push URL (`disabled://upstream`), so a
  push to it fails.

## How to check for upstream movement

```sh
git fetch upstream --tags
gh release list -R nikitabobko/AeroSpace     # new releases and pre-releases
git log --oneline v0.22.2-Beta..upstream/main    # commits since the last merge
git merge-tree --write-tree --name-only --no-messages HEAD <new-tag>
```

The last command does a trial merge in memory. It changes no files and no
branch. Its output after the first line lists the files that conflict.

## Rule for taking upstream changes

1. Track upstream **releases**. Merge a release tag, not unreleased `main`.
2. Between releases, **cherry-pick isolated fixes** from `upstream/main` when the
   fork needs them. A fix is isolated when it applies without the rest of the
   in-progress work around it. Record each pick in the table below.
3. Do **not merge unreleased `upstream/main`**.

## Upstream commits the fork carries

None. The six commits that the fork cherry-picked on 2026-11-12 (`80092f30`,
`bc6be84a`, `0921fb81`, `be3e58df`, `0d498deb`, `7a3f2e34`) are part of
`v0.22.2-Beta`. The merge kept upstream's version of each, except the
`getWindowLevel` rules below. To list later picks:

```sh
git log --grep='cherry picked from commit' --format='%h %s' v0.22.2-Beta..HEAD
```

## Differences from upstream to keep

Keep each of these at the next merge, also where upstream changed the same
code. Each item names the reason and the check that guards it.

### Upstream native tabs stay off

Upstream v0.22 has its own native tab support. It runs only when the config
sets `experimental-native-tabs = true`. AquaSpace keeps its own detector and
never runs upstream's feature. See [Upstream native tabs](#upstream-native-tabs).

- [nativeTabSeam.swift](../Sources/AppBundle/tree/nativeTabSeam.swift) holds
  `aquaSpaceUpstreamNativeTabs = false`. `initAppBundle` copies this value, not
  the config value, into upstream's `_experimentalNativeTabs`.
- `parseConfig` accepts `experimental-native-tabs`, because the config file is
  shared with stock AeroSpace. When the value is `true`, AquaSpace shows a config
  warning and ignores it. Upstream's own warning ("Restart AeroSpace to change
  it") does not apply to AquaSpace and is replaced.
- Tests: `UpstreamNativeTabsOptionTest` (Swift unit tests), and
  `upstreamOpaqueIdMappingStaysOff` and `upstreamSwapHeuristicDoesNotRun` in the
  `window-discovery` offline suite. These fail if the flag turns on.

### `getWindowLevel` waits for a fresh WindowServer read

[windowLevelCache.swift](../Sources/AppBundle/windowLevelCache.swift) differs
from upstream `be3e58df` and `0d498deb` in two rules. Upstream v0.22 renamed the
function to `getWindowLevel(forNativeId:)`; the fork uses that name.

- A cache miss that joined a WindowServer read already in flight waits for
  that read. If the window is still missing, it waits for, or starts, one read
  that began after its request. Upstream returns the result of the joined read.
  That read took its window list before the request, so it can miss a window
  that was created since. Such a miss can make an ordinary new browser window
  look like a popup.
- A failed WindowServer read keeps the known levels. Upstream replaces them
  with an empty list.

The `hidden-handoff` offline suite tests both rules.

### Build with the Command Line Tools and the macOS 26.5 SDK

Upstream v0.22 needs Xcode to build on macOS 27. The fork must build with the
Command Line Tools only. Two facts force two small changes:

- The macOS 27 SDK declares SwiftUI's `@State` as a macro. Only Xcode has the
  SwiftUI macro plugin, so the fork builds with the macOS 26.5 SDK.
- swift-collections 1.6.0 `BasicContainers` (`UniqueDictionary`, used by
  upstream's `AwaitableOneTimeBroadcastLatch`) needs the standard library of a
  macOS 27 SDK. Its `Hashable & ~Copyable` does not compile with the 26.5 SDK.
  So does upstream's `StrictContinuation` (typed throws of
  `withUnsafeThrowingContinuation`).

The changes:

- [AwaitableOneTimeBroadcastLatch.swift](../Sources/AppBundle/util/AwaitableOneTimeBroadcastLatch.swift)
  keeps upstream's logic but stores `CheckedContinuation` values in a standard
  `Dictionary`.
- `Package.swift` does not link `BasicContainers` into `AppBundle`. The package
  dependency and its trait stay as upstream has them, so `Package.resolved` is
  upstream's.
- `Sources/AppBundle/util/UniqueDictionaryEx.swift` and
  `Sources/Common/util/StrictContinuation.swift` are deleted. Nothing else used
  them.

When the Command Line Tools can expand SwiftUI macros, or the fork uses Xcode,
take upstream's versions of these files back.

### No `defer` that awaits inside a closure

`runOnWindowDetected` (in [MacWindow.swift](../Sources/AppBundle/tree/MacWindow.swift))
runs the `--for-next-detected-window` layout a second time after the callbacks.
Upstream does this in a `defer` block. The fork wraps the code in closures for
its discovery guards. Swift 6.4.4 runs a `defer` that contains `await` inside a
closure off the main actor, also when the closure is `@MainActor`. The fork runs
the same code in the same order after the callbacks, without `defer`. The
upstream `LayoutCommandTest` cases for `--for-next-detected-window` caught this.

### AquaSpace never resets the Accessibility grant

Upstream runs `tccutil reset Accessibility <bundle ID>` when the permission is
missing and the user asks for the prompt. AquaSpace does not change an existing
privacy grant (see [accessibility.swift](../Sources/AppBundle/util/accessibility.swift)).
The rest of upstream's macOS 27.3 permission change (`fe2dc612`) is taken: the
check with `kAXTrustedCheckOptionTargetBundleIdentifier`, the 27.3 prompt and
the polling.

### A connection that is cancelled during setup ends its wait

Upstream's `NWConnection.initConnection` ignores the `.cancelled` state. Then a
caller that cancels the connection after a timeout waits forever. The fork
reports `ECANCELED` instead
([NWConnectionEx.swift](../Sources/Common/util/NWConnectionEx.swift)). The
handoff code depends on this for its 2-second socket timeout.

### Code that the fork removed on purpose

- `toggleReleaseServerIfDebug` (`Sources/AppBundle/server.swift` and
  `initAppBundle.swift` on upstream). It lets a debug build disable and later
  re-enable a running release manager. The fork removed it because it breaks the
  one-controller rule. `script/tests/test_aquaspace_lifecycle_source_guards.py`
  fails if it comes back in `initAppBundle.swift`, `server.swift` or
  `util/appBundleUtil.swift`.
- The Homebrew release and install jobs, the macOS build matrix, the nightly
  schedule and the issue/PR bots in `.github/`. The fork's only workflow runs by
  hand.
- `.github/workflows/queue.yml` (upstream `587fc26a`). A push to a `q/**` branch
  would build and then push to `main`. The fork must never let a workflow push
  to its `main`.
- `.github/workflows/actions.lock` (upstream `e6c532aa`). It pins the actions of
  upstream's workflows, which the fork does not have.

## Window IDs across managers

Upstream v0.22 has two window IDs:

- `OpaqueWindowId` is the model ID. `%{window-id}` prints it, and `--window-id`
  accepts it. When upstream's native tabs are on, it is a counter that is new in
  each run, and it follows the selected tab of a group. When they are off, it is
  the macOS window ID (CGWindowID).
- `%{window-id-native}` prints the macOS window ID.

AquaSpace keeps upstream's native tabs off, so its `%{window-id}` is the macOS
window ID, as before the merge. Stock AeroSpace 0.22 and later reads the same
config file, so it can run with its native tabs on. Then its `%{window-id}` is
opaque. Therefore:

- A session (`WindowManagerSession`, schema 2) names each window by its macOS
  window ID. This was always the case; schema 2 is unchanged. AquaSpace writes
  `window.nativeWindowId`, never the model ID, and maps each row to its model
  window when it restores.
- When AquaSpace takes over from stock AeroSpace, it reads stock's version from
  the socket answer (`StockWindowIdQuery`). From 0.22.0, it reads
  `%{window-id-native}`. Before 0.22.0, that variable does not exist and
  `%{window-id}` is the macOS window ID. An unreadable version stops the
  takeover.
- When AquaSpace hands off to stock AeroSpace, it lists stock's windows as
  `macOS ID -> stock's %{window-id}` and sends stock's own IDs in the
  restoration commands.
- The updater reads `handoff-session` from the running AquaSpace, which uses
  macOS window IDs. Its fallback for AquaSpace releases without a session schema
  reads `%{window-id}`. Those releases predate opaque IDs.
- The live harnesses pass `%{window-id}` values only back to the same running
  AquaSpace, so any ID works for them.

Tests: `WindowManagerSessionTest` (ID mapping, version check, row parsing), and
`startupRestorationMapsMacosWindowIdsToModelIds` and
`exportNamesWindowsByTheirMacosWindowId` in the `window-discovery` suite.

## Upstream native tabs

Upstream released its native tab support in v0.22.0 behind the config option
`experimental-native-tabs` (default `false`; commits `791100d0`, `53ea2fb1`,
`b48e5533`). With the option on, upstream:

- maps opaque window IDs to macOS window IDs (`MacApp.windowIdMapping`);
- marks windows of background tabs and inactive macOS Spaces `.invisible`
  (`WindowLifeStatus`, `Sources/AppBundle/tree/tombstones.swift`);
- subscribes to `kAXMainWindowChangedNotification`;
- runs `nonidempotentNativeTabSwapHeuristic` (`MacApp.swift`). If exactly one
  window stopped being `alive` and exactly one became `alive` since the previous
  refresh, and their AX fingerprints (subrole and title-bar buttons, `3f561870`)
  are equal, it maps the old opaque ID to the new macOS window ID.

With the option off, the opaque ID is the macOS window ID, every window is
`.alive`, and the heuristic returns at once. The tombstone types and the
`inhabited` tree helpers are core code and run in both cases.

What upstream's design does not have, as of `v0.22.2-Beta`:

- no tab-group model; nothing reads the AX tab bar (`AXTabGroup`);
- no handling of merges or detaches;
- no protection against other one-out, one-in changes with equal fingerprints,
  for example a macOS Space switch that hides one window of an app and shows
  another.

Upstream lists known bugs of the feature in issues 2428, 2429 and 2430.

The fork's detector is described in [native-tabs.md](native-tabs.md). It uses
AX tab-bar identity and requires unique evidence for every transition. It works
with native window IDs on each app's AX thread. `MacApp.applyNativeTabUpdate`
maps them to model IDs with `opaqueWindowId(of:)`.

### Switching to upstream's design later

[nativeTabSeam.swift](../Sources/AppBundle/tree/nativeTabSeam.swift) lists the
places where the fork's detector touches shared code. To use upstream's design
instead:

1. Remove those hook points, the detector files (`nativeTabs.swift`,
   `nativeTabTopology.swift`, `NativeTabReplacement.swift`,
   `nativeTabSlotTransfer.swift`) and their tests.
2. Set `_experimentalNativeTabs` from the config again, and remove the
   ignored-option warning.
3. Check the session code: with the mapping on, a model ID is no longer the
   macOS window ID. The session code already maps through `nativeWindowId` and
   `Window.get(byNativeId:pid:)`.
4. Run every offline suite, then the live harnesses with authorization.

## Notes from the v0.22.2 merge

The trial merge listed 23 conflicting files. How the merge resolved them:

| File | Resolution |
| --- | --- |
| `.github/workflows/build.yml` | The fork's file. |
| `README.md`, `dev-docs/development.md` | The fork's files, updated for the merge. |
| `build-release.sh` | The fork's file (it runs the Python builder). |
| `build-debug.sh` | Upstream's, without `rm -rf .debug` (it holds `.debug/aquaspace`). |
| `script/setup.sh` | Upstream's. The fork's `require-xctest` is gone: no test uses XCTest. |
| `Sources/Common/util/NWConnectionEx.swift` | Upstream's `AsyncStream` version with the fork's cancel handling. |
| `Sources/AppBundle/ui/MenuBar.swift`, `ui/SecureInputView.swift` | Upstream's, with AquaSpace's name in the Secure Input text. |
| `command/impl/BalanceSizesCommand.swift` and its test | Upstream's (a superset of the carried pick `80092f30`). |
| `command/impl/CloseAllWindowsButCurrentCommand.swift` | The fork's version, with upstream's `allInhabitedLeafWindowsRecursive`. |
| `command/impl/DebugWindowsCommand.swift` | Upstream's, with the fork's CLI name in the message. |
| `command/impl/FocusCommand.swift` | Upstream's structure (all reads first, target from the last layout, `_run`, inhabited helpers) with the fork's discovery and user-intent guards. |
| `normalizeLayoutReason.swift` | Upstream's. |
| `windowLevelCache.swift` | The fork's rules with upstream's name; see above. |
| `util/accessibility.swift` | Upstream's 27.3 permission model and AX result types; the fork's read-only guard; no `tccutil` reset. |
| `initAppBundle.swift` | Both: upstream's 1-second AX timeout, then the fork's `prepareForStartup`. Upstream's native tabs off. |
| `layout/refresh.swift` | Upstream's refresh with timeouts and life status; the fork applies native tab updates before the garbage collection. |
| `tree/MacApp.swift` | Upstream's file with the fork's detector state, `applyNativeTabUpdate`, restoration proof and write gate. |
| `tree/MacWindow.swift` | Upstream's file with the fork's slot transfer, discovery initialization and `nativeWindowId`. |
| `tree/Window.swift`, `tree/TreeNode.swift` | Both sides. |

Fork files that did not conflict also changed: the detector moved to
upstream's AX API (`getIndividual`, `containingNativeWindowId`, `Point`), the
handoff code moved to macOS window IDs, and the offline runners and their
replay stubs follow the new API.

Upstream behavior changes that changed fork tests:

- The floating-as-tiling focus preparation reads every floating window first and
  takes the tiling target's position from its last layout (`75b4af97`,
  `8b7447e5`). The `window-discovery` tests that suspended in a read of the
  target now suspend in the window's own read.
- `TilingContainer.changeOrientation` with normalization flips every ancestor.
  The test of a user's orientation change now starts from a normalized tree.

## Other upstream changes that matter

| Commit | Change | Status in the fork |
| --- | --- | --- |
| `a84d5aef` | Config rejects an empty table for a nested option. Marked "BREAKING CHANGE". | The owner's `~/.aerospace.toml` was checked on 2026-12-17: no empty nested table. |
| `78346bcd` | The version and Git hash move into a Mach-O section (`__TEXT,__aero_build`). | `script/build-aquaspace.py` writes `build-info.txt` and links it into both binaries. |
| `8b3f8f52` | Build environment variables renamed from `AEROSPACE_*` to `SWIFTPM_*`. | The builder and the offline runners set `SWIFTPM_MACOS_MIN_DEPLOYMENT_TARGET` from `versions.sh`. Without it, `Package.swift` targets the macOS version of the build machine. |
| `cd5b6f50` | Tests move from XCTest to Swift Testing. | `swift test` now runs the whole test target with the Command Line Tools. |
| `c707ad80` | Building on macOS 14 is no longer supported. | No action on macOS 26 or 27. |
| `587fc26a` | `.github/workflows/queue.yml` pushes to `main`. | Deleted. |
| `110d92ce` | AX calls time out after 1 second (was 6). | The native tab detector counts a failed or timed-out read as "no window", as before. |
