"""Fill exact Maven release files from an explicitly trusted HTTPS mirror."""
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import fcntl
import hashlib
import json
import os
import re
import subprocess
import tempfile
import time
from urllib.parse import quote
import xml.etree.ElementTree as ET
import zipfile


MAX_FILES = 16  # At most 256 MiB of artifacts per recovery.
MAX_JAR_BYTES = 16 * 1024 * 1024
MAX_POM_BYTES = 256 * 1024
LOCK_SECONDS = 5
FETCH_SECONDS = 20
COOLDOWN_SECONDS = 120
WORD = re.compile(r'[A-Za-z0-9_][A-Za-z0-9_.+-]{0,127}\Z')
GROUP_PART = re.compile(r'[A-Za-z0-9_][A-Za-z0-9_-]{0,127}\Z')
TIMESTAMP_VERSION = re.compile(r'(?:^|-)\d{8}\.\d{6}-\d+$')


def _release_file(path):
    parts = path.parts
    if path.is_absolute() or len(parts) < 4:
        return False
    artifact, version, name = parts[-3:]
    if not all(GROUP_PART.fullmatch(part) for part in parts[:-3]):
        return False
    if not WORD.fullmatch(artifact) or not WORD.fullmatch(version):
        return False
    if version.upper() in {'LATEST', 'RELEASE'} or 'SNAPSHOT' in version.upper() or TIMESTAMP_VERSION.search(version):
        return False
    stem = f'{artifact}-{version}'
    if name in (stem + '.pom', stem + '.jar'):
        return True
    return name.startswith(stem + '-') and name.endswith('.jar') and WORD.fullmatch(name[len(stem) + 1:-4]) is not None


def _trusted_mirror(settings):
    # A repository or a settings file alone must never opt in to network access.
    mirror_id = os.environ.get('LATHE_MAVEN_MIRROR_ID', '')
    url = os.environ.get('LATHE_MAVEN_MIRROR_URL', '')
    match = re.fullmatch(r'https://([A-Za-z0-9.-]+)(?::443)?/repository/[A-Za-z0-9_-]+/?', url)
    if not WORD.fullmatch(mirror_id) or not match:
        return None
    if any(not label or len(label) > 63 or label.startswith('-') or label.endswith('-')
           for label in match[1].split('.')):
        return None
    root = ET.parse(settings).getroot()
    for node in root.iter():
        node.tag = node.tag.rsplit('}', 1)[-1]
    mirrors = [mirror for mirror in root.findall('./mirrors/mirror') if mirror.findtext('id') == mirror_id]
    if len(mirrors) != 1:
        return None
    mirror = mirrors[0]
    if (len(mirror.findall('id')) != 1 or len(mirror.findall('blocked')) > 1
            or mirror.findtext('blocked', 'false').strip().lower() != 'false'
            or len(mirror.findall('url')) != 1 or mirror.findtext('url', '').strip() != url):
        return None
    return url.rstrip('/')


def _download(url, target, limit, deadline):
    remaining = deadline - time.monotonic()
    if remaining < 0.1:
        raise ValueError('download deadline exceeded')
    try:
        result = subprocess.run(
            ['/usr/bin/curl', '-q', '--silent', '--fail', '--proto', '=https', '--noproxy', '*',
             '--connect-timeout', str(min(3, remaining)), '--max-time', str(min(8, remaining)),
             '--max-filesize', str(limit), '--output', str(target), '--write-out', '%{http_code}', '--config', '-'],
            # Keep the requested coordinates out of the process list.
            input=f'url = "{url}"\n',
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=remaining + 0.1,
        )
    except subprocess.TimeoutExpired as error:
        raise ValueError('download deadline exceeded') from error
    if result.returncode or result.stdout != '200':
        status = result.stdout
        raise ValueError(f'mirror HTTP {status}' if re.fullmatch(r'[1-5]\d\d', status) else 'mirror transfer failed')
    if not target.is_file() or not 0 < target.stat().st_size <= limit:
        raise ValueError('mirror returned an empty or oversized file')


