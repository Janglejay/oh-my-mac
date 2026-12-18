"""Share immutable Lathe artifacts without sharing writable project paths."""
from pathlib import Path
import contextlib
import ctypes
import fcntl
import hashlib
import json
import os
import re
import stat
import struct
import subprocess
import sys
import tempfile
import time

# Never follow links or fall back to a second physical copy when compacting.
_clone = getattr(ctypes.CDLL(None), 'clonefile', None) if sys.platform == 'darwin' else None
if _clone:
    _clone.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_int)


def clone(src, dst):
    return bool(_clone and _clone(os.fsencode(src), os.fsencode(dst), 1) == 0)


def open_paths():
    result = subprocess.run(['/usr/sbin/lsof', '-nP', '-Fn', '-u', str(os.getuid())],
                            capture_output=True, check=True, timeout=20)
    paths = {os.fsdecode(row[1:]) for row in result.stdout.splitlines() if row.startswith(b'n/')}
    if not paths:
        raise OSError('Cannot determine active files')
    return paths


def stamp(s):
    return s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns


def equal(a, b):
    with open(a, 'rb') as left, open(b, 'rb') as right:
        while True:
            block = left.read(256 * 1024)
            if block != right.read(256 * 1024):
                return False
            if not block:
                return True


def private_size(path):
    # Darwin getattrlist: returned attribute mask + ATTR_CMNEXT_PRIVATESIZE.
    request = struct.pack('=HHIIIII', 5, 0, 0x80000000, 0, 0, 0, 8)
    buf = ctypes.create_string_buffer(40)
    if _getattrlist(os.fsencode(path), request, buf, len(buf), 0x21) != 0:
        return 0
    size, flags, private = struct.unpack_from('=I16xIq', buf.raw)
    return private if size == 32 and flags & 8 else 0


_getattrlist = getattr(ctypes.CDLL(None), 'getattrlist', None)


def merge_file(src, dst):
    """Caller holds the writer lock. Keep distinct inodes and consumer-visible times."""
    a, b = os.lstat(src), os.lstat(dst)
    if (not stat.S_ISREG(b.st_mode) or b.st_mode != a.st_mode or b.st_nlink != 1
            or b.st_size == 0 or a.st_size != b.st_size or a.st_dev != b.st_dev
            or a.st_ino == b.st_ino or a.st_uid != b.st_uid or a.st_gid != b.st_gid
            or b.st_uid != os.getuid() or not _clone or not (private := private_size(dst)) or not equal(src, dst)):
        return 0
    tmp = os.path.join(os.path.dirname(dst), '.lathe-clone-' + str(os.getpid()))
    if not clone(src, tmp):
        return 0
    try:
        if a.st_mtime_ns != b.st_mtime_ns:
            os.utime(tmp, ns=(b.st_atime_ns, b.st_mtime_ns))
        if stamp(os.lstat(src)) != stamp(a) or stamp(os.lstat(dst)) != stamp(b):
            return 0
        os.replace(tmp, dst)
        tmp = None
        return private
    finally:
        if tmp:
            os.unlink(tmp)


def managed(project):
    """Only directories issued by lathe-model, never a checkout or a linked cache."""
    try:
        if (not re.fullmatch('[0-9a-f]{20}', project.name) or project.resolve() != project
                or project.stat().st_uid != os.getuid() or (project / 'identity.json').is_symlink()
                or (project / 'cache').is_symlink() or (project / 'prepare.lock').is_symlink()):
            return None
        info = json.loads((project / 'identity.json').read_text())
        if (info['id'] == project.name == hashlib.sha256(info['source'].encode()).hexdigest()[:20]
                and info['state'] == str(project) and info['cache'] == str(project / 'cache')
                and (project / 'prepare.lock').is_file() and Path(info['source']).is_absolute()):
            return info
    except (OSError, ValueError, AttributeError, TypeError, KeyError):
        pass
    return None


def leased(project):
    for mark in project.glob('.in-use-*'):
        pid = mark.name[8:]
        if not pid.isdigit() or len(pid) > 9:
            return True
        try:
            os.kill(int(pid), 0)
            return True
        except ProcessLookupError:
            continue
        except PermissionError:
            return True
    return False


def in_use(opened, *paths):
    roots = {str(path) for path in paths}
    prefixes = tuple(path + '/' for path in roots)
    return any(p in roots or p.startswith(prefixes) for p in opened)


