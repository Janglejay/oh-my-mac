"""Run with python3 scripts/test_lathe_model.py."""
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock


spec = importlib.util.spec_from_file_location("lathe_model", Path(__file__).with_name("lathe-model.py"))
lathe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lathe)


class SourceSyncTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        root = Path(scratch.name)
        self.source, self.build, self.trial = [root / name for name in ("source", "build", "trial")]
        for path in (self.source, self.build, self.trial):
            path.mkdir()
        patch = mock.patch.multiple(lathe, create=True, CHECKOUT=self.source, BUILD_REPO=self.build, TRIAL=self.trial)
        patch.start()
        self.addCleanup(patch.stop)
        self.original = self.source / "Example.java"
        self.mirror = self.build / self.original.name
        self.ledger = self.trial / "managed-inputs.json"
        self.original.write_text("class Example {}\n")
        self.mirror.write_bytes(self.original.read_bytes())
        self.ledger.write_text(json.dumps({self.original.name: lathe.digest(self.original)}))

    @staticmethod
    def replace_content_preserving_mtime(path, old, new):
        info = path.stat()
        path.write_text(path.read_text().replace(old, new))
        os.utime(path, ns=(info.st_atime_ns, info.st_mtime_ns))

    def test_ledger_format_is_preserved_and_unchanged_inputs_are_not_read(self):
        legacy_ledger = self.ledger.read_bytes()
        self.assertFalse(lathe.sync_source())
        self.assertEqual(self.mirror.read_bytes(), self.original.read_bytes())
        self.assertEqual(self.ledger.read_bytes(), legacy_ledger)
        with mock.patch.object(lathe, "hash_file", wraps=lathe.hash_file) as hashing, mock.patch.object(
            lathe, "atomic_json", wraps=lathe.atomic_json
        ) as publish:
            self.assertFalse(lathe.sync_source())
            hashing.assert_not_called()
            publish.assert_not_called()

    def test_corrupt_identity_cache_rehashes_and_protects_the_mirror(self):
        self.assertFalse(lathe.sync_source())
        (self.trial / "managed-input-identities.json").write_text("{")
        self.replace_content_preserving_mtime(self.mirror, "Example", "Changed")
        with self.assertRaisesRegex(RuntimeError, "edited independently"):
            lathe.sync_source()

    def test_source_change_with_preserved_mtime_is_copied_and_deletion_is_reported(self):
        self.assertFalse(lathe.sync_source())
        self.replace_content_preserving_mtime(self.original, "Example", "Changed")
        self.assertFalse(lathe.sync_source())
        self.assertEqual(self.mirror.read_bytes(), self.original.read_bytes())
        self.original.unlink()
        self.assertTrue(lathe.sync_source())
        self.assertFalse(self.mirror.exists())

    def test_mirror_change_with_preserved_mtime_still_refuses_overwrite(self):
        self.assertFalse(lathe.sync_source())
        self.replace_content_preserving_mtime(self.mirror, "Example", "Changed")
        with self.assertRaisesRegex(RuntimeError, "edited independently"):
            lathe.sync_source()
        self.assertEqual(self.mirror.read_text(), "class Changed {}\n")

    def test_source_edit_during_copy_leaves_managed_mirror_intact(self):
        self.assertFalse(lathe.sync_source())
        saved = self.mirror.read_bytes()
        self.original.write_text("class First {}\n")
        copy = lathe.shutil.copy2

        def update_source(source, temporary):
            copy(source, temporary)
            source.write_text("class Latest {}\n")

        with mock.patch.object(lathe.shutil, "copy2", side_effect=update_source):
            with self.assertRaisesRegex(RuntimeError, "Source changed during analysis sync"):
                lathe.sync_source()
        self.assertEqual(self.mirror.read_bytes(), saved)
        self.assertFalse(lathe.sync_source())
        self.assertEqual(self.mirror.read_bytes(), self.original.read_bytes())

    def test_managed_pom_override_remains_compatible_with_cached_source(self):
        self.assertFalse(lathe.sync_source())
        records = json.loads(self.ledger.read_text())
        self.mirror.write_text("class Override {}\n")
        records[self.original.name] = lathe.digest(self.mirror)
        self.ledger.write_text(json.dumps(records))
        self.assertFalse(lathe.sync_source())
        self.assertEqual(self.mirror.read_bytes(), self.original.read_bytes())


class MissingDependencyTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        lathe.SHARED_REPO = Path(scratch.name) / "maven"
        self.repositories = (Path.home() / ".m2/repository", lathe.SHARED_REPO)

    def test_missing_jar_tracks_jar_and_pom_in_both_caches(self):
        coordinate, paths = lathe.missing_dependencies(
            "[INFO] Building example:app:jar:1\n"
            "[WARNING] The POM for example.libs:backend:jar:1.2.3 is missing, no dependency information available\n"
            "[ERROR] dependency: example.libs:backend:jar:1.2.3 (compile)\n"
        )
        self.assertEqual(coordinate, "example.libs:backend:1.2.3")
        self.assertEqual(paths, {
            str(repository / f"example/libs/backend/1.2.3/backend-1.2.3.{extension}")
            for repository in self.repositories for extension in ("jar", "pom")
        })

    def test_missing_classified_jar_watches_unclassified_pom(self):
        coordinate, paths = lathe.missing_dependencies(
            "[ERROR] Could not find artifact example.libs:backend:jar:tests:2.0-SNAPSHOT in local\n"
        )
        self.assertEqual(coordinate, "example.libs:backend:2.0-SNAPSHOT")
        self.assertEqual(paths, {
            str(repository / "example/libs/backend/2.0-SNAPSHOT" / name)
            for repository in self.repositories
            for name in ("backend-2.0-SNAPSHOT-tests.jar", "backend-2.0-SNAPSHOT.pom")
        })

    def test_compilation_failure_does_not_report_missing_artifact(self):
        self.assertEqual(lathe.missing_dependencies(
            "[WARNING] The POM for example:backend:jar:1.0 is missing, no dependency information available\n"
            "[ERROR] Failed to execute goal example:compiler:maven-plugin:1.0 on project example:app:jar:1:\n"
            "[ERROR] cannot find symbol\n"
        ), (None, set()))

    def test_missing_parent_does_not_watch_a_jar(self):
        coordinate, paths = lathe.missing_dependencies(
            "[ERROR] Non-resolvable parent POM: example.libs:parent:pom:1.0 (absent)\n"
        )
        self.assertEqual(coordinate, "example.libs:parent:1.0")
        self.assertEqual(paths, {
            str(repository / "example/libs/parent/1.0/parent-1.0.pom") for repository in self.repositories
        })


if __name__ == "__main__":
    unittest.main()