def snapshot_status(coordinate, settings):
    """Read one metadata document from the configured mirror, never install mutable artifacts."""
    fields = coordinate.split(':')
    if len(fields) != 3:
        return 'Snapshot coordinates invalid'
    group, artifact, version = fields
    if (not version.endswith('-SNAPSHOT') or not WORD.fullmatch(version) or not WORD.fullmatch(artifact)
            or not all(GROUP_PART.fullmatch(part) for part in group.split('.'))):
        return 'Snapshot coordinates invalid'
    try:
        mirror = _trusted_mirror(settings)
        if not mirror:
            return 'No trusted Maven mirror configured'
        path = '/'.join([*group.split('.'), artifact, version, 'maven-metadata.xml'])
        with tempfile.TemporaryDirectory(prefix='lathe-metadata-') as tmp:
            target = Path(tmp) / 'metadata.xml'
            _download(f'{mirror}/{quote(path)}', target, MAX_POM_BYTES, time.monotonic() + 3)
            metadata = ET.parse(target).getroot()
        gav = tuple(metadata.findtext(field) for field in ('groupId', 'artifactId', 'version'))
        if metadata.tag == 'metadata' and gav == (group, artifact, version):
            return 'Exact SNAPSHOT metadata found on configured mirror'
        return 'Mirror metadata did not match'
    except (OSError, ValueError, ET.ParseError):
        return 'Snapshot metadata unavailable'


def _sha1(path):
    result = hashlib.sha1()
    with path.open('rb') as artifact:
        for part in iter(lambda: artifact.read(256 * 1024), b''):
            result.update(part)
    return result.hexdigest()


def _verify_pom(file, directory):
    root = ET.parse(file).getroot()
    for node in root.iter():
        node.tag = node.tag.rsplit('}', 1)[-1]
    properties = {node.tag: (node.text or '').strip() for node in root.findall('./properties/*')}
    group = '.'.join(directory.parts[:-2])
    artifact, version = directory.parts[-2:]
    coordinates = (root.findtext('groupId') or root.findtext('parent/groupId') or '',
                   root.findtext('artifactId') or '',
                   root.findtext('version') or root.findtext('parent/version') or '')
    for _ in range(4):
        coordinates = tuple(re.sub(r'\$\{([^}]+)\}', lambda m: properties.get(m[1], m[0]), part)
                            for part in coordinates)
    if root.tag != 'project' or tuple(part.strip() for part in coordinates) != (group, artifact, version):
        raise ValueError('POM coordinates differ from the requested release')


def _verify_jar(file):
    with zipfile.ZipFile(file) as archive:
        entries = archive.infolist()
        if (not entries or len(entries) > 100_000 or sum(entry.file_size for entry in entries) > 128 * 1024**2
                or archive.testzip() is not None):
            raise ValueError('invalid or oversized JAR')


def _download_version(mirror, repository, directory, paths, staging, deadline):
    files = {}
    try:
        for path in sorted(paths, key=lambda path: (path.suffix != '.pom', path)):
            target = repository / path
            if target.resolve() != target:
                raise ValueError('release path changed')
            file = target
            if not target.is_file() or target.stat().st_size == 0:
                if target.exists():
                    raise ValueError('an existing local file prevents recovery')
                file = staging / quote(path.as_posix(), safe='')
                checksum = file.with_name(file.name + '.sha1')
                url = f'{mirror}/{quote(path.as_posix())}'
                _download(url, file, MAX_JAR_BYTES if path.suffix == '.jar' else MAX_POM_BYTES, deadline)
                _download(url + '.sha1', checksum, 512, deadline)
                match = re.fullmatch(r'([0-9a-fA-F]{40})(?:[ \t]+[^\r\n]+)?\s*',
                                     checksum.read_text(encoding='ascii'))
                if not match or match[1].lower() != _sha1(file):
                    raise ValueError('artifact checksum mismatch')
                if path.suffix == '.jar':
                    _verify_jar(file)
                files[path] = file
            if path.suffix == '.pom':
                _verify_pom(file, directory)
    except (OSError, EOFError, ValueError, RuntimeError, ET.ParseError, zipfile.BadZipFile) as error:
        return {}, str(error) if type(error) is ValueError else 'could not verify release files'
    return files, None


def _publish(repository, files):
    published = []
    try:
        # The resolver may see the descriptor before it sees the binary.
        for path, staged in sorted(files.items(), key=lambda item: item[0].suffix != '.pom'):
            target = repository / path
            if target.resolve() != target:
                raise ValueError('release path changed')
            target.parent.mkdir(parents=True, exist_ok=True)
            try:
                os.link(staged, target)
                published.append((target, staged))
            except FileExistsError:
                if not target.is_file() or _sha1(target) != _sha1(staged):
                    raise ValueError('a different local file appeared')
    except (OSError, ValueError) as error:
        for target, staged in reversed(published):
            if target.exists() and target.samefile(staged):
                target.unlink()
        return str(error) if type(error) is ValueError else 'could not write release files'
    return None


