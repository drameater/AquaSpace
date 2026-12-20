# AquaSpace

AquaSpace is a fork of [AeroSpace](https://github.com/nikitabobko/AeroSpace), the
i3-like tiling window manager for macOS. It adds support for native macOS tab
groups. It installs next to stock AeroSpace, and the two pass their window state
to each other. It is based on AeroSpace v0.22.2-Beta.

## Differences from AeroSpace

**Native tab groups.** AppKit gives each tab in a titlebar tab group (Finder,
Ghostty and other apps) its own window, and AeroSpace tiles each tab as a
separate window. AquaSpace gives the whole group one slot. When you select
another tab, the slot keeps its workspace, its place in the tree, its size and
its floating or fullscreen state. The slot takes the window ID of the selected
tab. Merges and detaches are handled. AquaSpace finds a group by the
Accessibility identity of its titlebar tab bar. Tabs that an app draws in its
content, such as browser tabs, are not affected. AquaSpace ignores AeroSpace's
`experimental-native-tabs` option and shows a config warning.
[Design and limits](dev-docs/native-tabs.md).

**Notification Center.** AquaSpace never manages Notification Center windows.
AeroSpace treats a notification banner, including the macOS 27.3 "Display In
Use" banner, as a floating dialog. When the banner closes, focus can jump to
the most recent floating window on the workspace.

**One controller.** A lock and a process scan make sure that only one manager
controls windows. At startup, AquaSpace takes the session from a running stock
AeroSpace: workspace assignments, root layouts, floating and fullscreen state,
and focus. If stock AeroSpace starts later, AquaSpace gives the session back and
quits. A window that is not visible yet gets its saved assignment when it
appears. Nested containers and their sizes are not transferred.

**Accessibility grant.** Builds are signed with a persistent local identity, so
the grant stays valid across updates. AquaSpace never resets the grant.
AeroSpace runs `tccutil reset Accessibility` when it asks for the permission.

**Failures.** If AquaSpace refuses to start or loses control, it writes
`~/Library/Logs/AquaSpace/last-failure.txt` and exits. It never starts another
manager.

**Updates.** The updater replaces the running app in one recorded transaction.
An interrupted update stops with a record that `--resume`, `--confirm` or
`--recover` can finish. There are no release builds and no Homebrew cask.

**Identity.** `AquaSpace.app`, bundle ID `local.aquaspace`, CLI `aquaspace-cli`,
with its own command socket.

## Compatibility

AquaSpace reads the same config as AeroSpace: `~/.aerospace.toml` or
`$XDG_CONFIG_HOME/aerospace/aerospace.toml`. Commands, key bindings and the
`AEROSPACE_*` callback variables are the same. The AeroSpace
[guide](https://nikitabobko.github.io/AeroSpace/guide) and
[command reference](https://nikitabobko.github.io/AeroSpace/commands) apply.

The CLI is `/Applications/AquaSpace.app/Contents/MacOS/aquaspace-cli`. It is not
on your `PATH`. In AquaSpace's config callbacks, `aerospace` runs
`aquaspace-cli` through a bundled alias. Everywhere else, `aerospace` controls
stock AeroSpace.

## Build and install

You need macOS 13 or later, Python 3, Git and a Swift toolchain. The Command
Line Tools are enough. Quit stock AeroSpace before the first installation.

```sh
git clone https://github.com/drameater/AquaSpace.git
cd AquaSpace
python3 script/aquaspace_signing.py --setup   # once: create the signing identity
./install-from-sources.sh                     # build, install to /Applications, start
```

With the Command Line Tools on macOS 27, add
`--sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk` to
`install-from-sources.sh`. The macOS 27 SDK declares SwiftUI's `@State` as a
macro, and only Xcode has the plugin for it.

On the first start, allow AquaSpace in System Settings > Privacy & Security >
Accessibility (System & App Protection Override on macOS 27.3). If the installer
stops waiting first (exit status 3), allow AquaSpace and run the `--confirm`
command that the installer prints. To update, pull and run
`install-from-sources.sh` again.

To switch to stock AeroSpace, start it. AquaSpace gives it the session and
quits. To switch back, open AquaSpace.

## Documentation

- [dev-docs/aquaspace.md](dev-docs/aquaspace.md): how the fork works. Build,
  install, update, recovery and tests.
- [dev-docs/native-tabs.md](dev-docs/native-tabs.md): tab group design and
  limits.
- [dev-docs/upstream-sync.md](dev-docs/upstream-sync.md): how upstream releases
  are merged, and the differences that the fork keeps.
- [dev-docs/history](dev-docs/history/README.md): dated test and diagnosis
  records.

## Tests

```sh
python3 script/test-offline.py --sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
```

This runs the Python suite and the offline Swift suites. It starts no window
manager. GitHub Actions runs only the Python suite, on Linux, when started by
hand.

## License

[MIT](LICENSE.txt). AeroSpace is by [@nikitabobko](https://github.com/nikitabobko)
and its contributors. The app icon is AeroSpace's. Third-party notices are in
[legal](legal/README.md).
