"""Run with python3 scripts/test_lathe_model.py."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock


spec = importlib.util.spec_from_file_location("lathe_model", Path(__file__).with_name("lathe-model.py"))
lathe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lathe)


class IncrementalTests(unittest.TestCase):
    def test_java_only_selection_and_full_manifest_guard(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            raw = root / '.lathe'
            (raw / 'one').mkdir(parents=True)
            (raw / 'two').mkdir()
            manifest = raw / 'workspace.json'
            manifest.write_text('{}')
            for name in ('one', 'two'):
                (raw / name / 'lsp-params-classes.json').write_text('{}')
            source = 'one/src/main/java/A.java'
            (root / source).parent.mkdir(parents=True)
            (root / source).touch()
            descriptor = root / 'one/pom.xml'
            descriptor.write_text('<project><groupId>x</groupId><artifactId>a</artifactId>'
                                  '<version>1-SNAPSHOT</version></project>')
            with mock.patch.multiple(lathe, create=True, CHECKOUT=root, SOURCE=root, WORKTREE=root):
                self.assertEqual(lathe.incremental_modules([source], raw), ['one'])
                self.assertFalse(lathe.incremental_modules([source, 'one/pom.xml'], raw))
                self.assertFalse(lathe.incremental_modules(['one/src/main/java/Deleted.java'], raw))
                self.assertIn('Matching source', lathe.snapshot_diagnostic('x:a:1-SNAPSHOT', [descriptor]))
                self.assertIn('Install', lathe.snapshot_diagnostic('x:a:2-SNAPSHOT', [descriptor]))

                def compiler(cmd, cwd, log):
                    self.assertEqual(cmd[-5:], ['-pl', 'one', '-am', '-amd', 'test-compile'])
                    stamp = lathe.time.time_ns() + 1000000
                    os.utime(raw / 'one/lsp-params-classes.json', ns=(stamp, stamp))
                    return 0

                with mock.patch.object(lathe, 'owned', side_effect=compiler):
                    self.assertTrue(lathe.compile_modules(['mvn'], ['one'], raw, None))

                def pruned(cmd, cwd, log):
                    compiler(cmd, cwd, log)
                    (raw / 'two/lsp-params-classes.json').unlink()
                    return 0

                with mock.patch.object(lathe, 'owned', side_effect=pruned):
                    self.assertFalse(lathe.compile_modules(['mvn'], ['one'], raw, None))

    def test_git_worktree_head_is_watched(self):
        with tempfile.TemporaryDirectory() as tmp:
            checkout = Path(tmp).resolve()
            subprocess.run(['git', 'init', '-q', tmp], check=True)
            with mock.patch.multiple(lathe, create=True, SOURCE=checkout, CHECKOUT=checkout, TRIAL=checkout):
                self.assertIn(str(checkout / '.git/HEAD'), lathe.watch_files({'git': True}))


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

    def test_inline_identities_convert_to_digests_without_trusting_stale_stats(self):
        digest = lathe.digest(self.original)
        self.ledger.write_text(json.dumps({self.original.name: [digest, [], []]}))
        changed = set()
        self.assertFalse(lathe.sync_source(changed))
        self.assertFalse(changed)
        self.assertEqual(json.loads(self.ledger.read_text()), {self.original.name: digest})

    def test_source_change_with_preserved_mtime_is_copied_and_deletion_is_reported(self):
        self.assertFalse(lathe.sync_source())
        self.replace_content_preserving_mtime(self.original, "Example", "Changed")
        changed = set()
        self.assertFalse(lathe.sync_source(changed))
        self.assertEqual(changed, {self.original.name})
        self.assertEqual(self.mirror.read_bytes(), self.original.read_bytes())
        self.original.unlink()
        changed.clear()
        self.assertTrue(lathe.sync_source(changed))
        self.assertEqual(changed, {self.original.name})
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


class MavenCaptureTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.worktree = Path(scratch.name)
        self.log = self.worktree / "capture.log"
        self.log.write_text("[ERROR] dependency: old:unused:jar:1.0 (compile)\n")
        self.command = ["mvn", "-o", "-B", "-Dexample=clean", "clean"]
        self.stats = {str(self.worktree / "pom.xml"): "original pom"}
        patch = mock.patch.object(lathe, "WORKTREE", self.worktree, create=True)
        patch.start()
        self.addCleanup(patch.stop)

    def run_capture(self, commands, budget, repaired):
        attempts = iter(commands)

        def owned(command, cwd, log):
            self.assertEqual(cwd, self.worktree)
            self.assertEqual(log, self.log)
            code, output = next(attempts)
            with log.open("a") as stream:
                stream.write(output)
            return code

        with mock.patch.object(lathe, "owned", side_effect=owned) as executable, mock.patch.object(
            lathe, "recover_maven_artifacts", return_value=repaired
        ) as recovery:
            result = lathe.capture_maven(self.command, self.log, self.stats, budget)
        return result, executable, recovery

    def test_recovers_current_failure_without_cleaning_twice(self):
        missing = "[ERROR] dependency: example.libs:backend:jar:1.2.3 (compile)\n"
        success = "[INFO] BUILD SUCCESS\n"
        result, executable, recovery = self.run_capture([(1, missing), (0, success)], 2, True)
        self.assertEqual(result, (0, success, 1))
        recovery.assert_called_once_with(missing, self.stats, self.log, started_ns=mock.ANY)
        self.assertIsInstance(recovery.call_args.kwargs["started_ns"], int)
        self.assertEqual(executable.call_args_list, [
            mock.call([*self.command, "process-test-classes"], self.worktree, self.log),
            mock.call([*self.command[:-1], "process-test-classes"], self.worktree, self.log),
        ])
        self.assertEqual(self.command[-1], "clean")

    def test_exhausted_budget_keeps_latest_missing_dependency(self):
        missing = "[ERROR] dependency: example.libs:backend:jar:1.2.3 (compile)\n"
        transitive = "[ERROR] dependency: example.libs:backend-core:jar:1.2.3 (compile)\n"
        result, executable, recovery = self.run_capture([(1, missing), (1, transitive)], 1, True)
        self.assertEqual(result, (1, transitive, 0))
        self.assertEqual(executable.call_count, 2)
        recovery.assert_called_once_with(missing, self.stats, self.log, started_ns=mock.ANY)

    def test_compilation_failure_does_not_repeat_maven(self):
        error = "[ERROR] COMPILATION ERROR :\n[ERROR] cannot find symbol\n"
        result, executable, _ = self.run_capture([(1, error)], 2, False)
        self.assertEqual(result[:2], (1, error))
        executable.assert_called_once()

    def test_timeout_does_not_recover_from_incomplete_log(self):
        missing = "[ERROR] dependency: example.libs:backend:jar:1.2.3 (compile)\n"
        result, executable, recovery = self.run_capture([(124, missing)], 2, True)
        self.assertEqual(result, (124, missing, 2))
        executable.assert_called_once()
        recovery.assert_not_called()


class MavenRepositoryRecoveryTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.origin = self.home / ".m2/repository"
        self.resources = self.home / "resources"
        self.analysis = self.resources / "vim-trial/m2"
        self.analysis.parent.mkdir(parents=True)
        self.log = self.home / "capture.log"
        self.log.touch()
        version = "2.0-SNAPSHOT"
        self.paths = [Path(f"example/libs/fixture/{version}/fixture-{version}.{suffix}")
                      for suffix in ("pom", "jar")]
        self.failure = f"[ERROR] dependency: example.libs:fixture:jar:{version} (compile)\n"
        for path in self.paths:
            file = self.origin / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(path.name)
        patches = mock.patch.multiple(lathe, create=True, RESOURCES=self.resources, SHARED_REPO=self.analysis)
        patches.start()
        self.addCleanup(patches.stop)
        patches = mock.patch.object(Path, "home", return_value=self.home)
        patches.start()
        self.addCleanup(patches.stop)

    def test_jar_sync_is_independent_and_falls_back_to_a_copy(self):
        path = self.paths[1]
        source, target = self.origin / path, self.analysis / path
        self.assertTrue(lathe.sync_repository_file(source, target, source.stat()))
        self.assertFalse(source.samefile(target))
        self.assertEqual(target.read_bytes(), source.read_bytes())
        self.assertEqual(target.stat().st_mtime_ns, source.stat().st_mtime_ns)
        with mock.patch("lathe_cache.clone", return_value=False) as clone:
            self.assertFalse(lathe.sync_repository_file(source, target, source.stat()))
            clone.assert_not_called()
            target.write_text("local")
            self.assertEqual(source.read_text(), path.name)
            self.assertTrue(lathe.sync_repository_file(source, target, source.stat()))
            clone.assert_called_once()
            self.assertEqual(target.read_bytes(), source.read_bytes())
            self.assertEqual(target.stat().st_mtime_ns, source.stat().st_mtime_ns)

    def test_sync_refuses_links_corrupt_sources_and_a_concurrent_change(self):
        path = self.paths[1]
        source, target = self.origin / path, self.analysis / path
        target.parent.mkdir(parents=True)
        target.write_text("previous")
        linked = self.home / "linked"
        linked.symlink_to(source.parent, target_is_directory=True)
        bad = source.with_name("broken-sources.jar")
        bad.write_bytes(b"not a ZIP")

        def race(src, tmp):
            self.assertFalse(tmp.exists())
            tmp.write_bytes(src.read_bytes())
            src.write_bytes(b"changed")
            return True

        with mock.patch("lathe_cache.clone", side_effect=race) as clone:
            self.assertFalse(lathe.sync_repository_file(bad, target, bad.stat()))
            self.assertFalse(lathe.sync_repository_file(linked / path.name, target, source.stat()))
            self.assertFalse(lathe.sync_repository_file(source, linked / "new.jar", source.stat()))
            clone.assert_not_called()
            with self.assertRaisesRegex(RuntimeError, "Source changed"):
                lathe.sync_repository_file(source, target, source.stat())
            clone.assert_called_once()
        self.assertEqual(target.read_text(), "previous")
        self.assertEqual(list(target.parent.iterdir()), [target])

    def test_compaction_only_merges_idle_identical_mirror_jars(self):
        self.analysis.mkdir()
        for name in ("idle.jar", "open.jar", "busy.jar", "other.jar", "ignore.pom", "ignore.xml"):
            (self.origin / name).write_bytes(b"original")
            (self.analysis / name).write_bytes(b"modified" if name == "other.jar" else b"original")
        (self.analysis / "local.jar").write_bytes(b"unique")
        (self.analysis / "link.jar").symlink_to(self.origin / "idle.jar")
        (self.origin / "link.jar").write_bytes(b"original")
        (self.origin / "alias").symlink_to(self.origin, target_is_directory=True)
        (self.analysis / "alias").mkdir()
        (self.analysis / "alias/idle.jar").write_bytes(b"original")
        target = self.analysis / "idle.jar"
        source = self.origin / "idle.jar"
        os.utime(target, (100, 100))
        before = {p: (p.stat().st_ino, p.read_bytes()) for p in self.analysis.rglob("*") if p.is_file()}
        original = lathe.regular_identity(source.stat())
        size = target.stat().st_blocks * 512

        def clone(src, tmp):
            Path(tmp).write_bytes(src.read_bytes())
            return True

        busy = {str(self.analysis / "open.jar"), str(self.origin / "busy.jar")}
        with mock.patch("lathe_cache.open_paths", return_value=busy), mock.patch("lathe_cache._clone"), \
                mock.patch("lathe_cache.private_size", return_value=size), mock.patch("lathe_cache.clone", side_effect=clone):
            result = lathe.compact_repository(self.resources)
        self.assertEqual(result, {"scanned": 6, "merged": 1, "bytes": size, "open": 2})
        self.assertEqual(lathe.regular_identity(source.stat()), original)
        self.assertEqual(target.stat().st_mtime_ns, 100_000_000_000)
        self.assertFalse(source.samefile(target))
        for file, (inode, content) in before.items():
            self.assertEqual(file.read_bytes(), content)
            self.assertEqual(file.stat().st_ino != inode, file == target)

    def test_compaction_aborts_without_open_file_inventory_or_on_a_linked_root(self):
        self.analysis.mkdir()
        with mock.patch("lathe_cache.open_paths", side_effect=OSError("inventory unavailable")):
            with self.assertRaisesRegex(OSError, "inventory unavailable"):
                lathe.compact_repository(self.resources)
        linked = self.home / "linked"
        linked.symlink_to(self.resources, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "without symlinks"):
            lathe.compact_repository(linked)

    def test_local_snapshot_sync_preserves_project_pom_baseline(self):
        pom = self.home / "pom.xml"
        pom.write_text("<project/>")
        baseline = lathe.file_stat(pom)
        stats = {str(pom): baseline}
        pom.write_text("<project><artifactId>external-change</artifactId></project>")
        with mock.patch.object(lathe, "fetch_missing_releases") as remote:
            self.assertTrue(lathe.recover_maven_artifacts(self.failure, stats, self.log))
        remote.assert_not_called()
        self.assertEqual(stats[str(pom)], baseline)
        self.assertNotEqual(stats[str(pom)], lathe.file_stat(pom))
        for path in self.paths:
            source, target = self.origin / path, self.analysis / path
            self.assertEqual(target.read_bytes(), source.read_bytes())
            self.assertEqual(stats[str(source)], lathe.file_stat(source))
            self.assertEqual(stats[str(target)], lathe.file_stat(target))

    def test_concurrent_copy_is_reused_only_if_newer_than_maven_start(self):
        for path in self.paths:
            lathe.copy_atomic(self.origin / path, self.analysis / path)
        stamps = [(self.analysis / path).stat().st_ctime_ns for path in self.paths]
        stats = {}
        with mock.patch.object(lathe, "fetch_missing_releases") as remote, mock.patch.object(
            lathe, "copy_atomic", wraps=lathe.copy_atomic
        ) as copy:
            self.assertTrue(lathe.recover_maven_artifacts(self.failure, stats, self.log, started_ns=min(stamps)))
            self.assertFalse(lathe.recover_maven_artifacts(self.failure, stats, self.log, started_ns=max(stamps) + 1))
        remote.assert_not_called()
        copy.assert_not_called()


class WatchFileTests(unittest.TestCase):
    def test_watches_inputs_without_descending_into_generated_trees(self):
        with tempfile.TemporaryDirectory() as scratch:
            home = Path(scratch)
            checkout = home / "checkout"
            source = checkout / "app"
            state = home / "lathe"
            kept = [
                checkout / "pom.xml",
                source / "pom.xml",
                source / "module/lombok.config",
            ]
            generated = [
                source / "target/src/pom.xml",
                checkout / "node_modules/plugin/lombok.config",
            ]
            for path in kept + generated:
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            inputs = [
                source / "lombok.config",
                home / ".m2/settings.xml",
                state / lathe.DEPENDENCY_OVERRIDES,
                *(path / ".mvn" / name for path in (source, checkout)
                  for name in ("maven.config", "jvm.config", "extensions.xml")),
            ]
            visited = set()
            native_scandir = os.scandir

            def scandir(path):
                visited.add(Path(path))
                return native_scandir(path)

            with mock.patch.multiple(
                lathe, create=True, CHECKOUT=checkout, SOURCE=source, TRIAL=state
            ), mock.patch.object(Path, "home", return_value=home), mock.patch.object(
                os, "scandir", side_effect=scandir
            ):
                watched = lathe.watch_files({})
            self.assertEqual(watched, sorted(str(path) for path in kept + inputs))
            self.assertIn(source / "module", visited)
            self.assertNotIn(source / "target", visited)
            self.assertNotIn(checkout / "node_modules", visited)


class PublishLiveTests(unittest.TestCase):
    def test_preserves_write_lock_and_publishes_workspace_after_params(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            state = root / "states/project"
            worktree = root / "build"
            source = root / "source"
            live = state / "live"
            raw, destination = worktree / ".lathe", live / ".lathe"
            raw.mkdir(parents=True)
            destination.mkdir(parents=True)
            (state / "capture-result.json").write_text(json.dumps({"build_jdk": str(root / "jdk")}))
            (raw / "workspace.json").write_text(json.dumps({"outputs": [{"path": "target/classes"}]}))
            params = "lsp-params-classes.json"
            (raw / params).write_text(json.dumps({"sourceRoots": [str(worktree / "src")]}))
            (raw / "write.lock").write_text("build writer lock")
            workspace = destination / "workspace.json"
            workspace.write_text("old model")
            lock = destination / "write.lock"
            lock.write_text("live writer lock")
            lock_inode = lock.stat().st_ino
            obsolete = destination / "obsolete.json"
            obsolete.touch()
            published = []
            replace = Path.replace

            def record_replace(src, dst, *args, **kwargs):
                dst = Path(dst)
                if dst.parent == destination:
                    self.assertEqual(workspace.read_text(), "old model")
                    if dst == workspace:
                        expected = {"sourceRoots": [str(source / "src")]}
                        self.assertEqual(json.loads((destination / params).read_text()), expected)
                    published.append(dst.name)
                return replace(src, dst, *args, **kwargs)

            def fail_manifest(src, dst, *args, **kwargs):
                if Path(dst) == workspace:
                    raise OSError("simulated disk failure")
                return replace(src, dst, *args, **kwargs)

            with mock.patch.multiple(
                lathe, create=True, TRIAL=state, WORKTREE=worktree, SOURCE=source, LIVE=live,
                SHARED_REPO=root / "maven", COMMON_ARGS=[]
            ):
                (destination / params).write_text("previous parameters")
                with mock.patch.object(Path, "replace", new=fail_manifest), self.assertRaises(OSError):
                    lathe.publish_live()
                self.assertEqual(workspace.read_text(), "old model")
                self.assertEqual((destination / params).read_text(), "previous parameters")
                self.assertTrue(obsolete.exists())
                with mock.patch.object(Path, "replace", new=record_replace):
                    lathe.publish_live()
            self.assertIn(params, published[:-1])
            self.assertEqual(published[-1], "workspace.json")
            self.assertEqual(lock.stat().st_ino, lock_inode)
            self.assertEqual(lock.read_text(), "live writer lock")
            self.assertFalse(obsolete.exists())
            self.assertFalse((state / "live-staging").exists())
            self.assertEqual(json.loads(workspace.read_text())["workspaceRoot"], str(live))


class PreparationRecoveryTests(unittest.TestCase):
    def test_preparation_publishes_full_model_after_one_offline_retry(self):
        with tempfile.TemporaryDirectory() as tmp:
            sandbox = Path(tmp).resolve()
            home = sandbox / "home"
            source = sandbox / "project"
            source.mkdir()
            descriptor = source / "pom.xml"
            project = ("<project><modelVersion>4.0.0</modelVersion><groupId>fixture</groupId>"
                       "<artifactId>app</artifactId><version>1</version></project>")
            descriptor.write_text(project)
            resources = sandbox / "resources"
            (resources / "vim-trial").mkdir(parents=True)
            (resources / "extension-classpath.txt").write_text(str(resources / "m2/extension.jar"))
            args = SimpleNamespace(state_root=sandbox / "state", worktree_root=sandbox / "trees",
                                   resources=resources, clean=False)
            info = lathe.context(source, None, args)
            paths = {Path(f"fixture/dependency/3.1/dependency-3.1.{ext}") for ext in ("jar", "pom")}
            commands = []

            def fetch(requested, repository, settings, cache_dir):
                self.assertEqual(requested, paths)
                for relative in paths:
                    path = repository / relative
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_bytes(b"fixture")
                return paths, []

            def maven(command, cwd, log):
                commands.append(command)
                self.assertIn("-o", command)
                with log.open("a") as out:
                    if len(commands) == 1:
                        self.assertIn("clean", command)
                        out.write("[ERROR] dependency: fixture:dependency:jar:3.1 (compile)\n")
                        return 1
                    self.assertNotIn("clean", command)
                    self.assertTrue(all((resources / "vim-trial/m2" / p).is_file() for p in paths))
                    (cwd / ".lathe").mkdir(exist_ok=True)
                    (cwd / ".lathe/workspace.json").write_text("{}")
                    out.write("[INFO] BUILD SUCCESS\n")
                    return 0

            with mock.patch.object(Path, "home", return_value=home), mock.patch.multiple(
                lathe, create=True, owned=maven, fetch_missing_releases=fetch, COMMON_ARGS=[]
            ), mock.patch.object(lathe.signal, "signal"):
                result, code = lathe.prepare(info, args)
            self.assertEqual(code, 0, result.get("error"))
            self.assertEqual((len(commands), result["status"], result["partial_model"]), (2, "ready", False))
            self.assertNotIn("missing_dependency", result)
            self.assertEqual(descriptor.read_text(), project)
            self.assertTrue((Path(info["analysis"]) / ".lathe/workspace.json").is_file())
            for repository in (home / ".m2/repository", resources / "vim-trial/m2"):
                for relative in paths:
                    path = repository / relative
                    self.assertEqual(result["input_stats"][str(path)], lathe.file_stat(path))


@unittest.skipUnless(os.environ.get("LATHE_TEST_MAVEN") == "1" and os.environ.get("LATHE_TEST_RESOURCES"),
                     "Requires an isolated offline Lathe Maven installation")
class PartialReactorTests(unittest.TestCase):
    def test_missing_dependency_leaves_independent_module_indexed(self):
        self.run_reactor(True)

    def test_incremental_reactor_retains_sibling(self):
        self.run_reactor(False)

    def run_reactor(self, broken):
        with tempfile.TemporaryDirectory(prefix="lathe-partial-") as tmp:
            root = Path(tmp) / "project"
            root.mkdir()
            pom = '<project xmlns="http://maven.apache.org/POM/4.0.0"><modelVersion>4.0.0</modelVersion>'
            coords = "<groupId>example.latheprobe</groupId><artifactId>parent</artifactId><version>1</version>"
            (root / "pom.xml").write_text(
                pom + coords + "<packaging>pom</packaging><modules>"
                "<module>broken</module><module>healthy</module><module>downstream</module></modules>"
                "<build><plugins><plugin><groupId>org.apache.maven.plugins</groupId>"
                "<artifactId>maven-compiler-plugin</artifactId><version>3.8.1</version>"
                "</plugin></plugins></build></project>"
            )
            dependencies = {
                "broken": ("example.absent", "lathe-missing-fixture", "1.0") if broken else None,
                "healthy": None,
                "downstream": ("example.latheprobe", "broken", "1"),
            }
            for module, dependency in dependencies.items():
                path = root / module
                src = path / "src/main/java/probe"
                src.mkdir(parents=True)
                dep = ""
                if dependency:
                    group, artifact, version = dependency
                    dep = (f"<dependencies><dependency><groupId>{group}</groupId>"
                           f"<artifactId>{artifact}</artifactId><version>{version}</version></dependency></dependencies>")
                (path / "pom.xml").write_text(
                    pom + f"<parent>{coords}</parent><artifactId>{module}</artifactId>{dep}</project>"
                )
                name = module.title()
                (src / f"{name}.java").write_text(f"package probe; public class {name} {{}}")

            cmd = [sys.executable, str(Path(__file__).with_name("lathe-model.py")), "prepare", "--root", str(root),
                   "--resources", os.environ["LATHE_TEST_RESOURCES"],
                   "--state-root", str(Path(tmp) / "lathe")]
            # Keep the fixture independent of the user's home and mirror opt-in.
            env = dict(os.environ, HOME=tmp, _JAVA_OPTIONS=f'-Duser.home="{tmp}"')
            env.pop("LATHE_MAVEN_MIRROR_ID", None)
            env.pop("LATHE_MAVEN_MIRROR_URL", None)
            result = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
            state = json.loads(result.stdout)
            self.assertEqual(result.returncode, 0, "Initial offline capture failed")
            if not broken:
                self.assertFalse(state["partial_model"])
                source = root / "healthy/src/main/java/probe/Healthy.java"
                source.write_text("package probe; public class Healthy { public int value = 1; }")
                result = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
                updated = json.loads(result.stdout)
                self.assertEqual(result.returncode, 0, "Incremental capture failed")
                self.assertEqual(updated.get("incremental_modules"), ["healthy"])
                for name in dependencies:
                    self.assertTrue((Path(state["analysis"]) / ".lathe" / name / "lsp-params-classes.json").is_file())
                # An idle eviction must force a fresh capture even with unchanged sources.
                import lathe_cache
                project = Path(state["state"])
                kinds = {p.name for p in lathe_cache.rebuildable(project)}
                self.assertIn("jdks", kinds)
                self.assertTrue(lathe_cache.evict(project, lathe_cache.last_use(project)))
                self.assertFalse(lathe.model_available(project))
                rebuilt = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
                snapshot = json.loads(rebuilt.stdout)
                self.assertEqual(rebuilt.returncode, 0, "Capture after eviction failed")
                self.assertNotIn("incremental_modules", snapshot)
                self.assertTrue(lathe.model_available(project))
                self.assertEqual({p.name for p in lathe_cache.rebuildable(project)}, kinds)
                self.assertTrue(list((project / "cache/jdks").glob("*/java.base/java/lang/String.java")))
                self.assertTrue(list((project / "cache/type-index").glob("jdks/*/index.json")))
                return
            self.assertTrue(state["partial_model"])
            self.assertEqual(state["missing_dependency"], "example.absent:lathe-missing-fixture:1.0")
            self.assertTrue(state["dependency_watch"])
            live = Path(state["analysis"]) / ".lathe"
            self.assertTrue((live / "healthy/lsp-params-classes.json").is_file())
            self.assertFalse((live / "broken/lsp-params-classes.json").exists())
            self.assertFalse((live / "downstream/lsp-params-classes.json").exists())


if __name__ == "__main__":
    unittest.main()
