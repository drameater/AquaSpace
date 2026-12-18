"""Offline builder checks: fake git, swift, macOS tools and signer; no compile, keychain or app."""
import contextlib
from datetime import datetime, timezone
import fcntl
import importlib.util
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPT))
spec = importlib.util.spec_from_file_location('build_aquaspace', SCRIPT / 'build-aquaspace.py')
build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build)
import aquaspace_signing as signing
import aquaspace_update as update

REVISION = '79e53f21' + '0' * 32
COMMIT_TIME = int(datetime(2026, 10, 26, 23, 3, 44, tzinfo=timezone.utc).timestamp())
REQUIREMENT = 'identifier "local.aquaspace" and certificate leaf = H"1234"'
EXPECTED_LAYOUT = {
    'Contents', 'Contents/Info.plist', 'Contents/PkgInfo',
    'Contents/MacOS', 'Contents/MacOS/AquaSpace', 'Contents/MacOS/aquaspace-cli',
    'Contents/Helpers', 'Contents/Helpers/aerospace',
    'Contents/Resources', 'Contents/Resources/AppIcon.icns', 'Contents/Resources/default-config.toml',
    'Contents/_CodeSignature', 'Contents/_CodeSignature/CodeResources',
}


def png(width, height):
    """A PNG header with these dimensions: enough for every size check."""
    header = struct.pack('>IIBBBBB', width, height, 8, 6, 0, 0, 0)
    chunk = lambda kind, data: struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header) + chunk(b'IEND', b'')


def png_size(path):
    data = Path(path).read_bytes()
    return struct.unpack('>II', data[16:24]) if data[:8] == b'\x89PNG\r\n\x1a\n' else None


ICONSET_MEMBERS = {f'icon_{p}x{p}{suffix}.png': p * scale
                   for p in (16, 32, 128, 256, 512) for scale, suffix in ((1, ''), (2, '@2x'))}


def layout(app):
    return {str(p.relative_to(app)) for p in app.rglob('*')}


class FakeTools:
    """Answers git, swift, sips, iconutil, lipo and codesign like a clean checkout on arm64."""

    def __init__(self, root, tag='v0.21.3-Beta', distance='71', dirty=False, arch='arm64'):
        self.root, self.tag, self.distance, self.dirty, self.arch = root, tag, distance, dirty, arch
        self.calls = []
        self.bin = root / 'fake-bin'
        self.compile_env = None
        self.stale_binaries = None
        self.sips_skips, self.sips_wrong_size, self.drop_from_icns = set(), set(), set()

    def sips(self, pixels, source, out):
        # Like sips: a missing or unreadable input is skipped with a warning and exit status 0.
        if not source.is_file() or png_size(source) is None or out.name in self.sips_skips:
            return ''
        size = pixels // 2 if out.name in self.sips_wrong_size else pixels
        out.write_bytes(png(size, size))
        return ''

    def __call__(self, args, env=None, capture=True):
        args = [str(a) for a in args]
        self.calls.append(args)
        tool = Path(args[0]).name
        if tool == 'git':
            return self.git(args[3:])
        if tool == 'swift':
            if '--show-bin-path' in args:
                return str(self.bin) + '\n'
            self.compile(args, env)
            return ''
        if tool == 'sips':
            return self.sips(int(args[2]), Path(args[4]), Path(args[6]))
        if tool == 'iconutil':
            if args[2] == 'icns':
                # Like iconutil, pack whatever the iconset holds, complete or not.
                members = {p.name: p.read_bytes().hex() for p in Path(args[3]).iterdir() if p.name not in self.drop_from_icns}
                Path(args[5]).write_text(json.dumps(members))
            else:
                out = Path(args[5]); out.mkdir()
                for name, data in json.loads(Path(args[3]).read_text()).items():
                    (out / name).write_bytes(bytes.fromhex(data))
            return ''
        if tool == 'lipo':
            return self.arch + '\n'
        if tool == 'codesign':
            return ''
        raise AssertionError('Unexpected command: ' + ' '.join(args))

    def git(self, args):
        if args == ['rev-parse', 'HEAD']:
            return REVISION
        if args[:2] == ['status', '--porcelain']:
            return ' M Sources/Common/x.swift\n' if self.dirty else ''
        if args[0] == 'describe':
            if self.tag is None:
                raise build.BuildError('git describe failed with exit code 128: fatal: No names found')
            return self.tag
        if args == ['rev-list', '--count', f'refs/tags/{self.tag}..HEAD']:
            return self.distance
        if args == ['show', '-s', '--format=%ct', 'HEAD']:
            return str(COMMIT_TIME)
        raise AssertionError(f'Unexpected git call: {args}')

    def compile(self, args, env):
        # A stand-in binary embeds the build-info file, as `ld -sectcreate __TEXT __aero_build` does.
        self.compile_env = env
        text = Path(args[args.index('__aero_build') + 2]).read_bytes()
        self.bin.mkdir(parents=True, exist_ok=True)
        self.stale_binaries = [name for name in ('AeroSpaceApp', 'aerospace') if (self.bin / name).exists()]
        for name in ('AeroSpaceApp', 'aerospace'):
            (self.bin / name).write_bytes(b'\xcf\xfa\xed\xfe' + text)
            (self.bin / name).chmod(0o755)


def fake_sign(app, identity, keychain=None):
    signature = Path(app) / 'Contents/_CodeSignature'
    signature.mkdir()
    (signature / 'CodeResources').write_text('sealed')
    return REQUIREMENT


