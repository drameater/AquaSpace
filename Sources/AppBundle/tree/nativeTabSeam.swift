// The seam between AquaSpace's native tab support and upstream AeroSpace's.
//
// Upstream AeroSpace v0.22 has its own native tab support. It runs only when the
// config sets `experimental-native-tabs = true`. Then upstream maps an opaque window
// ID to the macOS window ID of the selected tab, marks inactive tabs `.invisible`,
// subscribes to kAXMainWindowChangedNotification and runs
// `nonidempotentNativeTabSwapHeuristic` (MacApp.swift).
//
// AquaSpace keeps its own detector (nativeTabs.swift, nativeTabTopology.swift,
// NativeTabReplacement.swift, nativeTabSlotTransfer.swift) and keeps upstream's
// feature off: initAppBundle copies `aquaSpaceUpstreamNativeTabs` into upstream's
// `_experimentalNativeTabs`, and the config value is ignored with a warning
// (parseConfig.swift). With the flag off, an OpaqueWindowId is the macOS window ID,
// every window is `.alive`, and the swap heuristic returns at once.
//
// AquaSpace's detector touches shared code only at these points:
// - MacApp: `nativeTabs` state, `reconcile` in `refreshAndGetAliveWindowIds` and
//   `getFocusedWindow`, `applyNativeTabUpdate`, `invalidateNativeTabObservations`.
// - MacWindow.getOrRegister: `replacingNativeTabWindowId`, `nativeTabWorkspace`,
//   and `absorbNativeTabWindow`.
// - refresh.swift: `applyNativeTabUpdate` before the garbage collection of windows.
// - focus.swift: `replaceNativeTabFocusId`.
// - GlobalObserver: `invalidateNativeTabObservations` on a macOS Space change.
//
// To switch to upstream's design, remove these hook points and the detector files,
// then set `aquaSpaceUpstreamNativeTabs` to the config value. See dev-docs/native-tabs.md.

/// False: upstream's experimental native tabs never run in AquaSpace.
let aquaSpaceUpstreamNativeTabs = false

/// The warning for a config that turns on upstream's native tabs. The config file is
/// shared with stock AeroSpace, so the option is accepted and ignored, not rejected.
let aquaSpaceIgnoredNativeTabsOptionWarning =
    "AquaSpace ignores this option. AquaSpace keeps native tab groups with its own detector. " +
    "Stock AeroSpace still reads the option from the same config file."
