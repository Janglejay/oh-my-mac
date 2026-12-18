"""Run with python3 -B scripts/test_lathe_cache.py. Never use a real project or Maven repository."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

import lathe_cache as c


class CacheTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.root = self.home / '.local/state/nvim/lathe'
        home = mock.patch.object(Path, 'home', return_value=self.home)
        home.start()
        self.addCleanup(home.stop)

    def project(self, label='test', *, age=1, missing=False):
        source = self.home / '.codex/worktrees' / label
        if not missing:
            source.mkdir(parents=True)
        key = hashlib.sha256(str(source).encode()).hexdigest()[:20]
        d = self.root / 'projects' / key
        cache = d / 'cache'
        for name in ['jdks/jdk/A.java', 'deps/g/a/v/.lathe-source.json', 'deps/g/a/v/B.java',
                     'type-index/jdks/jdk/index.json', 'latest/launcher', 'servers/bin']:
            f = cache / name
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_bytes(b'A' * 8192)
        (d / 'identity.json').write_text(json.dumps(dict(id=key, source=str(source), state=str(d), cache=str(cache))))
        for name in ['prepare.lock', 'state.json', 'last-used', 'live/.lathe/workspace.json', 'logs/build']:
            f = d / name
            f.parent.mkdir(exist_ok=True, parents=True)
            f.touch()
        self.age(d, age)
        return d

    @staticmethod
    def age(d, days):
        t = time.time() - days * c.DAY
        for a, dirs, files in os.walk(d, topdown=False):
            for f in files:
                os.utime(Path(a) / f, (t, t), follow_symlinks=False)
            os.utime(a, (t, t))

    def maintain(self, **options):
        options.setdefault('opened', set())
        return c.run(self.root, **options)

    def test_expiration_and_recovery_marker(self):
        d = self.project(age=31)
        self.assertEqual(self.maintain(preview=True)['evicted'], {d.name: 'expired'})
        self.assertFalse((d / '.cache-evicted').exists())
        self.assertEqual(self.maintain()['evicted'], {d.name: 'expired'})
        for kind in c.KINDS:
            self.assertFalse((d / 'cache' / kind).exists())
        for f in ['state.json', 'logs/build', 'live/.lathe/workspace.json', 'cache/latest/launcher',
                  'cache/servers/bin', '.cache-evicted']:
            self.assertTrue((d / f).is_file(), f)
        self.assertEqual(self.maintain()['evicted'], {})

    def test_budget_oldest_first_and_recent_worktree_grace(self):
        self.project('recent', age=6, missing=True)
        old = self.project('old', age=20)
        self.project('warm', age=9)
        gone = self.project('gone', age=8, missing=True)
        size = c.footprint(old, None)[1]
        self.assertEqual(self.maintain(preview=True, limit=3 * size)['evicted'], {gone.name: 'removed-worktree'})
        self.assertEqual(self.maintain(limit=2 * size)['evicted'],
                         {gone.name: 'removed-worktree', old.name: 'budget'})

    def test_protected_when_active_or_open(self):
        live = self.project('in-editor', age=34)
        (live / ('.in-use-' + str(os.getpid()))).touch()
        self.age(live, 34)
        opened = self.project('open', age=32)
        touched = self.project('new', age=31)
        self.assertTrue(c.mark(touched / 'last-used'))
        result = self.maintain(opened={str(opened / 'cache/jdks/jdk/A.java')})
        self.assertCountEqual(result['busy'], [live.name, opened.name])
        self.assertFalse(result['evicted'])

    def test_open_root_or_late_lease_protects_reusable_model(self):
        d = self.project(age=35)
        for path in [str(d), c.managed(d)['source']]:
            self.assertFalse(self.maintain(opened={path})['evicted'])
        with mock.patch.object(c, 'leased', side_effect=[False, True]):
            self.assertFalse(c.evict(d, c.last_use(d)))
        self.assertFalse((d / '.cache-evicted').exists())
        self.assertTrue((d / 'cache/jdks/jdk/A.java').is_file())

    def test_real_build_lock_blocks_maintenance(self):
        d = self.project(age=32)
        with (d / 'prepare.lock').open('r+') as f:
            c.fcntl.lockf(f, c.fcntl.LOCK_EX)
            code = 'import lathe_cache as c,sys; print(c.run(c.Path(sys.argv[1]),opened=set())["busy"])'
            result = subprocess.check_output([sys.executable, '-B', '-c', code, str(self.root)],
                                             cwd=Path(__file__).parent, text=True)
        self.assertIn(d.name, result)
        self.assertFalse((d / '.cache-evicted').exists())

    def test_invalid_identity_link_and_unavailable_lsof_fail_closed(self):
        d = self.project(age=35)
        (d / 'identity.json').write_text('{}')
        linked = self.project('linked', age=31)
        p = linked / 'cache/deps'
        p.rename(self.home / 'outside')
        p.symlink_to(self.home / 'outside')
        self.age(linked, 31)
        other = self.project('valid', age=35)
        with mock.patch.object(c, 'open_paths', side_effect=OSError):
            with self.assertRaises(OSError):
                c.run(self.root)
        self.assertFalse((other / '.cache-evicted').exists())
        result = self.maintain()
        self.assertEqual(result['errors'], [linked.name])
        self.assertTrue((self.home / 'outside/g/a/v/B.java').exists())
        self.assertEqual(result['evicted'], {other.name: 'expired'})

    def test_no_repeated_scans_and_deferred_when_busy(self):
        d = self.project()
        (d / '.share-pending').touch()
        self.maintain(opened={str(d / 'prepare.lock')})
        self.assertTrue((d / '.share-pending').exists())
        with mock.patch.object(c.subprocess, 'check_output', side_effect=AssertionError):
            self.maintain()
            self.assertFalse((d / '.share-pending').exists())
            with mock.patch.object(c, 'share', side_effect=AssertionError):
                self.maintain()

    def test_unsupported_cloning_and_timestamp_links(self):
        src = self.project() / 'cache/jdks/jdk/A.java'
        dst = self.project('different') / 'cache/jdks/jdk/A.java'
        before = dst.stat()
        with mock.patch.object(c, '_clone', None):
            self.assertFalse(c.merge_file(src, dst))
        self.assertEqual(c.stamp(before), c.stamp(dst.stat()))
        link = dst.with_name('link')
        link.symlink_to(src)
        self.assertFalse(c.mark(link))
        self.assertFalse(c.merge_file(src, link))

    @unittest.skipUnless(sys.platform == 'darwin', 'APFS')
    def test_selects_compatible_donor_without_changing_permissions(self):
        a = self.project('public')
        b = self.project('owner')
        target = self.project('also-owner')
        for p, mode in [(a, 0o755), (b, 0o700), (target, 0o700)]:
            (p / 'cache/jdks').chmod(mode)
            (p / 'cache/jdks/jdk/A.java').chmod(mode & 0o444)
        (target / '.share-pending').touch()
        c.share(target, [a, b])
        f = target / 'cache/jdks/jdk/A.java'
        self.assertEqual(c.private_size(f), 0)
        self.assertEqual(f.stat().st_mode & 0o777, 0o400)

    @unittest.skipUnless(sys.platform == 'darwin', 'APFS')
    def test_auto_share_preserves_mtime_and_independent_writes(self):
        a = self.project('source')
        b = self.project('target')
        path = 'cache/jdks/jdk/A.java'
        diff = 'cache/deps/g/a/v/B.java'
        (b / diff).write_bytes(b'B' * 8192)
        before = (b / path).stat()
        (b / '.share-pending').touch()
        result = self.maintain()
        self.assertEqual(result['shared'], 3)
        self.assertEqual((b / path).stat().st_mtime_ns, before.st_mtime_ns)
        self.assertNotEqual((a / path).stat().st_ino, (b / path).stat().st_ino)
        self.assertEqual(c.private_size(b / path), 0)
        self.assertEqual((b / diff).read_bytes(), b'B' * 8192)
        self.assertEqual(c.merge_file(a / path, b / path), 0)
        (b / path).write_text('changed')
        self.assertEqual((a / path).read_bytes(), b'A' * 8192)


if __name__ == '__main__':
    unittest.main()
