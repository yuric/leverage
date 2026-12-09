"""Exercise the release receipt boundaries without a Mac, network, or Docker."""
import contextlib
import fcntl
import hashlib
import importlib.util
import io
import os
import plistlib
import signal
import subprocess
import tempfile
from pathlib import Path
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('caio_release_check', Path(__file__).with_name('caio_release_check.py'))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class ReleaseCheckTests(unittest.TestCase):
    digest = hashlib.sha256(b'approved bytes').hexdigest()

    def download(self, stale=None):
        urls = []

        def perform(*args, timeout):
            self.assertEqual(args[:2], ('/usr/bin/curl', '--disable'))
            self.assertIn('--fail', args)
            self.assertIn('--location', args)
            self.assertEqual(args[args.index('--proto-redir') + 1], '=https')
            urls.append(args[-1])
            args[args.index('--output') + 1].write_bytes(b'stale' if len(urls) == stale else b'approved bytes')

        return urls, perform

    def test_all_public_sources_are_downloaded_and_hashed(self):
        urls, perform = self.download()
        with patch.object(check, 'run', perform):
            receipt = check.public('v1.2.3-beta.4', self.digest)
        self.assertEqual(receipt['urls'], urls)
        self.assertEqual(urls, ['https://ageoflever.com/download/mac', 'https://www.ageoflever.com/download/mac',
                                'https://github.com/yuric/leverage/releases/download/v1.2.3-beta.4/Leverage-macOS-arm64.dmg'])

    def test_one_stale_source_fails_the_public_receipt(self):
        for index in (1, 2, 3):
            with self.subTest(source=index):
                urls, perform = self.download(stale=index)
                with patch.object(check, 'run', perform), self.assertRaisesRegex(RuntimeError, 'Public bytes differ'):
                    check.public('v1.2.3', self.digest)
                self.assertEqual(len(urls), index)

    def test_translocation_accepts_and_stops_only_an_owned_matching_copy(self):
        for case in ('matches', 'unrelated lock', 'other build', 'invalid seal'):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as temporary:
                folder = Path(temporary)
                support = folder / 'support'
                support.mkdir()
                (support / 'logs').mkdir()
                (support / 'logs/app.log').write_text('app info: Hosted sign-in screen appeared\n')
                lock = support / 'app.lock'
                lock.write_text('42\n')
                app = folder / 'Applications/Leverage.app'
                shadow = folder / 'AppTranslocation/uuid/d/Leverage.app'
                executables = []
                for bundle in (app, shadow):
                    executable = bundle / 'Contents/MacOS/LeverageApp'
                    executable.parent.mkdir(parents=True)
                    executable.write_bytes(b'signed candidate')
                    (bundle / 'Contents/Info.plist').write_bytes(b'build metadata')
                    executables.append(executable.resolve())
                observed = executables[1]
                if case == 'other build':
                    observed.write_bytes(b'other signed build')

                def assess(command, **kwargs):
                    if command[0] == '/usr/sbin/lsof':
                        self.assertEqual(command[-1], lock.resolve())
                        fields = f'p42\nn{lock.resolve()}\n' if case != 'unrelated lock' else ''
                        return subprocess.CompletedProcess(command, 0, stdout=fields)
                    self.assertEqual(command, ['/usr/bin/codesign', '--verify', '--deep', '--strict', shadow.resolve()])
                    return subprocess.CompletedProcess(command, int(case == 'invalid seal'))

                sealed = app / 'Contents/Helpers/Leverage Native Workspace.app/Contents/Resources/api/config/native-release'
                sealed.mkdir(parents=True)
                (sealed / 'leverage-release-build').write_text('build-for-this-test\n')
                (sealed / 'leverage-owner-auth').write_text('hosted\n')
                (support / 'native-build').write_text('build-for-this-test')

                with patch.object(check, 'run'), \
                     patch.object(check, 'lock_process', return_value=(42, observed)), \
                     patch.object(check, 'process_path', side_effect=[observed, observed, observed, None]), \
                     patch.object(subprocess, 'run', side_effect=assess), patch.object(check.os, 'kill') as kill:
                    if case == 'matches':
                        check.launch(app, support, 'build-for-this-test')
                        kill.assert_called_once_with(42, signal.SIGTERM)
                    else:
                        with self.assertRaisesRegex(RuntimeError, 'different path'):
                            check.launch(app, support, 'build-for-this-test')
                        kill.assert_not_called()

    def launch_fixture(self, folder, stamp):
        support = folder / 'support'
        (support / 'logs').mkdir(parents=True)
        (support / 'logs/app.log').write_text('app info: Hosted sign-in screen appeared\n')
        app = folder / 'Leverage.app'
        executable = app / 'Contents/MacOS/LeverageApp'
        executable.parent.mkdir(parents=True)
        executable.write_bytes(b'x')
        sealed = app / 'Contents/Helpers/Leverage Native Workspace.app/Contents/Resources/api/config/native-release'
        sealed.mkdir(parents=True)
        (sealed / 'leverage-release-build').write_text('build-1\n')
        (sealed / 'leverage-owner-auth').write_text('hosted\n')
        if stamp is not None:
            (support / 'native-build').write_text(stamp)
        return app, support, executable.resolve()

    def test_launch_refuses_a_workspace_started_from_another_build(self):
        for stamp in ('build-0', None):
            with self.subTest(stamp=stamp), tempfile.TemporaryDirectory() as temporary:
                app, support, executable = self.launch_fixture(Path(temporary), stamp)
                with patch.object(check, 'run'), patch.object(check, 'stop_own_app'), \
                     patch.object(check, 'lock_process', return_value=(42, executable)), \
                     self.assertRaisesRegex(RuntimeError, 'does not match the hosted candidate'):
                    check.launch(app, support, 'build-1')

    def test_launch_refuses_a_symlinked_native_build(self):
        with tempfile.TemporaryDirectory() as temporary:
            app, support, executable = self.launch_fixture(Path(temporary), None)
            (support / 'elsewhere').write_text('build-1')
            (support / 'native-build').symlink_to(support / 'elsewhere')
            with patch.object(check, 'run'), patch.object(check, 'stop_own_app'), \
                 patch.object(check, 'lock_process', return_value=(42, executable)), \
                 self.assertRaisesRegex(RuntimeError, 'does not match the hosted candidate'):
                check.launch(app, support, 'build-1')

    def test_a_held_native_lock_fails_the_launch_cleanup(self):
        with tempfile.TemporaryDirectory() as temporary:
            support = Path(temporary)
            (support / 'native').mkdir()
            with (support / 'native/runtime.lock').open('w') as holder:
                fcntl.flock(holder, fcntl.LOCK_EX)
                with patch.object(check, 'LOCK_WAIT', .6), patch.object(check.time, 'sleep'), \
                     self.assertRaisesRegex(RuntimeError, 'still running'):
                    check.wait_for_native_release(support)
            check.wait_for_native_release(support)
            check.wait_for_native_release(support / 'missing')

    def absent(self, home, pgrep=1, paths=('~/.docker/bin/docker', '~/.docker/run/docker.sock', '/nonexistent/docker')):
        with patch.object(check, 'DOCKER_PATHS', list(paths)), \
             patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], pgrep)):
            return check.docker_absent(home)

    def test_docker_absent_passes_on_a_clean_mac(self):
        with tempfile.TemporaryDirectory() as home:
            checked = self.absent(home)
        self.assertIn(f'{home}/.docker/bin/docker', checked)
        self.assertIn('dockerd', checked)

    def test_docker_presence_is_named_and_refused(self):
        with tempfile.TemporaryDirectory() as home:
            bin = Path(home) / '.docker/bin'
            bin.mkdir(parents=True)
            (bin / 'docker').symlink_to(Path(home) / 'gone')
            with self.assertRaisesRegex(RuntimeError, r'^Docker is present on CAIO: .*\.docker/bin/docker'):
                self.absent(home)
            (bin / 'docker').unlink()
            self.absent(home)
            (Path(home) / '.docker/run').mkdir()
            (Path(home) / '.docker/run/docker.sock').touch()
            with self.assertRaisesRegex(RuntimeError, 'docker.sock'):
                self.absent(home)
            (Path(home) / '.docker/run/docker.sock').unlink()
            with self.assertRaisesRegex(RuntimeError, 'running process com.docker.backend'):
                self.absent(home, pgrep=0)

    def test_another_release_host_cannot_share_the_same_rehearsal(self):
        with tempfile.TemporaryDirectory() as folder:
            lock_folder = Path(folder) / 'rehearsal'
            with check.stage_lock(lock_folder), self.assertRaisesRegex(RuntimeError, 'Another release host'):
                with check.stage_lock(lock_folder):
                    self.fail('a concurrent rehearsal took the lock')
            with check.stage_lock(lock_folder):
                self.assertTrue((lock_folder / 'stage.lock').is_file())

    def test_a_virtual_mac_cannot_issue_a_receipt(self):
        with patch.object(check, 'output', side_effect=['Caio', 'arm64', '1']), patch.object(check, 'public') as public:
            with contextlib.redirect_stdout(io.StringIO()) as stdout, self.assertRaisesRegex(RuntimeError, 'physical'):
                check.main(['public', 'v1.2.3', self.digest])
            self.assertEqual(stdout.getvalue(), '')
            public.assert_not_called()

    def test_clear_quarantine_strips_recursively_and_rejects_leftovers(self):
        app = Path('/Applications/Leverage-Rehearsal-test/Leverage.app')
        with patch.object(check, 'run') as run, \
             patch.object(check, 'output', return_value=f'{app}: com.apple.provenance\n'):
            check.clear_quarantine(app)
            run.assert_called_once_with('/usr/bin/xattr', '-drs', 'com.apple.quarantine', app)
        for leftover in ('com.apple.quarantine\n', f'{app}/Contents/link: com.apple.quarantine\n'):
            with self.subTest(leftover=leftover), patch.object(check, 'run'), \
                 patch.object(check, 'output', return_value=leftover), \
                 self.assertRaisesRegex(RuntimeError, 'still present'):
                check.clear_quarantine(app)

    def run_stage_fixture(self, *, fail_spctl=False, fail_clear=False, events=None):
        if events is None:
            events = []
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            dmg = folder / 'Leverage-macOS-arm64.dmg'
            dmg_bytes = b'notarized dmg bytes'
            dmg.write_bytes(dmg_bytes)
            digest = hashlib.sha256(dmg_bytes).hexdigest()
            build = '11111111-2222-4333-8444-555555555555'
            source = 'a' * 40
            fake_apps = folder / 'Applications'
            fake_apps.mkdir()
            real_tempdir = tempfile.TemporaryDirectory
            quarantined = {}

            def make_tempdir(*args, **kwargs):
                if kwargs.get('dir') == '/Applications':
                    kwargs['dir'] = str(fake_apps)
                else:
                    kwargs['dir'] = str(folder)
                return real_tempdir(*args, **kwargs)

            @contextlib.contextmanager
            def fake_mount(path):
                self.assertEqual(path, dmg)
                yield folder / 'mounted/Leverage.app'

            def fake_output(*args, **kwargs):
                if args == ('stat', '-f', '%u', '/dev/console'):
                    return str(os.getuid())
                if args == ('/usr/sbin/spctl', '--status'):
                    return 'assessments enabled'
                if args[0] == '/usr/bin/xattr':
                    if args[1] == '-p':
                        return '0083;test' if quarantined.get(args[3]) else ''
                    if args[1] == '-rs':
                        if fail_clear == 'leftover':
                            return f'{args[2]}/Contents/MacOS/LeverageApp: com.apple.quarantine\n'
                        return f'{args[2]}: com.apple.quarantine\n' if quarantined.get(args[2]) else f'{args[2]}: com.apple.provenance\n'
                    return 'com.apple.quarantine\n' if quarantined.get(args[1]) else ''
                if args[0] == 'lipo':
                    return 'arm64'
                if args == ('sw_vers', '-productVersion'):
                    return '26.5.2'
                if args == ('sysctl', '-n', 'machdep.cpu.brand_string'):
                    return 'Apple M4 Pro'
                self.fail(f'Unexpected output call: {args}')

            def fake_run(*args, **kwargs):
                if args[:3] == ('/usr/bin/xattr', '-w', 'com.apple.quarantine'):
                    quarantined[args[4]] = True
                    events.append(('quarantine-set', args[4]))
                elif args[:3] == ('/usr/bin/xattr', '-drs', 'com.apple.quarantine'):
                    if fail_clear == 'error':
                        raise subprocess.CalledProcessError(1, args)
                    quarantined[args[3]] = False
                    events.append(('clear-quarantine', args[3]))
                elif args[:2] == ('hdiutil', 'verify'):
                    events.append(('hdiutil-verify', args[2]))
                elif args[0] == 'codesign':
                    if args[-1] != dmg:
                        self.assertTrue(quarantined.get(args[-1]), 'app must be quarantined during codesign check')
                    events.append(('codesign', args))
                elif args[:3] == ('xcrun', 'stapler', 'validate'):
                    self.assertEqual(args[3], dmg)
                    events.append(('stapler-validate', args[3]))
                elif args[:2] == ('/usr/sbin/spctl', '--assess'):
                    target = args[-1]
                    self.assertTrue(quarantined.get(target), 'target must be quarantined during Gatekeeper assessment')
                    if fail_spctl and target != dmg:
                        raise subprocess.CalledProcessError(3, args)
                    events.append(('spctl-assess', args))
                elif args[0] == 'ditto':
                    app = args[-1]
                    (app / 'Contents').mkdir(parents=True)
                    with (app / 'Contents/Info.plist').open('wb') as handle:
                        plistlib.dump({
                            'CFBundleIdentifier': 'local.leverage.app',
                            'LeverageBuildID': build,
                            'LeverageSourceCommit': source,
                            'LeverageAPIImageTag': f'release-{build}-arm64',
                        }, handle)
                    quarantined[app] = True
                    events.append(('ditto', app))
                else:
                    self.fail(f'Unexpected run call: {args}')

            def fake_launch(app, support, launch_build):
                self.assertFalse(quarantined.get(app), 'quarantine must be cleared before Launch Services open')
                events.append(('launch', app, launch_build))

            with patch.object(check.tempfile, 'TemporaryDirectory', side_effect=make_tempdir), \
                 patch.object(check, 'mount', fake_mount), \
                 patch.object(check, 'output', side_effect=fake_output), \
                 patch.object(check, 'run', side_effect=fake_run), \
                 patch.object(check, 'launch', side_effect=fake_launch), \
                 patch.object(check, 'docker_absent', return_value=['/Applications/Docker.app', 'dockerd']), \
                 patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)):
                receipt = check.stage(dmg, build, source, digest)
            return receipt, events

    def test_stage_verifies_quarantined_app_and_clears_quarantine_before_launch(self):
        receipt, events = self.run_stage_fixture()
        kinds = [event[0] for event in events]
        self.assertEqual(receipt['stage'], 'hosted-sign-in')
        self.assertEqual(receipt['gatekeeper'], 'accepted')
        self.assertEqual(receipt['notarization'], 'stapled')
        app_codesign = next(e for e in events if e[0] == 'codesign' and e[1][-1].name == 'Leverage.app')
        self.assertIn('--check-notarization', app_codesign[1])
        self.assertIn('and notarized', app_codesign[1][app_codesign[1].index('-R') + 1])
        app_spctl_idx = next(i for i, e in enumerate(events) if e[0] == 'spctl-assess' and e[1][-1].name == 'Leverage.app')
        clear_idx = kinds.index('clear-quarantine')
        launch_idx = kinds.index('launch')
        self.assertLess(app_spctl_idx, clear_idx)
        self.assertLess(clear_idx, launch_idx)

    def test_stage_never_launches_if_gatekeeper_or_clear_quarantine_fails(self):
        for kwargs, exc in ((dict(fail_spctl=True), subprocess.CalledProcessError),
                            (dict(fail_clear='error'), subprocess.CalledProcessError),
                            (dict(fail_clear='leftover'), RuntimeError)):
            events = []
            with self.subTest(**kwargs), self.assertRaises(exc):
                self.run_stage_fixture(events=events, **kwargs)
            self.assertNotIn('launch', [event[0] for event in events])


if __name__ == '__main__':
    unittest.main()