class Checkout:
    """A minimal repository root with the inputs the builder reads."""

    def __init__(self, path):
        self.path = path
        real = SCRIPT.parent
        for name in ('Package.swift', 'Package.resolved', 'versions.sh', 'script/aquaspace-Info.plist',
                     'docs/config-examples/default-config.toml'):
            (path / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(real / name, path / name)
        icon = path / 'resources/Assets.xcassets/AppIcon.appiconset/icon.png'
        icon.parent.mkdir(parents=True)
        icon.write_bytes(png(1024, 1024))
        common = path / 'Sources/Common'
        common.mkdir(parents=True)
        (common / 'buildInfo.swift').write_text('public let aeroSpaceAppVersion = "0.0.0-SNAPSHOT"\n')
        (common / 'appMetadata.swift').write_text('public let stableAeroSpaceAppId = "local.aquaspace"\n')


class BuilderTest(unittest.TestCase):
    fake_installer_process = True

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='aquaspace-build-offline-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        Checkout(self.root)
        self.tools = FakeTools(self.root)
        self.output = self.root / '.debug/aquaspace/release'
        self.app = self.output / 'AquaSpace.app'
        for target, value in (('run', self.tools), ('sign_app', fake_sign),
                              ('local_identity', lambda: ('FINGERPRINT', Path('/fake/keychain')))):
            patcher = patch.object(build, target, side_effect=value) if target != 'run' else patch.object(build, 'run', value)
            patcher.start()
            self.addCleanup(patcher.stop)
        # Record the installer command instead of starting the installer.
        self.installer_calls = []
        patchers = [patch.object(build.platform, 'machine', return_value='arm64'),
                    patch.object(build.shutil, 'which', side_effect=lambda tool: '/fake/' + tool)]
        if self.fake_installer_process:
            patchers.append(patch.object(build, 'run_installer',
                                         side_effect=lambda command: self.installer_calls.append(command) or 0))
        for patcher in patchers:
            patcher.start()
            self.addCleanup(patcher.stop)

    def main(self, *args):
        with contextlib.redirect_stdout(io.StringIO()):
            build.main(['--output', str(self.output), '--scratch-path', str(self.root / 'scratch'), *args], root=self.root)

    def info(self):
        return plistlib.loads((self.app / 'Contents/Info.plist').read_bytes())


class VersionTests(BuilderTest):
    def test_clean_tree_version_is_the_same_at_every_build_of_a_commit(self):
        first = build.derive_version(self.root, now=lambda: COMMIT_TIME + 10)
        second = build.derive_version(self.root, now=lambda: COMMIT_TIME + 99999)
        self.assertEqual(first.short, '0.21.3-aquaspace.71.g79e53f21')
        self.assertEqual((first.short, first.bundle), (second.short, second.bundle))
        self.assertEqual(first.bundle, '20261026230344')
        self.assertFalse(first.dirty)

    def test_dirty_tree_is_marked_and_numbered_after_the_commit(self):
        self.tools.dirty = True
        clean_bundle = '20261026230344'
        version = build.derive_version(self.root, now=lambda: COMMIT_TIME + 3600)
        self.assertEqual(version.short, '0.21.3-aquaspace.71.g79e53f21.dirty')
        self.assertTrue(version.dirty)
        self.assertGreater(int(version.bundle), int(clean_bundle))

    def test_newer_commit_gets_a_higher_bundle_version(self):
        old = build.derive_version(self.root)
        with patch.object(self.tools, 'git', side_effect=lambda args: str(COMMIT_TIME + 60)
                          if args[0] == 'show' else FakeTools.git(self.tools, args)):
            new = build.derive_version(self.root)
        self.assertGreater(int(new.bundle), int(old.bundle))
        self.assertRegex(new.bundle, r'^\d{14}$')

    def test_release_tag_suffix_is_dropped_from_the_base_version(self):
        for tag, base in (('v0.22.0-Beta', '0.22.0'), ('v1.2.3', '1.2.3')):
            with self.subTest(tag=tag):
                self.tools.tag = tag
                self.assertEqual(build.derive_version(self.root).short, base + '-aquaspace.71.g79e53f21')

    def test_checkout_without_tags_uses_the_fallback_base_version(self):
        self.tools.tag = None
        self.assertEqual(build.derive_version(self.root).short,
                         build.FALLBACK_BASE_VERSION + '-aquaspace.g79e53f21')

    def test_override_replaces_only_the_short_version(self):
        version = build.derive_version(self.root, override='local-test')
        self.assertEqual((version.short, version.bundle), ('local-test', '20261026230344'))


class BundleTests(BuilderTest):
    def test_build_stages_a_complete_signed_bundle_without_any_other_app(self):
        self.main()
        self.assertEqual(layout(self.app), EXPECTED_LAYOUT)
        info = self.info()
        self.assertEqual(info['CFBundleIdentifier'], 'local.aquaspace')
        self.assertEqual(info['CFBundleExecutable'], 'AquaSpace')
        self.assertEqual(info['CFBundleIconFile'], 'AppIcon')
        self.assertEqual(info['CFBundleShortVersionString'], '0.21.3-aquaspace.71.g79e53f21')
        self.assertEqual(info['CFBundleVersion'], '20261026230344')
        self.assertIs(info['LSUIElement'], True)
        self.assertEqual(info['LSMinimumSystemVersion'], '13.0')  # Package.swift: .macOS(.v13)
        self.assertNotIn('CFBundleIconName', info)  # No Assets.car is shipped.
        self.assertEqual(os.readlink(self.app / 'Contents/Helpers/aerospace'), '../MacOS/aquaspace-cli')
        self.assertEqual((self.app / 'Contents/PkgInfo').read_text(), 'APPL????')
        self.assertEqual((self.app / 'Contents/Resources/default-config.toml').read_bytes(),
                         (self.root / 'docs/config-examples/default-config.toml').read_bytes())
        self.assertFalse(any('/Applications' in ' '.join(c) for c in self.tools.calls))
        manifest = (self.output / 'build.json').read_text()
        self.assertIn('"designated_requirement": "identifier \\"local.aquaspace\\"', manifest)
        self.assertEqual(list(self.output.glob('.staging-*')), [])

    def test_icon_contains_every_finder_size_from_the_repository_image(self):
        self.main()
        rendered = {(c[2], Path(c[6]).name) for c in self.tools.calls if Path(c[0]).name == 'sips'}
        self.assertEqual(rendered, {
            ('16', 'icon_16x16.png'), ('32', 'icon_16x16@2x.png'), ('32', 'icon_32x32.png'),
            ('64', 'icon_32x32@2x.png'), ('128', 'icon_128x128.png'), ('256', 'icon_128x128@2x.png'),
            ('256', 'icon_256x256.png'), ('512', 'icon_256x256@2x.png'), ('512', 'icon_512x512.png'),
            ('1024', 'icon_512x512@2x.png')})
        sources = {c[4] for c in self.tools.calls if Path(c[0]).name == 'sips'}
        self.assertEqual(sources, {str(self.root / 'resources/Assets.xcassets/AppIcon.appiconset/icon.png')})

    def test_binaries_embed_the_derived_version_and_revision(self):
        self.main()
        for name in ('AquaSpace', 'aquaspace-cli'):
            data = (self.app / 'Contents/MacOS' / name).read_bytes()
            self.assertIn(b'0.21.3-aquaspace.71.g79e53f21', data)
            self.assertIn(REVISION.encode(), data)

    def test_linker_embeds_the_build_info_and_the_deployment_target_comes_from_versions_sh(self):
        self.main()
        builds = [c for c in self.tools.calls if Path(c[0]).name == 'swift' and '--show-bin-path' not in c]
        self.assertEqual(len(builds), 1)
        flags = builds[0]
        start = flags.index('-sectcreate') - 1
        self.assertEqual(flags[start:start + 7], ['-Xlinker', '-sectcreate', '-Xlinker', '__TEXT', '-Xlinker', '__aero_build', '-Xlinker'])
        version, git_hash, short_hash = Path(flags[start + 7]).read_text().splitlines()
        self.assertEqual(version, '0.21.3-aquaspace.71.g79e53f21')
        digest = git_hash.removeprefix(REVISION + '-aquaspace-')
        self.assertRegex(digest, r'^[0-9a-f]{12}$')
        self.assertEqual(short_hash, REVISION[:8] + '-aqua-' + digest[:6])
        # versions.sh of this repository says 13: the same minimum as upstream's release build.
        self.assertEqual(self.tools.compile_env['SWIFTPM_MACOS_MIN_DEPLOYMENT_TARGET'], '13')

    def test_old_binaries_are_removed_so_a_new_version_always_reaches_the_linker(self):
        self.tools.bin.mkdir(parents=True)
        for name in ('AeroSpaceApp', 'aerospace'):
            (self.tools.bin / name).write_bytes(b'old version')
        self.main()
        self.assertEqual(self.tools.stale_binaries, [])

    def test_missing_deployment_target_stops_before_the_compile(self):
        (self.root / 'versions.sh').write_text('SWIFT_TOOLCHAIN_VERSION=6.4.3\n')
        with patch('sys.stderr') as stderr, self.assertRaises(SystemExit):
            self.main()
        written = ''.join(call.args[0] for call in stderr.write.call_args_list)
        self.assertIn('versions.sh has no MACOS_MIN_DEPLOYMENT_TARGET', written)
        self.assertFalse(any(Path(c[0]).name == 'swift' for c in self.tools.calls))

    def test_package_sandbox_is_on_unless_disabled(self):
        self.main()
        swift = [c for c in self.tools.calls if Path(c[0]).name == 'swift']
        self.assertTrue(swift)
        self.assertFalse(any('--disable-sandbox' in c for c in swift))
        self.tools.calls.clear()
        self.main('--disable-sandbox')
        swift = [c for c in self.tools.calls if Path(c[0]).name == 'swift']
        self.assertTrue(swift and all('--disable-sandbox' in c for c in swift))


class FailureTests(BuilderTest):
    def stage_previous_build(self):
        (self.app / 'Contents').mkdir(parents=True)
        (self.app / 'Contents/marker').write_text('previous')
        (self.output / 'build.json').write_text('previous manifest')

    def assert_previous_build_kept(self):
        self.assertEqual((self.app / 'Contents/marker').read_text(), 'previous')
        self.assertEqual((self.output / 'build.json').read_text(), 'previous manifest')
        self.assertEqual(list(self.output.glob('.staging-*')), [])

    def assert_stops(self, message, *args):
        with patch('sys.stderr') as stderr, self.assertRaises(SystemExit) as stopped:
            self.main(*args)
        self.assertEqual(stopped.exception.code, 1)
        written = ''.join(c.args[0] for c in stderr.write.call_args_list)
        self.assertRegex(written, message)

    def test_missing_tool_stops_before_signing_identity_or_compile(self):
        self.stage_previous_build()
        build.shutil.which.side_effect = lambda tool: None if tool.endswith('iconutil') else '/fake/' + tool
        self.assert_stops('Missing required tools: /usr/bin/iconutil')
        build.local_identity.assert_not_called()
        self.assertEqual(self.tools.calls, [])
        self.assert_previous_build_kept()

    def test_unconfigured_signing_stops_before_compile(self):
        self.stage_previous_build()
        build.local_identity.side_effect = build.SigningError('Persistent AquaSpace signing is not configured.')
        self.assert_stops('signing is not configured')
        self.assertFalse(any(Path(c[0]).name == 'swift' for c in self.tools.calls))
        self.assert_previous_build_kept()

    def test_failed_compile_keeps_the_previous_build(self):
        self.stage_previous_build()
        def failing_compile(args, env):
            raise build.BuildError('swift build failed with exit code 1')
        self.tools.compile = failing_compile
        self.assert_stops('swift build failed')
        self.assert_previous_build_kept()

    def test_wrong_architecture_fails_validation_and_keeps_the_previous_build(self):
        self.stage_previous_build()
        self.tools.arch = 'x86_64'
        self.assert_stops(r"AquaSpace has architectures \['x86_64'\]; expected \['arm64'\]")
        build.sign_app.assert_not_called()
        self.assert_previous_build_kept()

    def test_binary_without_the_revision_fails_validation(self):
        self.stage_previous_build()
        original = self.tools.compile
        def stale_compile(args, env):
            original(args, env)
            (self.tools.bin / 'aerospace').write_bytes(b'stale binary')
            (self.tools.bin / 'aerospace').chmod(0o755)
        self.tools.compile = stale_compile
        self.assert_stops(r'aquaspace-cli does not contain the version')
        self.assert_previous_build_kept()

    def test_unstable_signature_is_rejected_after_signing(self):
        self.stage_previous_build()
        def ad_hoc_like(app, identity, keychain=None):
            fake_sign(app, identity, keychain)
            return 'identifier "local.aquaspace" and cdhash H"abcd"'
        build.sign_app.side_effect = ad_hoc_like
        self.assert_stops('Unexpected designated requirement')
        self.assert_previous_build_kept()

    def test_failed_strict_verification_is_reported(self):
        self.stage_previous_build()
        original = self.tools.__call__
        def tools(args, env=None, capture=True):
            if Path(str(args[0])).name == 'codesign':
                raise build.BuildError('/usr/bin/codesign --verify failed with exit code 1: invalid signature')
            return original(args, env, capture)
        with patch.object(build, 'run', tools):
            self.assert_stops('invalid signature')
        self.assert_previous_build_kept()

    def test_extra_file_from_signing_fails_layout_validation(self):
        def noisy_sign(app, identity, keychain=None):
            (Path(app) / 'Contents/Resources/stray').write_text('x')
            return fake_sign(app, identity, keychain)
        build.sign_app.side_effect = noisy_sign
        self.assert_stops(r"Unexpected: \['Contents/Resources/stray'\]")
        self.assertFalse(self.app.exists())

    def test_wrong_helper_link_fails_validation(self):
        app = self.root / 'manual.app'
        version = build.derive_version(self.root)
        info = self.root / 'build-info.txt'
        build.write_build_info(info, version.short, version.revision, 'digest123456')
        self.tools.compile(['-Xlinker', '__aero_build', '-Xlinker', str(info)], {})
        build.assemble_bundle(app, self.tools.bin, self.root, version, self.root)
        link = app / 'Contents/Helpers/aerospace'
        link.unlink()
        link.symlink_to('/usr/local/bin/aerospace')
        with self.assertRaisesRegex(build.BuildError, 'must be a symlink to ../MacOS/aquaspace-cli'):
            build.validate_bundle(app, version.short, 'SNAPSHOT', 'arm64', signed=False)


class InstallerOptionTests(BuilderTest):
    def installer_command(self, *options):
        return [sys.executable, str(self.root / 'script/install-aquaspace.py'), '--source', str(self.app), '--restart',
                *options]

    def test_install_and_restart_runs_the_installer_once(self):
        self.main('--install-and-restart')
        self.assertEqual(self.installer_calls, [self.installer_command()])

    def test_installer_options_are_forwarded(self):
        self.main('--install-and-restart', '--ready-timeout', '120', '--allow-identity-change')
        self.assertEqual(self.installer_calls, [self.installer_command(
            '--allow-identity-change', '--ready-timeout', '120')])

    def test_build_without_install_and_restart_starts_no_installer(self):
        self.main()
        self.assertEqual(self.installer_calls, [])

    def test_invalid_installer_options_stop_before_signing_or_compile(self):
        for options in (['--allow-identity-change'], ['--ready-timeout', '60'],
                        ['--install-and-restart', '--ready-timeout', '0'],
                        ['--install-and-restart', '--ready-timeout', '-5'],
                        ['--install-and-restart', '--ready-timeout', '3601'],
                        ['--install-and-restart', '--ready-timeout', 'soon']):
            with self.subTest(options=options):
                with patch('sys.stderr', io.StringIO()), self.assertRaises(SystemExit) as stopped:
                    self.main(*options)
                self.assertEqual(stopped.exception.code, 2)
                build.local_identity.assert_not_called()
                self.assertEqual(self.tools.calls, [])
                self.assertEqual(self.installer_calls, [])

    def test_builder_and_installer_reject_the_same_ready_timeouts(self):
        for value in ('0', '-5', '3601', 'soon'):
            with self.subTest(value=value), patch('sys.stderr', io.StringIO()):
                with self.assertRaises(SystemExit) as stopped:
                    update.main(['--restart', '--ready-timeout', value])  # Stops while parsing.
                self.assertEqual(stopped.exception.code, 2)
        for value in ('0.5', '3600'):
            self.assertEqual(build.ready_timeout(value), value)

    def test_failed_build_starts_no_installer(self):
        def failing_compile(args, env):
            raise build.BuildError('swift build failed with exit code 1')
        self.tools.compile = failing_compile
        with patch('sys.stderr', io.StringIO()), self.assertRaises(SystemExit) as stopped:
            self.main('--install-and-restart', '--allow-identity-change')
        self.assertEqual(stopped.exception.code, 1)
        self.assertEqual(self.installer_calls, [])


class FakeCodesign:
    """Answers codesign like a certificate signature whose leaf is the signing identity."""

    def __call__(self, args, **kwargs):
        args = [str(a) for a in args]
        if args[0] != signing.CODESIGN:
            raise AssertionError('Unexpected command: ' + ' '.join(args))
        output = ''
        if args[1] == '--force':
            target = Path(args[-1])
            if target.name.endswith('.app'):
                (target / 'Contents/_CodeSignature').mkdir()
                (target / 'Contents/_CodeSignature/CodeResources').write_text(args[args.index('--sign') + 1])
        elif args[1] == '-d':
            leaf = (Path(args[-1]) / 'Contents/_CodeSignature/CodeResources').read_text()
            output = f'Executable={args[-1]}\ndesignated => identifier "local.aquaspace" and certificate leaf = H"{leaf}"\n'
        elif args[1] != '--verify':
            raise AssertionError('Unexpected codesign call: ' + ' '.join(args))
        if not kwargs.get('text'):
            output = output.encode()
        return subprocess.CompletedProcess(args, 0, output, '' if kwargs.get('text') else b'')


class ManifestSystem:
    """No running manager; the bundle checks are the updater's real ones."""
    CODESIGN = update.NativeSystem.CODESIGN
    run = staticmethod(update.NativeSystem.run)
    verify_bundle = update.NativeSystem.verify_bundle
    requirement = update.NativeSystem.requirement
    time = update.NativeSystem.time

    def managers(self):
        return []


class ManifestCompatibilityTests(BuilderTest):
    """The updater accepts the manifest that the builder writes, and only that one."""

    def setUp(self):
        super().setUp()
        build.sign_app.side_effect = signing.sign_app  # The real signing step, with codesign faked.
        codesign = patch('subprocess.run', FakeCodesign())
        codesign.start()
        self.addCleanup(codesign.stop)

    def install(self, name):
        applications = self.root / name
        applications.mkdir()
        installer = update.Installer(self.app, applications / 'AquaSpace.app', ManifestSystem(),
                                     lock_parent=self.root / 'lock')
        installer.report = lambda text: None
        return installer, installer.install()

    def test_updater_accepts_the_builders_manifest(self):
        for name, dirty, options in (('clean', False, []), ('dirty', True, []), ('override', False, ['--version', 'local-test'])):
            with self.subTest(name):
                self.tools.dirty = dirty
                self.main(*options)
                manifest = json.loads((self.output / 'build.json').read_text())
                self.assertEqual(manifest['version'], self.info()['CFBundleShortVersionString'])
                self.assertEqual(manifest['designated_requirement'],
                                 'identifier "local.aquaspace" and certificate leaf = H"FINGERPRINT"')
                installer, record = self.install(name)
                self.assertEqual(installer.journal(record)['phase'], 'committed')
                self.assertEqual(json.loads((record / 'build.json').read_text()), manifest)

    def test_updater_rejects_a_manifest_that_does_not_match_the_build(self):
        self.main()
        published = json.loads((self.output / 'build.json').read_text())
        for number, (key, value) in enumerate((('version', 'other'), ('app_sha256', '0' * 64), ('cli_sha256', '0' * 64),
                                               ('designated_requirement', 'identifier "local.aquaspace" and certificate leaf = H"OTHER"'))):
            with self.subTest(key):
                (self.output / 'build.json').write_text(json.dumps(dict(published, **{key: value})))
                with self.assertRaisesRegex(update.UpdateError, 'does not match its build manifest'):
                    self.install(f'target-{number}')
                self.assertFalse((self.root / f'target-{number}/AquaSpace.app').exists())


class SourceStagingTests(BuilderTest):
    def test_build_info_holds_the_version_git_hash_and_short_hash_in_order(self):
        # Sources/Common/buildInfo.swift reads these three lines from the __aero_build section.
        info = self.root / 'staged/build-info.txt'
        hash_text = build.write_build_info(info, '1.0.0-aquaspace.1.gabc', REVISION, 'digest123456')
        self.assertEqual(hash_text, REVISION + '-aquaspace-digest123456')
        self.assertEqual(info.read_text(), '1.0.0-aquaspace.1.gabc\n' + REVISION + '-aquaspace-digest123456\n' +
                         REVISION[:8] + '-aqua-digest\n')

    def test_deleted_source_files_leave_the_staged_copy(self):
        source = self.root / 'staged'
        extra = self.root / 'Sources/Common/removed.swift'
        extra.write_text('let removed = 1\n')
        build.stage_sources(self.root, source)
        extra.unlink()
        manifest, _ = build.stage_sources(self.root, source)
        self.assertFalse((source / 'Sources/Common/removed.swift').exists())
        self.assertNotIn('Sources/Common/removed.swift', manifest)



POWER_LOSS = 75  # The exit status of a forked build that reached its crash point.


class IconTests(FailureTests):
    """Finding 7: a missing or partial icon fails the build with a precise message."""
    ICON = 'resources/Assets.xcassets/AppIcon.appiconset/icon.png'

    def test_missing_source_image_stops_the_build(self):
        self.stage_previous_build()
        (self.root / self.ICON).unlink()
        self.assert_stops(r'icon\.png.*not a readable PNG')
        self.assert_previous_build_kept()

    def test_source_image_that_is_not_a_png_or_too_small_stops_the_build(self):
        for data, message in ((b'not an image', 'not a readable PNG'), (png(512, 512), '512x512'),
                              (png(1024, 768), '1024x768')):
            with self.subTest(message=message):
                (self.root / self.ICON).write_bytes(data)
                self.assert_stops(message)

    def test_size_that_sips_did_not_render_stops_the_build(self):
        self.stage_previous_build()
        self.tools.sips_skips.add('icon_32x32@2x.png')
        self.assert_stops(r'icon_32x32@2x\.png')
        self.assert_previous_build_kept()

    def test_size_with_wrong_pixel_dimensions_stops_the_build(self):
        self.tools.sips_wrong_size.add('icon_256x256.png')
        self.assert_stops(r'icon_256x256\.png.*128x128.*expected 256x256')

    def test_icon_file_missing_a_member_stops_the_build(self):
        self.stage_previous_build()
        self.tools.drop_from_icns.add('icon_512x512@2x.png')
        self.assert_stops(r'AppIcon\.icns.*icon_512x512@2x\.png')
        self.assert_previous_build_kept()

    def test_complete_icon_has_every_member_at_its_size(self):
        self.main()
        check = self.root / 'check.iconset'
        self.tools(['/usr/bin/iconutil', '-c', 'iconset', self.app / 'Contents/Resources/AppIcon.icns', '-o', check])
        self.assertEqual({p.name: png_size(p) for p in check.iterdir()},
                         {name: (pixels, pixels) for name, pixels in ICONSET_MEMBERS.items()})


class PublishTests(FailureTests):
    """Finding 8: no crash leaves the output without a complete build; builds never overlap."""

    def test_publish_replaces_the_previous_build_and_leaves_no_staging(self):
        self.stage_previous_build()
        self.main()
        self.assertEqual(layout(self.app), EXPECTED_LAYOUT)
        self.assertEqual(list(self.output.glob('.staging-*')), [])

    def test_interrupt_between_the_two_renames_keeps_a_build_in_place(self):
        self.stage_previous_build()
        def interrupt(): raise KeyboardInterrupt
        with self.between_the_two_renames(interrupt), self.assertRaises(KeyboardInterrupt):
            with contextlib.redirect_stdout(io.StringIO()):
                build.main(['--output', str(self.output), '--scratch-path', str(self.root / 'scratch')], root=self.root)
        self.assertTrue((self.app / 'Contents').is_dir(), 'The output has no AquaSpace.app')
        self.assert_previous_build_kept()

    def build_until_power_loss(self, arm):
        """Run a build in a child process that ends at the crash point, as a power loss does.

        arm(power_loss) returns a context manager that calls power_loss() at the crash
        point. os._exit runs no handler, finally block or cleanup: nothing after the
        crash point executes. The test fails if the build never reaches that point.
        """
        pid = os.fork()
        if pid == 0:
            status = 1
            try:
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    with arm(lambda: os._exit(POWER_LOSS)):
                        build.main(['--output', str(self.output), '--scratch-path', str(self.root / 'scratch')],
                                   root=self.root)
                status = 0
            finally:
                os._exit(status)
        _, status = os.waitpid(pid, 0)
        self.assertEqual(os.waitstatus_to_exitcode(status), POWER_LOSS, 'The crash point was never reached')

    @contextlib.contextmanager
    def between_the_two_renames(self, power_loss):
        """Force the two-rename path of publish and lose power after its first rename."""
        real = os.rename
        def rename(source, target):
            real(source, target)
            if Path(target).name == 'previous.app': power_loss()
        unsupported = lambda first, second: (_ for _ in ()).throw(build.ExchangeUnsupported(45, 'unsupported'))
        with patch.object(build, 'exchange_paths', side_effect=unsupported), \
             patch.object(build.os, 'rename', side_effect=rename):
            yield

    def test_next_build_restores_a_previous_build_stranded_by_a_crash(self):
        for previous_manifest in (True, False):
            with self.subTest(previous_manifest=previous_manifest):
                self.setUp()
                self.stage_previous_build()
                if not previous_manifest: (self.output / 'build.json').unlink()  # From an older builder.
                self.build_until_power_loss(self.between_the_two_renames)
                self.assertFalse(self.app.exists())
                # The next build fails before publishing; the previous build must be back in place
                # with its own manifest, or with none if it had none.
                def failing_compile(args, env):
                    raise build.BuildError('swift build failed with exit code 1')
                self.tools.compile = failing_compile
                self.assert_stops('swift build failed')
                self.assertEqual((self.app / 'Contents/marker').read_text(), 'previous')
                if previous_manifest:
                    self.assertEqual((self.output / 'build.json').read_text(), 'previous manifest')
                else:
                    self.assertFalse((self.output / 'build.json').exists())
                self.assertEqual(list(self.output.glob('.staging-*')), [])

    def test_a_running_build_blocks_a_second_build_of_the_same_output(self):
        self.stage_previous_build()
        lock = self.output / '.aquaspace-build.lock'
        fd = os.open(lock, os.O_CREAT | os.O_RDWR, 0o600)
        self.addCleanup(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        leftover = self.output / '.staging-other-build'
        (leftover / 'AquaSpace.app').mkdir(parents=True)
        self.assert_stops('Another AquaSpace build')
        self.assertFalse(any(Path(c[0]).name == 'swift' for c in self.tools.calls))
        self.assertTrue(leftover.is_dir(), "The other build's staging directory was deleted")
        self.assert_previous_build_kept_except(leftover)

    def test_a_running_build_blocks_a_second_build_that_shares_the_source_copy(self):
        lock = self.root / '.debug/aquaspace/.aquaspace-source.lock'
        lock.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(lock, os.O_CREAT | os.O_RDWR, 0o600)
        self.addCleanup(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.output = self.root / 'other-output'
        self.assert_stops('Another AquaSpace build')
        self.assertFalse(any(Path(c[0]).name == 'swift' for c in self.tools.calls))

    def test_build_lock_file_is_kept_after_the_build(self):
        self.main()
        lock = self.output / '.aquaspace-build.lock'
        inode = lock.stat().st_ino
        self.main()
        self.assertEqual(lock.stat().st_ino, inode)

    def assert_previous_build_kept_except(self, leftover):
        self.assertEqual((self.app / 'Contents/marker').read_text(), 'previous')
        self.assertEqual((self.output / 'build.json').read_text(), 'previous manifest')


class ManifestOrderTests(FailureTests):
    """The output never holds an app without the manifest of that app."""

    def test_manifest_of_the_new_app_is_in_place_before_the_app(self):
        seen = {}
        real_publish = build.publish
        def publish(staged, app):
            seen['manifest'] = json.loads((self.output / 'build.json').read_text())
            seen['staged_hash'] = hashlib.sha256((staged / 'Contents/MacOS/AquaSpace').read_bytes()).hexdigest()
            seen['app_existed'] = app.exists()
            real_publish(staged, app)
        with patch.object(build, 'publish', publish):
            self.main()
        self.assertFalse(seen['app_existed'])
        self.assertEqual(seen['manifest']['app_sha256'], seen['staged_hash'])

    def test_failed_publish_puts_the_previous_manifest_back(self):
        self.stage_previous_build()
        def publish(staged, app):
            raise OSError('publish failed')
        with patch.object(build, 'publish', publish), patch('sys.stderr', io.StringIO()), \
                self.assertRaises(SystemExit) as stopped:
            self.main()
        self.assertEqual(stopped.exception.code, 1)
        self.assert_previous_build_kept()

    def test_failed_first_publish_leaves_no_manifest(self):
        def publish(staged, app):
            raise OSError('publish failed')
        with patch.object(build, 'publish', publish), patch('sys.stderr', io.StringIO()), \
                self.assertRaises(SystemExit):
            self.main()
        self.assertFalse((self.output / 'build.json').exists())
        self.assertFalse(self.app.exists())


class ManifestAfterExchangeTests(BuilderTest):
    """An error or Ctrl-C after the exchange: the output keeps the app with its own manifest."""

    def assert_app_matches_its_manifest(self):
        manifest = json.loads((self.output / 'build.json').read_text())
        self.assertEqual(hashlib.sha256((self.app / 'Contents/MacOS/AquaSpace').read_bytes()).hexdigest(),
                         manifest['app_sha256'])

    def interrupted_publish(self, after_swap):
        """Run a build whose exchange raises KeyboardInterrupt before or after it swaps the paths."""
        def exchange(first, second):
            if after_swap:
                swap = Path(first).with_name(Path(first).name + '.swap')
                os.rename(first, swap); os.rename(second, first); os.rename(swap, second)
            raise KeyboardInterrupt  # For example, Ctrl-C while the directory is synced.
        with patch.object(build, 'exchange_paths', exchange), self.assertRaises(KeyboardInterrupt):
            self.main()

    def test_interrupt_after_the_exchange_keeps_the_new_manifest(self):
        for previous_manifest in (True, False):
            with self.subTest(previous_manifest=previous_manifest):
                self.setUp()
                self.main()
                if not previous_manifest: (self.output / 'build.json').unlink()  # From an older builder.
                self.tools.dirty = True  # The next build has other binaries.
                self.interrupted_publish(after_swap=True)
                self.assertIn('.dirty', self.info()['CFBundleShortVersionString'])
                self.assert_app_matches_its_manifest()

    def test_interrupt_before_the_exchange_puts_the_previous_manifest_back(self):
        self.main()
        before = (self.output / 'build.json').read_bytes()
        self.tools.dirty = True
        self.interrupted_publish(after_swap=False)
        self.assertNotIn('.dirty', self.info()['CFBundleShortVersionString'])
        self.assertEqual((self.output / 'build.json').read_bytes(), before)
        self.assert_app_matches_its_manifest()


class StrandedPreviousBuildTests(FailureTests):
    """A failed publish never deletes the only copy of the previous build."""

    def test_previous_build_that_could_not_be_put_back_survives_until_the_next_build(self):
        self.stage_previous_build()
        def publish(staged, app):
            os.rename(app, staged.parent / 'previous.app')
            raise OSError('the previous build could not be put back')
        with patch.object(build, 'publish', publish), patch('sys.stderr', io.StringIO()), \
                self.assertRaises(SystemExit):
            self.main()
        stranded = list(self.output.glob('.staging-*/previous.app'))
        self.assertEqual(len(stranded), 1)
        self.assertEqual((stranded[0] / 'Contents/marker').read_text(), 'previous')
        # The next build restores it before it compiles, so a failed compile keeps it.
        def failing_compile(args, env):
            raise build.BuildError('swift build failed with exit code 1')
        self.tools.compile = failing_compile
        with patch('sys.stderr', io.StringIO()), self.assertRaises(SystemExit):
            self.main()
        self.assert_previous_build_kept()


class InstallerExitStatusTests(BuilderTest):
    """Finding 6: the installer's exit status reaches the caller unchanged, with no traceback."""
    fake_installer_process = False

    def fake_installer(self, code):
        script = self.root / 'script/install-aquaspace.py'
        script.parent.mkdir(parents=True, exist_ok=True)
        record = self.root / 'installer-arguments'
        script.write_text(f'import json, sys\nopen({str(record)!r}, "w").write(json.dumps(sys.argv[1:]))\n'
                          f'sys.exit({code})\n')
        return record

    def install(self):
        err = io.StringIO()
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(err):
            code = build.main(['--output', str(self.output), '--scratch-path', str(self.root / 'scratch'),
                               '--install-and-restart'], root=self.root)
        return code, err.getvalue()

    def test_installer_status_is_returned_unchanged(self):
        for status in (0, 1, 3, 130):
            with self.subTest(status=status):
                record = self.fake_installer(status)
                code, err = self.install()
                self.assertEqual(code or 0, status)
                self.assertNotIn('Traceback', err)
                self.assertEqual(json.loads(record.read_text()), ['--source', str(self.app), '--restart'])

    def interrupted(self, moment):
        """A Popen that receives a real SIGINT (Ctrl-C) at this moment: 'started' or 'wait'."""
        real_popen, starts = build.subprocess.Popen, []
        class Interrupted(real_popen):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, **kwargs)
                starts.append(self.pid)
                if moment == 'started': signal.raise_signal(signal.SIGINT)  # Before the wait begins.
            def wait(self, timeout=None):
                if moment == 'wait' and len(starts) == 1 and not getattr(self, 'interrupted', False):
                    self.interrupted = True
                    signal.raise_signal(signal.SIGINT)
                return super().wait(timeout)
            def kill(self):
                raise AssertionError('The builder must never kill the installer')
        return patch.object(build.subprocess, 'Popen', Interrupted), starts

    def test_interrupt_waits_for_the_installer_instead_of_killing_it(self):
        self.fake_installer(130)
        popen, starts = self.interrupted('wait')
        with popen:
            code, err = self.install()
        self.assertEqual(code, 130)
        self.assertEqual(len(starts), 1)
        self.assertNotIn('Traceback', err)

    def test_interrupt_before_the_wait_still_returns_the_installers_status(self):
        self.fake_installer(3)
        popen, starts = self.interrupted('started')
        with popen:
            code, err = self.install()
        self.assertEqual(code, 3)
        self.assertEqual(len(starts), 1, 'The installer must run exactly once')
        self.assertNotIn('Traceback', err)
        self.assertIs(signal.getsignal(signal.SIGINT), signal.default_int_handler)

    def test_installer_keeps_its_own_ctrl_c(self):
        # The installer reports what remains when Ctrl-C reaches it, so it must not inherit an ignored SIGINT.
        script = self.root / 'script/install-aquaspace.py'
        script.parent.mkdir(parents=True, exist_ok=True)
        record = self.root / 'installer-sigint'
        script.write_text(f'import signal\nopen({str(record)!r}, "w").write('
                          'str(signal.getsignal(signal.SIGINT) is signal.default_int_handler))\n')
        code, err = self.install()
        self.assertEqual(code or 0, 0, err)
        self.assertEqual(record.read_text(), 'True')


class VersionOverrideTests(BuilderTest):
    """Pre-existing issue d: --version reaches Swift source, so only plain characters are allowed."""

    def test_unsafe_version_overrides_are_refused_before_any_tool_runs(self):
        for version in ('', 'a b', 'quote"', 'back\\slash', 'caf\u00e9', '$(id)', '-leading', 'x' * 65, 'new\nline'):
            with self.subTest(version=version):
                with patch('sys.stderr', io.StringIO()), self.assertRaises(SystemExit) as stopped:
                    self.main('--version', version)
                self.assertEqual(stopped.exception.code, 2)
                self.assertEqual(self.tools.calls, [])

    def test_plain_version_overrides_are_accepted(self):
        for version in ('local-test', '1.2.3', '0.21.3-aquaspace.71.g79e53f21.dirty', '1.0+build_7'):
            with self.subTest(version=version):
                self.main('--version', version)
                self.assertEqual(self.info()['CFBundleShortVersionString'], version)


if __name__ == '__main__':
    unittest.main()