@contextlib.contextmanager
def idle(project, opened):
    if not managed(project) or leased(project) or in_use(opened, project):
        yield False
        return
    with (project / 'prepare.lock').open('r+') as lock:
        try:
            fcntl.lockf(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            yield False
            return
        yield not leased(project)


def artifacts(cache, kinds):
    # Never include server launchers, locks, live models, source roots or build outputs.
    for kind, pattern in (('jdks', 'jdks/*'), ('deps', 'deps/*/*/*'),
                          ('type-index', 'type-index/jdks/*'), ('type-index', 'type-index/deps/*/*/*')):
        if kind not in kinds:
            continue
        for path in cache.glob(pattern):
            if not path.is_dir() or path.resolve() != path or path.name.startswith('.'):
                continue
            if kind == 'deps' and not (path / '.lathe-source.json').is_file():
                continue
            if kind == 'type-index' and not (path / 'index.json').is_file():
                continue
            yield str(path.relative_to(cache))


def merge_tree(donor, target, stop=lambda: False):
    if donor.resolve() != donor or target.resolve() != target:
        return 0, 0
    count = size = 0
    todo = [(str(donor), str(target))]
    while todo:
        a, b = todo.pop()
        if stop():
            return count, size
        with os.scandir(b) as files:
            for entry in files:
                src = os.path.join(a, entry.name)
                if entry.is_dir(follow_symlinks=False):
                    if os.path.isdir(src) and not os.path.islink(src):
                        todo.append((src, entry.path))
                elif (entry.is_file(follow_symlinks=False) and not entry.name.endswith('.lock')
                      and not entry.name.startswith('.lathe-clone-')):
                    try:
                        shared = merge_file(src, entry.path)
                    except FileNotFoundError:
                        continue
                    if shared:
                        count += 1
                        size += shared
    return count, size


KINDS = ('jdks', 'deps', 'type-index')
DAY = 86400
LIMIT = 64 * 1024 ** 3  # Soft budget for rebuildable trees, including APFS-shared blocks.


def mark(path):
    """Best-effort timestamps must not break a build or follow a shared file."""
    try:
        with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600), 'wb') as f:
            s = os.fstat(f.fileno())
            if stat.S_ISREG(s.st_mode) and s.st_nlink == 1 and s.st_uid == os.getuid():
                os.utime(f.fileno())
                return True
    except OSError:
        pass
    return False


def last_use(d):
    return max(p.lstat().st_mtime for p in (d, d / 'last-used', d / 'state.json', d / 'live',
               d / 'capture-result.json', d / 'cache') if p.exists())


def rebuildable(d):
    for k in KINDS:
        p = d / 'cache' / k
        if p.resolve() != p:
            raise ValueError('Linked cache')
        if p.is_dir():
            if p.stat().st_uid != os.getuid() or p.is_mount():
                raise ValueError('Foreign cache')
            yield p


def footprint(d, previous):
    version = (d / 'state.json').stat().st_mtime_ns
    paths = list(rebuildable(d))
    if not paths:
        return [version, 0]
    if previous and previous[0] == version:
        return previous
    sizes = subprocess.check_output(['/usr/bin/du', '-sk', *paths], timeout=120)
    return [version, 1024 * sum(int(row.split()[0]) for row in sizes.splitlines())]


def reason(d, info, now, over):
    age = now - last_use(d)
    if age >= 30 * DAY:
        return 'expired'
    if age >= 7 * DAY:
        source = Path(info['source'])
        if source.is_relative_to(Path.home() / '.codex/worktrees'):
            try:
                source.stat()
            except FileNotFoundError:
                return 'removed-worktree'
        if over:
            return 'budget'


