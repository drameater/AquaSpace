@testable import AppBundle
import Common
import Testing

/// AquaSpace keeps native tab groups with its own detector (tree/nativeTabSeam.swift).
/// The config file is shared with stock AeroSpace, so upstream's option stays valid,
/// but it must never turn upstream's native-tab code on.
@MainActor
@Suite(.serializedGlobally)
struct UpstreamNativeTabsOptionTest {
    @Test func enabledOptionIsAcceptedWithAWarningAndDoesNotEnableUpstreamNativeTabs() {
        let result = parseConfig(
            """
            config-version = 2
            experimental-native-tabs = true
            """,
        )
        #expect(result.errors.isEmpty)
        #expect(result.allowReloadConfig)
        #expect(result.config.experimentalNativeTabs)
        #expect(result.warnings.map { $0.description(.warning) } ==
            ["[WARNING] experimental-native-tabs: \(aquaSpaceIgnoredNativeTabsOptionWarning)"])
        // initAppBundle copies this value, not the config value, into upstream's flag.
        #expect(!aquaSpaceUpstreamNativeTabs)
        #expect(!experimentalNativeTabs)
    }

    @Test func disabledOrMissingOptionGivesNoWarning() {
        for toml in ["config-version = 2\nexperimental-native-tabs = false", "config-version = 2"] {
            let result = parseConfig(toml)
            #expect(result.errors.isEmpty)
            #expect(result.warnings.isEmpty)
            #expect(!result.config.experimentalNativeTabs)
        }
    }
}
