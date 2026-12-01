"""Exercise the release receipt boundaries without a Mac, network, or Docker."""
import contextlib
import hashlib
import importlib.util
import io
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
