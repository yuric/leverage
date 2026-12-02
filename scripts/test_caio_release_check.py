"""Exercise the release receipt boundaries without a Mac, network, or Docker."""
import contextlib
import hashlib
import importlib.util
import io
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

                def report(*command, **kwargs):
                    return 'build-for-this-test\nhosted\n' if 'exec' in command else ''

                with patch.object(check, 'output', side_effect=report), patch.object(check, 'run'), \
                     patch.object(check, 'lock_process', return_value=(42, observed)), \
                     patch.object(check, 'process_path', side_effect=[observed, observed, observed, None]), \
                     patch.object(subprocess, 'run', side_effect=assess), patch.object(check.os, 'kill') as kill:
                    if case == 'matches':
                        check.launch(app, support, 'project-for-this-test', 'build-for-this-test')
                        kill.assert_called_once_with(42, signal.SIGTERM)
                    else:
                        with self.assertRaisesRegex(RuntimeError, 'different path'):
                            check.launch(app, support, 'project-for-this-test', 'build-for-this-test')
                        kill.assert_not_called()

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


if __name__ == '__main__':
    unittest.main()
