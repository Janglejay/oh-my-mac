"""Exercise the Lathe release recovery policy with simulated mirror responses."""
import hashlib
import io
import os
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import zipfile

import lathe_maven_recovery as recovery


class ReleaseRecoveryTests(unittest.TestCase):
    def test_snapshot_probe_only_reads_matching_metadata(self):
        def metadata(url, target, limit, deadline):
            self.assertEqual(url, self.mirror + '/example/types/1-SNAPSHOT/maven-metadata.xml')
            target.write_text('<metadata><groupId>example</groupId><artifactId>types</artifactId>'
                              '<version>1-SNAPSHOT</version></metadata>')

        with patch.object(recovery, '_download', side_effect=metadata) as call:
            self.assertIn('found', recovery.snapshot_status('example:types:1-SNAPSHOT', self.settings))
            self.assertIn('invalid', recovery.snapshot_status('..:types:1-SNAPSHOT', self.settings))
            self.configure('https://invalid.example/repository/test')
            self.assertIn('No trusted', recovery.snapshot_status('example:types:1-SNAPSHOT', self.settings))
            self.assertEqual(call.call_count, 1)

    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.repository = self.root / 'repository'
        self.settings = self.root / 'settings.xml'
        self.cache = self.root / 'state'
        self.mirror = 'https://repo.example.org/repository/releases'
        environment = patch.dict(os.environ, LATHE_MAVEN_MIRROR_ID='demo-mirror', LATHE_MAVEN_MIRROR_URL=self.mirror)
        environment.start()
        self.addCleanup(environment.stop)
        self.configure(self.mirror)
        self.release = Path('com/example/search/1.2.3')
        self.jar = self.release / 'search-1.2.3-client.jar'
        self.pom = self.release / 'search-1.2.3.pom'
        self.descriptor = (b'<project xmlns="http://maven.apache.org/POM/4.0.0">'
                           b'<groupId>com.example</groupId><artifactId>search</artifactId>'
                           b'<version>${revision}</version><properties><revision>1.2.3</revision></properties>'
                           b'</project>')
        output = io.BytesIO()
        with zipfile.ZipFile(output, 'w') as archive:
            archive.writestr('Example.class', b'example')
        self.binary = output.getvalue()
        self.responses = {str(self.jar): self.binary, str(self.pom): self.descriptor}
        self.requests = []

    def configure(self, url):
        self.settings.write_text('<settings xmlns="http://maven.apache.org/SETTINGS/1.0.0">'
                                 '<mirrors><mirror><id>demo-mirror</id><mirrorOf>*</mirrorOf>'
                                 f'<url>{url}</url></mirror></mirrors></settings>')

    def fake_download(self, url, target, limit, deadline):
        self.assertTrue(url.startswith(self.mirror + '/'), url)
        self.requests.append(url)
        name = url.removeprefix(self.mirror + '/')
        contents = self.responses.get(name)
        if contents is None and name.endswith('.sha1') and name[:-5] in self.responses:
            contents = hashlib.sha1(self.responses[name[:-5]]).hexdigest().encode()
        if contents is None:
            raise ValueError('mirror HTTP 404')
        self.assertLessEqual(len(contents), limit)
        target.write_bytes(contents)

    def recover(self, *paths):
        return recovery.fetch_missing_releases(paths, self.repository, self.settings, self.cache)

    def assert_offline(self):
        with patch.object(recovery, '_download') as download, patch.object(recovery.fcntl, 'flock') as lock:
            self.assertIn('no trusted Maven mirror', self.recover(self.jar)[1][0])
            self.assertIn('No trusted', recovery.snapshot_status('example:types:1-SNAPSHOT', self.settings))
            download.assert_not_called()
            lock.assert_not_called()
        self.assertFalse(self.repository.exists())
        self.assertFalse(self.cache.exists())

    def test_local_hits_survive_disabled_recovery_without_a_lock(self):
        (self.repository / self.release).mkdir(parents=True)
        (self.repository / self.jar).write_bytes(self.binary)
        (self.repository / self.pom).write_bytes(self.descriptor)
        offline = patch.dict(os.environ, LATHE_MAVEN_MIRROR_ID='', LATHE_MAVEN_MIRROR_URL='')
        with offline, patch.object(recovery.fcntl, 'flock') as lock, patch.object(recovery, '_download') as download:
            self.assertEqual(self.recover(self.jar), ({self.jar, self.pom}, []))
            available, notes = self.recover(self.jar, 'com/example/other/1/other-1.jar')
            self.assertEqual(available, {self.jar, self.pom})
            self.assertIn('no trusted Maven mirror', notes[0])
            download.assert_not_called()
            lock.assert_not_called()
        self.assertFalse(self.cache.exists())

    def test_only_explicit_matching_opt_in_enables_network(self):
        for key in ('LATHE_MAVEN_MIRROR_URL', 'LATHE_MAVEN_MIRROR_ID'):
            with self.subTest(key=key), patch.dict(os.environ):
                del os.environ[key]
                self.assert_offline()
        with patch.dict(os.environ, LATHE_MAVEN_MIRROR_ID='different-id'):
            self.assert_offline()
        self.configure(self.mirror + '-different')
        self.assert_offline()
        self.configure(self.mirror)
        valid = self.settings.read_text()
        for xml in (valid.replace('<mirror>', '<mirror><blocked>true</blocked>'),
                    valid.replace('</mirror>', f'<url>{self.mirror}</url></mirror>'),
                    valid.replace('</mirrors>', '<mirror><id>demo-mirror</id></mirror></mirrors>')):
            self.settings.write_text(xml)
            self.assert_offline()

    def test_invalid_url_rejected_even_if_configurations_agree(self):
        for url in (self.mirror.replace('https:', 'http:'), self.mirror + '?query', self.mirror + '#fragment',
                    self.mirror.replace('://', '://user@'), self.mirror.replace('.org/', '.org:8000/'),
                    self.mirror + '/../other', self.mirror + '%2Fother', self.mirror.replace('repo.', 'repo..')):
            with self.subTest(url=url), patch.dict(os.environ, LATHE_MAVEN_MIRROR_URL=url):
                self.configure(url)
                self.assert_offline()

    def test_fetches_requested_classifier_and_verified_descriptor(self):
        with patch.object(recovery, '_download', side_effect=self.fake_download):
            self.assertEqual(self.recover(self.jar), ({self.jar, self.pom}, []))
            self.assertTrue(all(url.startswith('https://') for url in self.requests))
            self.assertEqual(len(self.requests), 4)
            self.assertEqual((self.repository / self.jar).read_bytes(), self.binary)
            self.assertEqual((self.repository / self.pom).read_bytes(), self.descriptor)
            self.settings.unlink()
            self.assertEqual(self.recover(self.jar), ({self.jar, self.pom}, []))
            self.assertEqual(len(self.requests), 4)

    def test_reuses_existing_descriptor_without_overwriting_it(self):
        on_disk = self.repository / self.pom
        on_disk.parent.mkdir(parents=True)
        on_disk.write_bytes(b' ' + self.descriptor)
        with patch.object(recovery, '_download', side_effect=self.fake_download):
            self.assertEqual(self.recover(self.jar), ({self.jar, self.pom}, []))
        self.assertEqual(on_disk.read_bytes(), b' ' + self.descriptor)
        self.assertEqual(len(self.requests), 2)

    def test_bad_checksum_leaves_group_unpublished_and_cools_down(self):
        self.responses[str(self.pom) + '.sha1'] = b'0' * 40
        with patch.object(recovery, '_download', side_effect=self.fake_download):
            available, messages = self.recover(self.jar)
            self.assertFalse(available)
            self.assertIn('checksum mismatch', messages[0])
            self.assertNotIn('com.example', messages[0])
            cache = (self.cache / 'maven-recovery-failures.json').read_text()
            self.assertNotIn(self.mirror, cache)
            self.assertNotIn(str(self.release), cache)
            self.assertFalse((self.repository / self.pom).exists())
            self.assertFalse((self.repository / self.jar).exists())
            self.assertEqual(len(self.requests), 2)
            available, messages = self.recover(self.jar)
            self.assertFalse(available)
            self.assertIn('recent recovery failed', messages[0])
            self.assertEqual(len(self.requests), 2)

    def test_wrong_pom_coordinates_are_rejected_even_with_correct_checksum(self):
        self.responses[str(self.pom)] = self.descriptor.replace(b'1.2.3', b'9.0.0')
        with patch.object(recovery, '_download', side_effect=self.fake_download):
            available, messages = self.recover(self.jar)
        self.assertFalse(available)
        self.assertIn('POM coordinates differ', messages[0])
        self.assertFalse((self.repository / self.pom).exists())
        self.assertFalse((self.repository / self.jar).exists())

    def test_untrusted_mirror_and_nonrelease_never_download(self):
        self.configure('https://repo.example.org.example/repository/releases')
        self.responses.clear()
        with patch.object(recovery, '_download') as download:
            self.assertIn('no trusted Maven mirror', self.recover(self.jar)[1][0])
            self.configure(self.mirror)
            for version in ('2.0-SNAPSHOT', '2.0-20261210.101001-3', '[1.0,2.0)', 'LATEST', 'RELEASE'):
                self.assertEqual(self.recover(Path(f'com/example/search/{version}/search-{version}.jar')),
                                 (set(), []))
            download.assert_not_called()

    def test_recovery_never_reads_or_writes_through_repository_link(self):
        outside = self.root / 'other'
        outside.mkdir()
        destination = self.repository / self.release
        destination.parent.mkdir(parents=True)
        destination.symlink_to(outside, target_is_directory=True)
        with patch.object(recovery, '_download') as download:
            self.assertEqual(self.recover(self.jar), (set(), []))
            download.assert_not_called()
        self.assertFalse(any(outside.iterdir()))

    def test_linked_repository_or_ancestor_never_used(self):
        outside = self.root / 'other'
        outside.mkdir()
        link = self.root / 'link'
        link.symlink_to(outside, target_is_directory=True)
        with patch.object(recovery, '_download', side_effect=self.fake_download) as download:
            for repository in (link, link / 'repository'):
                self.repository = repository
                self.assertFalse(self.recover(self.jar)[0])
                self.assertFalse(self.cache.exists())
                self.assertFalse(any(outside.iterdir()))
            download.assert_not_called()

    def test_rechecks_mirror_after_waiting_for_the_lock(self):
        def disable_mirror(*args):
            self.configure('https://invalid.example/repository/other')

        with patch.object(recovery.fcntl, 'flock', side_effect=disable_mirror), patch.object(recovery, '_download') as download:
            self.assertIn('no trusted Maven mirror', self.recover(self.jar)[1][0])
            download.assert_not_called()

    def test_concurrent_recovery_downloads_one_copy(self):
        started = threading.Event()
        allow_download = threading.Event()

        def delayed(url, target, limit, deadline):
            started.set()
            self.assertTrue(allow_download.wait(2))
            self.fake_download(url, target, limit, deadline)

        with patch.object(recovery, '_download', side_effect=delayed), ThreadPoolExecutor(2) as executor:
            first = executor.submit(self.recover, self.jar)
            self.assertTrue(started.wait(2))
            second = executor.submit(self.recover, self.jar)
            allow_download.set()
            self.assertEqual(first.result(timeout=5), ({self.jar, self.pom}, []))
            self.assertEqual(second.result(timeout=5), ({self.jar, self.pom}, []))
        self.assertEqual(len(self.requests), 4)

    def test_curl_rejects_redirect_response_without_following(self):
        with patch.object(recovery.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, '302')) as run:
            with self.assertRaisesRegex(ValueError, 'HTTP 302'):
                recovery._download(self.mirror + '/artifact.jar', self.root / 'out', 512, time.monotonic() + 2)
        argv = run.call_args.args[0]
        self.assertEqual(argv[:2], ['/usr/bin/curl', '-q'])
        self.assertNotIn('-L', argv)
        self.assertNotIn('--location', argv)
        self.assertEqual(argv[argv.index('--proto') + 1], '=https')
        self.assertNotIn(self.mirror, ' '.join(argv))
        self.assertEqual(run.call_args.kwargs['input'], f'url = "{self.mirror}/artifact.jar"\n')


if __name__ == '__main__':
    unittest.main()