def _load_failures(file):
    try:
        failures = json.loads(file.read_text())
        threshold = time.time() - COOLDOWN_SECONDS
        return {key: value for key, value in failures.items()
                if isinstance(value, (int, float)) and threshold <= value <= time.time()}
    except (OSError, ValueError, AttributeError):
        return {}


def _recover(groups, available, repository, settings, cache_dir, messages):
    mirror = _trusted_mirror(settings)
    if mirror is None:
        messages.append('no trusted Maven mirror configured')
        return
    failure_file = cache_dir / 'maven-recovery-failures.json'
    failures = {} if failure_file.is_symlink() else _load_failures(failure_file)
    selected, file_count = [], 0
    for directory, paths in groups.items():
        identifier = hashlib.sha256(f'{mirror}/{directory.as_posix()}'.encode()).hexdigest()
        display = f'release {identifier[:12]}'
        if identifier in failures:
            messages.append(f'{display}: recent recovery failed')
            continue
        if file_count + len(paths) > MAX_FILES:
            messages.append('Maven recovery file limit reached')
            break
        selected.append((directory, paths, identifier, display))
        file_count += len(paths)
    if not selected:
        return
    deadline = time.monotonic() + FETCH_SECONDS
    with tempfile.TemporaryDirectory(prefix='.lathe-release-', dir=repository.parent) as temp:
        staging = Path(temp)
        with ThreadPoolExecutor(max_workers=4) as executor:
            jobs = [executor.submit(_download_version, mirror, repository, directory, paths, staging, deadline)
                    for directory, paths, _, _ in selected]
            for (_, paths, identifier, display), job in zip(selected, jobs):
                files, error = job.result()
                error = error or _publish(repository, files)
                if error:
                    failures[identifier] = time.time()
                    messages.append(f'{display}: {error}')
                else:
                    available.update(paths)
    if failures and not failure_file.is_symlink():
        with tempfile.NamedTemporaryFile(mode='w', prefix='.maven-recovery-', dir=cache_dir, delete=False) as temp:
            pending = Path(temp.name)
            json.dump(dict(sorted(failures.items(), key=lambda item: item[1])[-128:]), temp)
        try:
            pending.replace(failure_file)
        finally:
            pending.unlink(missing_ok=True)


def _local_releases(groups, repository):
    available, missing = set(), {}
    for directory, paths in groups.items():
        if any((repository / path).resolve() != repository / path for path in paths):
            continue
        if paths and all((repository / path).is_file() and (repository / path).stat().st_size > 0 for path in paths):
            available.update(paths)
        else:
            missing[directory] = paths
    return available, missing


def fetch_missing_releases(relative_paths, repository: Path, settings: Path, cache_dir: Path) -> tuple[set[Path], list[str]]:
    """Return verified relative files suitable for an exact Lathe repository sync."""
    available, messages = set(), []
    try:
        if repository.resolve() != repository:
            return available, ['expected a Maven repository path without symlinks']
        groups = defaultdict(set)
        for path in sorted(set(map(Path, relative_paths))):
            if _release_file(path) and (repository / path).resolve() == repository / path:
                artifact, version = path.parts[-3:-1]
                groups[path.parent].update({path, path.with_name(f'{artifact}-{version}.pom')})
        if not groups:
            return available, messages
        available, missing = _local_releases(groups, repository)
        if not missing:
            return available, messages
        if _trusted_mirror(settings) is None:
            return available, ['no trusted Maven mirror configured']
        repository.mkdir(parents=True, exist_ok=True)
        cache_dir.mkdir(parents=True, exist_ok=True)
        flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW
        with os.fdopen(os.open(cache_dir / 'maven-recovery.lock', flags, 0o600)) as lock:
            deadline = time.monotonic() + LOCK_SECONDS
            while True:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if time.monotonic() >= deadline:
                        return available, ['another Maven recovery owns the cache lock']
                    time.sleep(0.05)
            # Recheck files and mirror consent after waiting for a concurrent recovery.
            available, missing = _local_releases(groups, repository)
            if missing:
                _recover(missing, available, repository, settings, cache_dir, messages)
    except (OSError, ValueError, RuntimeError, ET.ParseError):
        messages.append('Maven recovery configuration or cache is unavailable')
    return available, messages