def evict(d, used):
    # Publish invalidation before detaching anything. Openers fail closed and rebuild.
    paths = {p.name: p.lstat() for p in rebuildable(d)}
    marker = d / '.cache-evicted'
    if not paths or last_use(d) != used or leased(d) or not managed(d):
        return False
    created = None
    try:
        with marker.open('xb') as f:
            created = os.fstat(f.fileno())
    except FileExistsError:
        if marker.is_symlink() or not marker.is_file():
            return False
    if leased(d) or ((d / 'last-used').exists() and (d / 'last-used').stat().st_mtime > used):
        if created and os.path.samestat(created, marker.lstat()):
            marker.unlink()
        return False
    # Bind all moves to the same cache directory, even if a parent gets replaced.
    fd = os.open(d / 'cache', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        with tempfile.TemporaryDirectory(dir=d.parent.parent, prefix='.expired-') as trash:
            for name, expected in paths.items():
                if not os.path.samestat(expected, os.stat(name, dir_fd=fd, follow_symlinks=False)):
                    raise ValueError('Cache changed during eviction')
                os.rename(name, Path(trash) / name, src_dir_fd=fd)
    finally:
        os.close(fd)
    return True


def access_mode(path, rel):
    # Different editor launchers can unpack the same tree under different umasks.
    if rel.startswith('deps/'):
        key = path / '.lathe-source.json'
    elif rel.startswith('type-index/'):
        key = path / 'index.json'
    else:
        key = path.parent
    return stat.S_IMODE(key.lstat().st_mode) if key.exists() else None


def share(d, donors):
    """Only inspect newly captured project caches, outside editor/build latency."""
    since = d / 'last-shared'
    cutoff = since.stat().st_mtime_ns if since.is_file() else 0
    used = last_use(d)
    check = 0
    cancelled = False

    def interrupted():
        nonlocal check, cancelled
        if not cancelled and time.monotonic() >= check:
            check = time.monotonic() + 0.2
            cancelled = leased(d) or last_use(d) != used
        return cancelled

    count = size = 0
    for rel in artifacts(d / 'cache', KINDS):
        if interrupted():
            return count, size
        path = d / 'cache' / rel
        signature = path / 'index.json' if rel.startswith('type-index/') else path
        if signature.stat().st_mtime_ns <= cutoff:
            continue
        mode = access_mode(path, rel)
        for donor in donors:
            origin = donor / 'cache' / rel
            if (donor != d and origin.is_dir() and origin.resolve() == origin
                    and access_mode(origin, rel) == mode):
                n, released = merge_tree(origin, path, interrupted)
                count += n
                size += released
                break
    if not cancelled and last_use(d) == used and not leased(d) and mark(since):
        (d / '.share-pending').unlink(missing_ok=True)
    return count, size


def maintain(root, *, preview=False, opened=None, previous=None, limit=LIMIT):
    """Run under one maintenance lock. Writers always take the per-project lock first."""
    now = time.time()
    report = {'evicted': {}, 'errors': [], 'shared': 0, 'bytes': 0, 'busy': []}
    state = root / 'maintenance.json'
    if previous is None:
        previous = json.loads(state.read_text())['sizes'] if state.is_file() else {}
    projects = {d: info for d in (root / 'projects').iterdir()
                if (info := managed(d)) and (d / 'cache').is_dir()}
    sizes = {}
    for d in projects:
        try:
            sizes[d.name] = footprint(d, previous.get(d.name))
        except (OSError, ValueError, subprocess.SubprocessError):
            report['errors'].append(d.name)
    total = sum(n for _, n in sizes.values())
    opened = open_paths() if opened is None else opened
    ordered = sorted(projects, key=last_use)
    # Expired or lost worktrees count toward the budget before selecting other cold projects.
    for d in sorted(ordered, key=lambda p: not reason(p, projects[p], now, False)):
        if d.name not in sizes or not sizes[d.name][1]:
            continue
        used = last_use(d)
        info = projects[d]
        why = reason(d, info, now, total > limit)
        if not why:
            continue
        locations = [info[k] for k in ('source', 'build') if info.get(k)]
        try:
            with idle(d, opened) as free:
                if not free or in_use(opened, *locations) or last_use(d) != used:
                    report['busy'].append(d.name)
                    continue
                if preview or evict(d, used):
                    report['evicted'][d.name] = why
                    total -= sizes.pop(d.name)[1]
        except (OSError, ValueError):
            report['errors'].append(d.name)
    report['sizes'] = sizes
    if preview:
        return report
    donors = [d for d in reversed(ordered) if d.name in sizes and not (d / '.cache-evicted').exists()]
    for d in donors:
        if not (d / '.share-pending').is_file():
            continue
        try:
            with idle(d, opened) as free:
                if free:
                    n, released = share(d, donors)
                    report['shared'] += n
                    report['bytes'] += released
                else:
                    report['busy'].append(d.name)
        except (OSError, ValueError):
            report['errors'].append(d.name)
    with tempfile.NamedTemporaryFile(mode='w', dir=root, delete=False) as f:
        json.dump(report, f)
    os.replace(f.name, state)
    return report


def run(root, **options):
    if root.resolve() != root or root.stat().st_uid != os.getuid():
        raise ValueError('Invalid Lathe state root')
    with os.fdopen(os.open(root / 'maintenance.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600), 'r+') as lock:
        try:
            fcntl.lockf(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return {'running': True}
        return maintain(root, **options)


if __name__ == '__main__':
    if sys.argv[1:] != ['--auto']:
        sys.exit('Expected --auto')
    os.nice(12)
    time.sleep(2)  # Let the exiting editor and its language server release files.
    run(Path.home() / '.local/state/nvim/lathe')
