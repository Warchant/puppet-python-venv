# frozen_string_literal: true

require 'json'
require 'digest'
require 'set'
require 'find'
require 'fileutils'
require 'securerandom'
require 'puppet/util/package'

Puppet::Type.type(:python_venv).provide(:pip) do
  desc <<-DESC
    Manages Python virtual environments using python3 -m venv and pip.

    Correctness model:
    * The venv is "done" only when the commit marker (.requirements_state) exists,
      matches the declared inputs, and verification passes.
    * Any change or failed check builds a new venv: requirements are installed, data is
      flushed to disk, every installed file is verified against its RECORD sha256, and
      only then the marker is written atomically.
    * atomic => true (default): the path is a symlink to a build in .<name>.builds/; the
      new venv is built there and the symlink is switched with one rename once it is
      committed. Applications see the old venv or the new one, never a partial one; a
      failed build leaves the old venv in place.
    * atomic => false: the venv is deleted (marker first) and built in place.
    * incremental => true (default with atomic => true): when only requirements were added or
      changed, the new build starts as a copy of the active venv, and pip installs only
      the difference. A failed install keeps the copy, and the next run continues in it
      (downloads that are complete come from the pip cache).
      Every other case, and every other failure, builds from scratch.
    * wheel_dir => <dir>: packages are installed only from that directory. Before an
      install, pip resolves the requirements, and each file that is missing is
      downloaded to a temporary file, checked, and renamed into the directory. A
      download that stops continues at the next run.
    * Every check fails closed: an error while checking is treated as "out of sync".
  DESC

  commands python3: 'python3'

  const_set(:STATE_FORMAT, 2)
  const_set(:LEGACY_STATE, :legacy_state)
  const_set(:REQUIREMENTS_CHANGED, 'declared requirements changed')
  const_set(:LEFTOVERS, 'an interrupted run left an old or unfinished venv')
  # Runs that can continue one upgrade in a copy. After that the copy is deleted and
  # the venv is built from scratch, so a copy that can never be installed does not stay.
  const_set(:MAX_INCREMENTAL_ATTEMPTS, 3)
  # `pip install --dry-run --report` exists from this pip version on
  const_set(:MIN_PIP_FOR_WHEEL_DIR, '22.2')
  # The first pip that resolves requirements without a download of whole files, when the
  # index has no metadata files. An older pip downloads each wheel completely for that,
  # and cannot continue after a network failure.
  const_set(:RESOLVER_PIP, '25.3')
  # Name prefix in builds_dir of a venv directory that a symlink replaces
  const_set(:RETIRED_PREFIX, 'retired-')
  # wheel_dir could not be filled (network, index). The next run continues; a new venv
  # does not help, so this error starts no second build and does not count as an attempt.
  const_set(:DownloadError, Class.new(Puppet::Error))
  # The same, but another run would get the same answer (no login, no access, a bad certificate)
  const_set(:RefusedError, Class.new(self::DownloadError))
  # The disk is full. Another build would fill it again, and could download everything again
  const_set(:DiskFull, Class.new(Puppet::Error))
  # The start of the name of an old build that could not be deleted
  const_set(:SET_ASIDE, 'undeletable-')
  # A new build needs this much space, in sizes of the active venv
  const_set(:SPACE_FACTOR, 1.1)
  # Linux system call renameat2: its number by CPU, and two values from its headers
  const_set(:RENAMEAT2, { 'x86_64' => 316, 'aarch64' => 276, 'arm' => 382 }.freeze)
  const_set(:AT_FDCWD, -100)
  const_set(:RENAME_EXCHANGE, 2)

  # The same call through the C library, which knows the number for each CPU (glibc 2.28).
  # argv: the two paths.
  const_set(:EXCHANGE_SCRIPT, <<~'PYTHON')
import ctypes, os, sys
first, second = [os.fsencode(p) for p in sys.argv[1:]]
libc = ctypes.CDLL(None, use_errno=True)
if libc.renameat2(-100, first, -100, second, 2) != 0:
    sys.exit(os.strerror(ctypes.get_errno()))
PYTHON

  # Verifies every installed distribution in the venv against its dist-info/RECORD.
  # A distribution with an egg-info (from `setup.py install`, which pip before 23.1 can
  # use) has no hashes and sizes. For it, each file in installed-files.txt must exist, and
  # `unhashed` gives the size of each file. The commit marker keeps these sizes, so later
  # checks find a truncated file there too.
  # Runs with the venv interpreter in isolated mode; stdlib only, Python 3.5+ syntax.
  # argv: <mode: size|hash> <venv path>. Prints one JSON object; exit 0 only when ok.
  const_set(:VERIFY_SCRIPT, <<-'PYTHON')
import base64, csv, hashlib, json, os, re, stat, sys
from email.parser import HeaderParser

MAX_ERRORS = 50


def canonical(meta):
    """Pure: name==version (PEP 503), or None"""
    name, version = meta.get('Name'), meta.get('Version')
    return '%s==%s' % (re.sub(r'[-_.]+', '-', name).lower(), version) if name and version else None


def read_egg_info(path):
    """(name==version or None, files) of a legacy distribution; an egg-info can be one file."""
    is_dir = os.path.isdir(path)
    with open(os.path.join(path, 'PKG-INFO') if is_dir else path, encoding='utf-8') as f:
        dist = canonical(HeaderParser().parse(f))
    listed = os.path.join(path, 'installed-files.txt')
    if not is_dir or not os.path.isfile(listed):
        return dist, []
    with open(listed, encoding='utf-8') as f:
        names = [n for n in f.read().splitlines() if n and not n.endswith('.pyc')]
    return dist, [os.path.normpath(os.path.join(path, n)) for n in names]


def main():
    mode, venv = sys.argv[1], sys.argv[2]
    only = sys.argv[3] if len(sys.argv) > 3 else None  # check the files of this distribution only
    errors = []
    dists = []
    legacy = []
    unhashed = {}
    files = 0

    def err(msg):
        errors.append(msg)

    prefix = os.path.realpath(sys.prefix)
    if prefix != os.path.realpath(venv):
        err('interpreter prefix %s is not the venv %s' % (prefix, venv))
    if sys.prefix == getattr(sys, 'base_prefix', sys.prefix):
        err('interpreter is not running inside a venv')

    pyver = 'python%d.%d' % sys.version_info[:2]
    roots = []
    for lib in ('lib', 'lib64'):
        root = os.path.join(sys.prefix, lib, pyver, 'site-packages')
        if os.path.isdir(root) and os.path.realpath(root) not in roots:
            roots.append(os.path.realpath(root))
    if not roots:
        err('no site-packages directory for %s' % pyver)

    for root in roots:
        for entry in sorted(os.listdir(root)):
            path = os.path.join(root, entry)
            if only and entry.split('-')[0].lower() != only:
                continue
            if entry.endswith('.egg-info'):
                try:
                    dist, targets = read_egg_info(path)
                    if not dist:
                        err('%s: PKG-INFO has no Name/Version' % path)
                        continue
                    for target in targets:
                        if os.path.isdir(target):  # the list can have directories too
                            continue
                        files += 1
                        if not os.path.isfile(target):
                            err('%s: missing or not a regular file' % target)
                            continue
                        # relative to the real path: the same in a build and through the symlink
                        unhashed[os.path.relpath(target, prefix)] = os.path.getsize(target)
                except (OSError, ValueError) as e:
                    err('%s: cannot read metadata: %s' % (path, e))
                    continue
                dists.append(dist)
                legacy.append(dist)
                continue
            if not entry.endswith('.dist-info'):
                continue
            try:
                with open(os.path.join(path, 'METADATA'), encoding='utf-8') as f:
                    dist = canonical(HeaderParser().parse(f))
                if not dist:
                    err('%s: METADATA has no Name/Version' % path)
                    continue
                dists.append(dist)
                with open(os.path.join(path, 'RECORD'), encoding='utf-8', newline='') as f:
                    rows = [r for r in csv.reader(f) if r]
            except (OSError, ValueError, csv.Error) as e:
                err('%s: cannot read metadata: %s' % (path, e))
                continue
            if not rows:
                err('%s: RECORD is empty' % path)
            for row in rows:
                if len(row) != 3:
                    err('%s: malformed RECORD row %r' % (path, row))
                    continue
                rel, digest, size = row
                target = os.path.normpath(os.path.join(root, rel))  # an absolute path stays as it is
                files += 1
                try:
                    st = os.stat(target)
                except OSError as e:
                    err('%s: missing (%s)' % (target, e.strerror))
                    continue
                if not stat.S_ISREG(st.st_mode):
                    err('%s: not a regular file' % target)
                    continue
                # pip compiles .pyc files after unpacking and records them without hash and
                # size. A .pyc shipped in the wheel (numpy 1.26.4) keeps its wheel row, but pip
                # compiles it again, so its content never matches that row.
                if rel.endswith('.pyc'):
                    continue
                if size and int(size) != st.st_size:
                    err('%s: size %d, expected %s' % (target, st.st_size, size))
                    continue
                if mode != 'hash' or not digest:
                    continue
                algo, _, expected = digest.partition('=')
                try:
                    h = hashlib.new(algo)
                    with open(target, 'rb') as f:
                        for chunk in iter(lambda: f.read(1 << 20), b''):
                            h.update(chunk)
                except (OSError, ValueError) as e:
                    err('%s: cannot hash: %s' % (target, e))
                    continue
                actual = base64.urlsafe_b64encode(h.digest()).rstrip(b'=').decode('ascii')
                if actual != expected:
                    err('%s: %s mismatch' % (target, algo))

    if only and not dists:
        err('%s is not installed' % only)
    # pip takes the hash of a script from the disk after it wrote it, so RECORD can have the hash of
    # an empty file. No RECORD has the activate scripts.
    bindir = os.path.join(prefix, 'bin')
    for name in sorted(os.listdir(bindir)):
        path = os.path.join(bindir, name)
        if name.startswith('.') or not os.path.isfile(path) or os.path.getsize(path):
            continue
        if not any(e.startswith(path + ': ') for e in errors):
            err('%s: empty file' % path)

    return {
        'ok': not errors,
        'mode': mode,
        'python': '%d.%d' % sys.version_info[:2],
        'executable': os.path.realpath(sys.executable),
        'distributions': sorted(dists),
        'legacy': sorted(legacy),
        'unhashed': unhashed,
        'files': files,
        'error_count': len(errors),
        'errors': errors[:MAX_ERRORS],
    }


try:
    result = main()
except Exception as e:  # fail closed on anything unexpected
    result = {'ok': False, 'error_count': 1, 'errors': ['verifier crashed: %r' % (e,)]}
sys.stdout.write(json.dumps(result))
sys.exit(0 if result['ok'] else 1)
  PYTHON

  # Makes a copied venv usable at a new path. A venv is not relocatable: scripts in bin/
  # have the absolute venv path in their shebang, and activate scripts and pyvenv.cfg
  # contain it too. pip records the hash of each script in RECORD, so the RECORD rows of
  # rewritten files are updated; otherwise verification in hash mode fails.
  # Stdlib only, Python 3.5+ syntax. argv: <venv dir> <old venv path> <new venv path>.
  # Prints one JSON object; exit 0 only when ok.
  const_set(:RELOCATE_SCRIPT, <<-'PYTHON')
import base64, csv, hashlib, io, json, os, re, shutil, sys


def replace_file(path, data):
    tmp = path + '.relocate.tmp'
    with open(tmp, 'wb') as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    with open(tmp, 'rb') as f:  # RECORD gets the hash of what is on the disk, so compare it here
        if f.read() != data:
            raise OSError('%s does not have the data that was written to it' % tmp)
    shutil.copymode(path, tmp)
    os.replace(tmp, path)


def rewrite(path, src, dst, whole):
    with open(path, 'rb') as f:
        data = f.read()
    if whole:
        # Only a complete path: /opt/py must not change /opt/python3.11 or /srv/opt/py
        new = re.sub(br'(?<![\w.+@~/\x80-\xff-])' + re.escape(src) + br'(?![\w.+@~\x80-\xff-])', lambda m: dst, data)
    else:
        # pip writes one shebang line, or for a long path a /bin/sh line and an exec line
        lines = data.split(b'\n', 2)
        if lines[0].startswith(b'#!' + src + b'/'):
            lines[0] = lines[0].replace(src, dst)
        elif len(lines) > 1 and lines[0] == b'#!/bin/sh' and lines[1].startswith(b"'''exec'"):
            lines[1] = lines[1].replace(src, dst)
        new = b'\n'.join(lines)
    if new == data:
        return False
    replace_file(path, new)
    return True


def site_packages(venv):
    roots = []
    for lib in ('lib', 'lib64'):
        base = os.path.join(venv, lib)
        if not os.path.isdir(base):
            continue
        for py in sorted(os.listdir(base)):
            root = os.path.join(base, py, 'site-packages')
            if os.path.isdir(root) and os.path.realpath(root) not in roots:
                roots.append(os.path.realpath(root))
    return roots


def update_record(root, record, changed):
    with open(record, encoding='utf-8', newline='') as f:
        text = f.read()
    rows = [r for r in csv.reader(io.StringIO(text, newline='')) if r]
    dirty = False
    for row in rows:
        if len(row) != 3:
            continue
        target = os.path.normpath(os.path.join(root, row[0]))  # an absolute path stays as it is
        if os.path.realpath(target) not in changed:
            continue
        with open(target, 'rb') as f:
            data = f.read()
        if row[1]:
            algo = row[1].partition('=')[0]
            digest = hashlib.new(algo, data).digest()
            row[1] = algo + '=' + base64.urlsafe_b64encode(digest).rstrip(b'=').decode('ascii')
        if row[2]:
            row[2] = str(len(data))
        dirty = True
    if not dirty:
        return False
    out = io.StringIO(newline='')
    csv.writer(out, lineterminator='\r\n' if '\r\n' in text else '\n').writerows(rows)
    replace_file(record, out.getvalue().encode('utf-8'))
    return True


def main():
    venv = os.path.realpath(sys.argv[1])
    src, dst = os.fsencode(sys.argv[2]), os.fsencode(sys.argv[3])
    changed = set()

    bindir = os.path.join(venv, 'bin')
    for name in sorted(os.listdir(bindir)):
        path = os.path.join(bindir, name)
        if os.path.islink(path) or not os.path.isfile(path):
            continue
        if rewrite(path, src, dst, name.lower().startswith('activate')):
            changed.add(os.path.realpath(path))
    rewrite(os.path.join(venv, 'pyvenv.cfg'), src, dst, True)

    records = 0
    for root in site_packages(venv):
        for entry in sorted(os.listdir(root)):
            record = os.path.join(root, entry, 'RECORD')
            if entry.endswith('.dist-info') and os.path.isfile(record):
                records += 1 if update_record(root, record, changed) else 0
    return {'ok': True, 'rewritten': len(changed), 'records': records}


try:
    result = main()
except Exception as e:  # fail closed on anything unexpected
    result = {'ok': False, 'errors': ['relocation crashed: %r' % (e,)]}
sys.stdout.write(json.dumps(result))
sys.exit(0 if result['ok'] else 1)
  PYTHON

  # Stores the files of a pip resolver report in wheel_dir.
  # * Reliable: a file gets its name in wheel_dir only after its hash from the report is
  #   correct; without a hash, after the archive reads to its end with correct checksums.
  # * Atomic: download to .incoming/<key>.part, fsync, rename, fsync the directory.
  # * Incremental: a file that is present is not fetched again, and a file with a hash is
  #   taken from the HTTP cache of pip if it is there. A .part file stays after a failure
  #   and continues with an HTTP Range request, also at a later run.
  # * Login: pip removes the login from the URLs in the report. The script takes it from
  #   the same places as pip: the package sources in pip_args (in the environment variable
  #   PYTHON_VENV_SOURCES, as a command line is visible to all users), the pip
  #   configuration, and .netrc. A login goes only to the scheme, host and port that it
  #   is for, also after a redirect.
  # * With --pip in place of the report: stores the newest pip for this python. A venv starts
  #   with the pip that python has, which can be too old to resolve on a bad link.
  # Stdlib only. argv: <wheel_dir> <report.json or --pip> <ca file or ''> [<attempts> <backoff s>].
  # Prints one JSON object; exit 0 only when every file is present.
  const_set(:FETCH_SCRIPT, <<-'PYTHON')
import ast, base64, errno, functools, gzip, hashlib, json, netrc, os, re, shutil, ssl, subprocess, sys, tarfile, time, zipfile, zlib
from html.parser import HTMLParser
from http.client import HTTPException
from urllib.error import HTTPError
from urllib.parse import unquote, urljoin, urlsplit, urlunsplit
from urllib.request import BaseHandler, HTTPSHandler, Request, build_opener

CHUNK = 1 << 20
TIMEOUT = 60          # seconds without data before a request fails
MAX_ATTEMPTS = 10     # requests in sequence for one file that make no progress
PAGE_ATTEMPTS = 5     # requests for an index page
PROGRESS = 1 << 16    # a request makes progress if the part file grows by this
MAX_REQUESTS = 500    # requests for one file in one run
SHORT_TRY = 2         # attempts for a file or a page after another one gave up: the network
                      # is probably down, and the run must not wait again for each file
MAX_BACKOFF = 30      # seconds
STALE_PART = 7 * 24 * 3600
ALGORITHMS = {a for a in hashlib.algorithms_available if not a.startswith('shake')}  # shake has no fixed length
PYPI = 'https://pypi.org/simple'  # the index of pip when none is configured


class Fatal(Exception):
    pass


class Refused(Fatal):
    """Another run would get the same answer."""


class NotThere(Refused):
    pass


class DiskFull(Fatal):
    pass


def is_hex(digest):
    """Pure: a digest is part of a file name, so it must not have other characters."""
    return isinstance(digest, str) and re.match(r'[0-9a-fA-F]+\Z', digest) is not None


def plan(report):
    """Pure: the files to store, the entries that are not files, and the errors."""
    items, skipped, errors = [], [], []
    for entry in report.get('install', []):
        info = entry.get('download_info') or {}
        url = info.get('url') or ''
        archive = info.get('archive_info')
        if archive is None:  # a directory or a VCS checkout: there is no file to store
            skipped.append(url)
            continue
        parts = urlsplit(url)
        name = unquote(parts.path.rsplit('/', 1)[-1])
        if (not name or name.startswith('.') or '/' in name or '\\' in name
                or parts.scheme not in ('http', 'https', 'file')):
            errors.append('%s: not a file that can be stored' % url)
            continue
        hashes = dict(archive.get('hashes') or {})
        if not hashes and '=' in (archive.get('hash') or ''):
            algo, _, digest = archive['hash'].partition('=')
            hashes[algo] = digest
        usable = sorted(a for a in hashes if a in ALGORITHMS)
        algo = 'sha256' if 'sha256' in usable else (usable[0] if usable else None)
        if algo and not is_hex(hashes[algo]):
            errors.append('%s: not a hash: %r' % (name, hashes[algo]))
            continue
        items.append({'name': name, 'url': url, 'algo': algo, 'digest': hashes[algo].lower() if algo else None,
                      'local': unquote(parts.path) if parts.scheme == 'file' else None})
    return items, skipped, errors


def origin(url):
    """Pure: (scheme, host, port)"""
    parts = urlsplit(url)
    return parts.scheme, parts.hostname, parts.port or {'http': 80, 'https': 443}.get(parts.scheme)


def without_login(url):
    """Pure: urllib cannot open a URL with a login; the class Login adds it as a header."""
    parts = urlsplit(url)
    return urlunsplit(parts._replace(netloc=parts.netloc.rpartition('@')[2]))


def parse_pip_args(args):
    """Pure: (option, URL) of each package source in pip arguments, the last one first: pip
    uses the last --index-url."""
    names = {'-i': 'index-url', '-f': 'find-links'}
    sources, option = [], None
    for arg in args:
        if option:
            sources.append((option, arg))
            option = None
        elif arg.startswith('--') and '=' in arg:
            name, _, value = arg.partition('=')
            sources.append((name[2:], value))
        else:
            option = names.get(arg, arg[2:])
    return sources[::-1]


def parse_pip_config(text):
    """Pure: (option, URL) of each package source in the output of `pip config list`, in the
    order of priority for `pip install`: PIP_* variables, [install], [global]."""
    sources = {':env:': [], 'install': [], 'global': []}
    for line in text.splitlines():
        key, _, value = line.partition('=')
        section, _, option = key.partition('.')
        if section not in sources or option not in ('index-url', 'extra-index-url', 'find-links'):
            continue
        try:
            sources[section] += [(option, url) for url in str(ast.literal_eval(value)).split()]
        except (ValueError, SyntaxError):
            pass
    return sources[':env:'] + sources['install'] + sources['global']


def index_logins(urls):
    """Pure: (origin, path, user, password) of each URL that has a login."""
    logins = []
    for url in urls:
        try:
            parts = urlsplit(url)
            if parts.scheme in ('http', 'https') and parts.username is not None:
                logins.append((origin(url), parts.path, unquote(parts.username), unquote(parts.password or '')))
        except ValueError:  # not a URL, for example a bad port
            pass
    return logins


def index_login(url, logins):
    """Pure: (user, password) of the index that this file is from, or None.

    Of more than one login for the same origin, the one with the longest common path."""
    path = urlsplit(url).path
    same = [n for n in logins if n[0] == origin(url)]
    best = max(same, key=lambda n: os.path.commonprefix([n[1], path]).rfind('/'), default=None)
    return best and best[2:]


def netrc_login(host):
    """(user, password) from .netrc, or None. As pip, ignores a file that it cannot read."""
    names = [os.environ['NETRC']] if os.environ.get('NETRC') else ['~/.netrc', '~/_netrc']
    path = next((f for f in map(os.path.expanduser, names) if os.path.isfile(f)), None)
    try:
        entry = netrc.netrc(path).authenticators(host) if path else None
    except (netrc.NetrcParseError, OSError, ValueError):
        return None
    return (entry[0] or '', entry[2] or '') if entry else None


@functools.lru_cache(maxsize=None)  # a start of pip can need a second
def pip_output(*args):
    """The output of a pip command that uses no network, or None if it fails."""
    try:
        done = subprocess.run([sys.executable, '-I', '-m', 'pip'] + list(args),
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=TIMEOUT)
    except (OSError, subprocess.SubprocessError):
        return None
    return done.stdout.decode('utf-8', 'replace') if done.returncode == 0 else None


def pip_sources():
    """(option, URL) of the package sources of pip: pip_args, PIP_* variables, config files."""
    args = json.loads(os.environ.get('PYTHON_VENV_SOURCES') or '[]')
    return parse_pip_args(args) + parse_pip_config(pip_output('config', 'list') or '')


def no_index():
    """Did the user turn the indexes off? `--no-index` in pip_args, PIP_NO_INDEX, or the pip configuration."""
    on = ('1', 'true', 'yes', 'on')
    if os.environ.get('PYTHON_VENV_NO_INDEX') or os.environ.get('PIP_NO_INDEX', '').strip().lower() in on:
        return True
    for line in (pip_output('config', 'list') or '').splitlines():
        key, _, value = line.partition('=')
        if key.partition('.')[2] == 'no-index' and value.strip().strip('\'"').lower() in on:
            return True
    return False


class Links(HTMLParser):
    """The links of an index page (PEP 503), as dicts of their attributes."""

    def __init__(self, text):
        super().__init__()
        self.found = []
        try:
            self.feed(text)
        except (AssertionError, NotImplementedError):  # broken markup: keep the links before it
            pass

    def handle_starttag(self, tag, attrs):
        if tag == 'a':
            self.found.append(dict(attrs))


def supports(requires, python):
    """Pure: does a requires-python text allow this python (a tuple of 3)? Unknown text: no."""
    for spec in (requires or '').replace(' ', '').split(','):
        m = re.match(r'(>=|<=|==|!=|>|<)(\d+(?:\.\d+)*)(\.\*)?$', spec)
        if not m:
            if spec:
                return False
            continue
        want = tuple(int(n) for n in m.group(2).split('.'))
        have = python[:len(want)] if m.group(3) else python
        want = want if m.group(3) else (want + (0, 0))[:3]
        if not {'>=': have >= want, '<=': have <= want, '==': have == want,
                '!=': have != want, '>': have > want, '<': have < want}[m.group(1)]:
            return False
    return True


def newest_pip(links, page, python):
    """Pure: (version, report entry) of the newest pip wheel for this python, or None."""
    found = []
    for link in links:
        try:
            url, _, fragment = urljoin(page, link.get('href') or '').partition('#')
        except ValueError:  # not a URL
            continue
        m = re.match(r'pip-(\d{1,9}(?:\.\d{1,9})*)-py3-none-any\.whl$', url.rsplit('/', 1)[-1])
        algo, _, digest = fragment.partition('=')
        if m and 'data-yanked' not in link and supports(link.get('data-requires-python'), python):
            info = {'url': url, 'archive_info': {'hashes': {algo: digest}}}
            found.append((tuple(int(n) for n in m.group(1).split('.')), {'download_info': info}))
    return max(found, key=lambda n: n[0], default=None)


def read_page(opener, url, attempts, base):
    """The text of an index page. Bound: at most `attempts` requests."""
    last = None
    for attempt in range(attempts):
        if attempt:
            time.sleep(backoff(attempt - 1, base))
        try:
            with opener.open(Request(url, headers={'Accept': 'text/html', 'Accept-Encoding': 'gzip'}), timeout=TIMEOUT) as resp:
                data = resp.read()
                data = gzip.decompress(data) if resp.headers.get('Content-Encoding') == 'gzip' else data
                return data.decode('utf-8', 'replace')
        except HTTPError as e:
            last = e
            if e.code < 500 and e.code not in (408, 429):
                raise (NotThere if e.code in (404, 410) else Refused)(http_error(e))
        except (OSError, EOFError, zlib.error, HTTPException) as e:
            if is_certificate_error(e):
                raise Refused(certificate_error(e))
            last = e
    raise Fatal('%s: %s' % (type(last).__name__, last))


def find_pip(opener, sources, attempts, base):
    """The report entry for the newest pip on the indexes of pip, or None. An index without
    pip is normal; an error counts only when no index has pip."""
    if no_index():
        return None
    index = [url for option, url in sources if option == 'index-url'][:1]
    if not index and pip_output('config', 'list') is None:  # not PyPI: the user can have another index
        raise Refused('`pip config list` failed, so the index is not known; set --index-url in pip_args')
    index = index or [PYPI]
    pages = [without_login(url).rstrip('/') + '/pip/' for url in index + [url for option, url in sources if option == 'extra-index-url']]
    found, errors, refused = [], [], True
    for page in pages:
        if urlsplit(page).scheme not in ('http', 'https'):
            continue
        try:
            text = read_page(opener, page, SHORT_TRY if errors else min(PAGE_ATTEMPTS, attempts), base)
            newest = newest_pip(Links(text).found, page, sys.version_info[:3])
            found += [newest] if newest else []
        except NotThere:
            pass
        except Fatal as e:
            errors.append('%s: %s' % (urlsplit(page).hostname, e))
            refused = refused and isinstance(e, Refused)
    if errors and not found:
        raise (Refused if refused else Fatal)('; '.join(errors))
    return max(found, key=lambda n: n[0])[1] if found else None


def cached_file(cache_dir, url):
    """Pure: where pip (23.3 and newer) keeps the content of this URL. This is not a public
    interface of pip: if it changes, the file is not found there, and is downloaded."""
    key = hashlib.sha224(url.partition('#')[0].encode('utf-8')).hexdigest()
    return os.path.join(cache_dir, 'http-v2', *(list(key[:5]) + [key + '.body']))


def copy_from_pip_cache(item, part):
    """True when the part file is now the complete file. Only for a file with a hash: without
    one, a new file with the same URL cannot be told from the old one in the cache."""
    if not item['digest']:
        return False
    body = cached_file((pip_output('cache', 'dir') or '').strip(), item['url'])
    if not os.path.isfile(body) or check(body, item):
        return False
    shutil.copyfile(body, part)
    with open(part, 'rb+') as f:
        os.fsync(f.fileno())
    return True


class Login(BaseHandler):
    """Adds the login to a request. urllib calls it again for each redirect, and does not
    copy an unredirected header: a login never goes to another host."""

    def __init__(self, logins):
        self.logins = logins

    def http_request(self, req):
        login = index_login(req.full_url, self.logins) or netrc_login(origin(req.full_url)[1])
        if login:
            token = base64.b64encode(('%s:%s' % login).encode('utf-8')).decode('ascii')
            req.add_unredirected_header('Authorization', 'Basic ' + token)
        return req

    https_request = http_request


def is_certificate_error(e):
    """Pure: a new request does not solve it. urllib puts the error of ssl in `reason`."""
    return isinstance(getattr(e, 'reason', e), ssl.CertificateError)


def certificate_error(e):
    return '%s; for an index with a private CA, set --cert in pip_args' % getattr(e, 'reason', e)


def http_error(e):
    """Pure: text for an HTTP error that a new request does not solve."""
    if e.code in (401, 403):
        return 'HTTP %d: the server refused the login, or needs one (index URL or .netrc)' % e.code
    return 'HTTP %d' % e.code


def backoff(attempt, base):
    """Pure: seconds to wait after a failed attempt (0-based)."""
    return min(base * (2 ** attempt), MAX_BACKOFF)


def file_digest(path, algo):
    h = hashlib.new(algo)
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(CHUNK), b''):
            h.update(chunk)
    return h.hexdigest()


def archive_error(path, name):
    """None when the archive reads to its end with correct checksums."""
    try:
        if name.endswith(('.whl', '.zip')):
            with zipfile.ZipFile(path) as z:
                bad = z.testzip()
            return 'bad checksum in %s' % bad if bad else None
        if name.endswith(('.tar.gz', '.tgz')):
            with gzip.open(path, 'rb') as f:
                while f.read(CHUNK):
                    pass
            return None
        with tarfile.open(path) as t:
            for _ in t:
                pass
        return None
    except Exception as e:
        return 'not a complete archive: %r' % (e,)


def lost_file(wheel, source):
    """None, or the problem when a file is empty in the wheel, but not in its source archive.
    The wheel has the hash of the empty file, so no later check can find it."""
    with zipfile.ZipFile(wheel) as z:
        empty = [i.filename for i in z.infolist() if i.file_size == 0 and not i.filename.endswith('/')]
    if not empty:
        return None
    if source.endswith('.zip'):
        with zipfile.ZipFile(source) as z:
            sizes = [('/' + i.filename, i.file_size) for i in z.infolist()]
    else:
        with tarfile.open(source) as t:
            sizes = [('/' + m.name, m.size) for m in t if m.isfile()]
    for name in empty:
        path = '/' + re.sub(r'^[^/]+\.data/[^/]+/', '', name)
        same = [size for member, size in sizes if member.endswith(path)]
        if same and 0 not in same:
            return '%s is empty in the wheel, but not in the source archive' % name
    return None


def check(path, item):
    """None when the file is the one that the report names."""
    if item['digest']:
        return None if file_digest(path, item['algo']) == item['digest'] else '%s mismatch' % item['algo']
    return archive_error(path, item['name'])


def fsync_dir(path):
    fd = os.open(path, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def remove(path):
    if os.path.exists(path):
        os.remove(path)


def receive(resp, path, mode):
    """Write the body to a file. Returns the number of bytes."""
    got = 0
    with open(path, mode) as f:
        try:
            while True:
                # read1 gives the data that is there. read waits for a full block, and
                # loses all of it when the connection breaks.
                chunk = resp.read1(PROGRESS)
                if not chunk:
                    return got
                f.write(chunk)
                f.flush()  # so a kill loses nothing
                got += len(chunk)
        finally:
            os.fsync(f.fileno())


def fetch_once(opener, item, part):
    """One request. Appends to the part file when the server continues at its end. An answer that
    starts at zero does not replace the bytes that are there before it is complete and correct:
    it can be a page of a proxy."""
    offset = os.path.getsize(part) if os.path.exists(part) else 0
    req = Request(item['url'], headers={'Accept-Encoding': 'identity', 'User-Agent': 'python-venv-wheel-fetch'})
    if offset:
        req.add_header('Range', 'bytes=%d-' % offset)
    try:
        resp = opener.open(req, timeout=TIMEOUT)
    except HTTPError as e:
        if e.code == 416 and offset:  # no bytes after the part: it is complete, or it is another file
            if e.headers.get('Content-Range') not in (None, 'bytes */%d' % offset):
                os.remove(part)
                raise OSError('the part file had %d bytes, but the server has %r' % (offset, e.headers['Content-Range']))
            return
        if e.code < 500 and e.code not in (408, 429):
            raise Refused(http_error(e))
        raise
    with resp:
        length = getattr(resp, 'length', None)  # Content-Length, or None if it is not a number
        if getattr(resp, 'status', None) == 206:
            text = resp.headers.get('Content-Range') or ''
            m = re.match(r'bytes (\d+)-\d+/(\d+|\*)\Z', text)
            if not m or int(m.group(1)) != offset:
                raise OSError('unexpected Content-Range %r' % text)
            got = receive(resp, part, 'ab')
            if m.group(2) != '*':  # the server can send less than the rest of the file
                length = int(m.group(2)) - offset
        elif offset:
            fresh = part[:-len('.part')] + '.new'
            try:
                receive(resp, fresh, 'wb')
                problem = check(fresh, item)
                if problem:
                    raise OSError('the server sent the file from its start, and it is not correct (%s)' % problem)
                os.replace(fresh, part)
            finally:
                remove(fresh)
            return
        else:
            got = receive(resp, part, 'wb')
        if length is not None and got < length:
            raise OSError('connection closed after %d of %d bytes' % (got, length))


def store(opener, item, wheel_dir, incoming, attempts, base):
    """Returns 'present', 'cached' or 'downloaded'; raises Fatal when the file cannot be stored now."""
    target = os.path.join(wheel_dir, item['name'])
    key = item['digest'] or hashlib.sha256(item['url'].encode('utf-8')).hexdigest()
    part = os.path.join(incoming, key + '.part')
    in_wheel_dir = item['local'] and os.path.realpath(item['local']) == os.path.realpath(target)
    if os.path.isfile(target):
        problem = archive_error(target, item['name']) if in_wheel_dir else check(target, item)
        if problem is None:
            remove(part)
            return 'present'
        if in_wheel_dir:  # pip resolved to this damaged file, so there is no other source now
            os.remove(target)
            raise Fatal('damaged file removed from wheel_dir (%s); the next run downloads it again' % problem)
    elif in_wheel_dir:
        raise Fatal('file is missing')

    def finish():
        os.chmod(part, 0o644)
        os.replace(part, target)
        fsync_dir(wheel_dir)

    def size():
        return os.path.getsize(part) if os.path.exists(part) else 0

    def stop_on_full_disk(e):  # the device needs the space more than the next run needs the part
        if e.errno in (errno.ENOSPC, errno.EDQUOT):
            remove(part)
            raise DiskFull('%s; the part file is deleted' % e)

    try:
        if copy_from_pip_cache(item, part):
            finish()
            return 'cached'
    except OSError as e:
        stop_on_full_disk(e)
        raise

    # A bad link can cut a large file many times. Thus only a request without progress uses
    # one of the attempts, and progress gives them all back.
    # Bound: MAX_REQUESTS. Also without it the loop ends: `high` only goes up, by PROGRESS or
    # more, and not above the size of the file.
    last, left, high = None, attempts, size()
    for count in range(1, MAX_REQUESTS + 1):
        try:
            fetch_once(opener, item, part)
        except Fatal:
            raise
        except (OSError, HTTPException) as e:
            if is_certificate_error(e):
                raise Refused(certificate_error(e))
            if isinstance(e, OSError):
                stop_on_full_disk(e)
            last = '%s: %s' % (type(e).__name__, e)
        else:
            last = check(part, item)
            if last is None:
                finish()
                return 'downloaded'
            os.remove(part)  # damaged, or from another version of the file: start again from zero
        if size() >= high + PROGRESS:  # the network works: continue at once
            left, high = attempts, size()
            continue
        left -= 1
        if left == 0:
            break
        time.sleep(backoff(attempts - left - 1, base))
    raise Fatal('gave up after %d requests, the last %d without progress (%s); %d bytes are kept for the next run'
                % (count, attempts - left, last, size()))


def remove_stale_parts(incoming):
    now = time.time()
    for name in os.listdir(incoming):
        path = os.path.join(incoming, name)
        try:
            # A run that was killed can leave a .new file. No run continues it.
            if name.endswith('.new') or (name.endswith('.part') and now - os.path.getmtime(path) > STALE_PART):
                os.remove(path)
        except OSError:
            pass


def main():
    wheel_dir, report_path = sys.argv[1], sys.argv[2]
    if report_path == '--built':
        wheels = [n for n in sorted(os.listdir(wheel_dir)) if n.endswith('.whl')]
        return {'ok': True, 'damaged': [n for n in wheels if archive_error(os.path.join(wheel_dir, n), n)]}
    if report_path.startswith('--source='):  # `wheel_dir` is one wheel here
        problem = archive_error(wheel_dir, wheel_dir) or lost_file(wheel_dir, report_path.partition('=')[2])
        return {'ok': not problem, 'errors': [problem] if problem else []}
    attempts, base = (int(sys.argv[4]), float(sys.argv[5])) if len(sys.argv) > 4 else (MAX_ATTEMPTS, 1.0)

    sources = pip_sources()
    context = ssl.create_default_context(cafile=sys.argv[3] or None)
    opener = build_opener(HTTPSHandler(context=context), Login(index_logins(url for _, url in sources)))
    if report_path == '--pip':
        try:
            newest = find_pip(opener, sources, attempts, base)
        except Fatal as e:
            return {'ok': False, 'errors': ['pip: %s' % e], 'refused': isinstance(e, Refused)}
        report = {'install': [newest] if newest else []}
    else:
        with open(report_path, encoding='utf-8') as f:
            report = json.load(f)
    items, skipped, errors = plan(report)
    incoming = os.path.join(wheel_dir, '.incoming')
    os.makedirs(incoming, exist_ok=True)
    remove_stale_parts(incoming)

    stored = {'present': [], 'cached': [], 'downloaded': []}
    archives = []
    refused = True  # no error that another run could solve
    tries = attempts
    for item in items:  # an error for one file does not stop the others
        try:
            stored[store(opener, item, wheel_dir, incoming, tries, base)].append(item['name'])
            tries = attempts
            if not item['name'].endswith('.whl'):
                archives.append(item['name'])
        except DiskFull as e:
            errors.append('%s: %s' % (item['name'], e))
            refused = False
            break
        except Fatal as e:
            errors.append('%s: %s' % (item['name'], e))
            refused = refused and isinstance(e, Refused)
            tries = min(SHORT_TRY, attempts)
        except Exception as e:
            errors.append('%s: %r' % (item['name'], e))
            refused = False
    return dict(stored, ok=not errors, refused=bool(errors) and refused, sources=archives, skipped=skipped, errors=errors)


try:
    result = main()
except Exception as e:  # fail closed on anything unexpected
    result = {'ok': False, 'errors': ['wheel fetch crashed: %r' % (e,)]}
sys.stdout.write(json.dumps(result))
sys.exit(0 if result['ok'] else 1)
  PYTHON

  def self.default_python_cmd
    command(:python3)
  rescue Puppet::MissingCommand
    'python3'
  end

  def python_cmd
    resource[:python_executable] || self.class.default_python_cmd
  end

  # The stable path applications use: a symlink to the active build
  # (or, for venvs created by 0.1.0, the venv directory itself)
  def venv_path
    resource[:path]
  end

  # The venv being worked on: the build directory during a rebuild, otherwise venv_path
  def venv_dir
    @build_dir || venv_path
  end

  # Builds live next to venv_path, so switching the symlink is a same-filesystem rename
  def builds_dir
    File.join(File.dirname(venv_path), ".#{File.basename(venv_path)}.builds")
  end

  def pip_path
    File.join(venv_dir, 'bin', 'pip')
  end

  def python_venv_path
    File.join(venv_dir, 'bin', 'python')
  end

  def activate_path
    File.join(venv_dir, 'bin', 'activate')
  end

  def pyvenv_cfg_path
    File.join(venv_dir, 'pyvenv.cfg')
  end

  # Check that core venv files (not covered by any RECORD) are present and not zero-sized.
  # Sometimes python3 -m venv exits with code 0 but creates invalid venv with zero-sized files
  def venv_files_valid?
    [python_venv_path, pip_path, activate_path, pyvenv_cfg_path].each do |f|
      next if File.exist?(f) && File.size(f) > 0

      Puppet.warning("Invalid venv detected at #{venv_dir}: #{f} is missing or zero-sized")
      return false
    end
    true
  end

  def exists?
    File.directory?(venv_path) && File.executable?(python_venv_path) && File.executable?(pip_path) && venv_files_valid?
  end

  def create
    if finish_interrupted_switch && exists?
      sync_requirements # this also removes the venv that the finished switch replaced
    else
      rebuild('venv is missing or incomplete')
    end
  end

  def destroy
    refuse_mount_point
    remove_path(venv_path)
    fsync_dir(File.dirname(venv_path)) if File.directory?(File.dirname(venv_path))
    remove_path(builds_dir)
  end

  # Check if the venv is committed, matches the declared inputs and passes verification
  # (called by the requirements_state property)
  def requirements_in_sync?
    return true unless exists?

    out_of_sync_reason.nil?
  end

  # Make the venv match the declared state (called by the requirements_state property)
  def sync_requirements
    reason = out_of_sync_reason
    return if reason.nil?
    if reason == self.class::LEFTOVERS || (reason == self.class::LEGACY_STATE && adopt_legacy_state)
      return remove_leftovers
    end

    rebuild((reason == self.class::LEGACY_STATE) ? 'state from 0.1.0 failed verification' : reason)
  end

  # Path to store requirements state (the commit marker)
  def requirements_state_file
    File.join(venv_dir, '.requirements_state')
  end

  # Path to store individual requirements as a file
  def individual_requirements_file
    File.join(venv_dir, '.individual_requirements.txt')
  end

  # Load the commit marker. Returns nil when it is missing or unreadable.
  def load_requirements_state
    return nil unless File.exist?(requirements_state_file)

    state = JSON.parse(File.read(requirements_state_file))
    state.is_a?(Hash) ? state : nil
  rescue JSON::ParserError, SystemCallError, IOError => e
    Puppet.warning("Python venv #{venv_path}: state file is unreadable: #{e.message}")
    nil
  end

  # Returns nil when in sync, otherwise a reason (String) or LEGACY_STATE. Memoized per run.
  def out_of_sync_reason
    return @out_of_sync_reason if defined?(@out_of_sync_reason)

    @out_of_sync_reason = compute_out_of_sync_reason || (self.class::LEFTOVERS if leftovers.any?)
  end

  # Calculate hash of a file
  def file_hash(file_path)
    Digest::SHA256.hexdigest(File.read(file_path))
  end

  # pip uses str.splitlines of python: it knows more line ends than Ruby
  const_set(:LINE_END, %r{\r\n|[\n\r\v\f\u001c-\u001e\u0085\u2028\u2029]})

  # The text of a requirements file. Each byte is a character in Latin-1, so the names in a file
  # that is not UTF-8 (for example because of one comment) can be read too.
  def requirements_text(file_path)
    text = File.binread(file_path).force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF")
    text.valid_encoding? ? text : text.force_encoding(Encoding::ISO_8859_1).encode(Encoding::UTF_8)
  end

  # Pure: the lines of a requirements file as pip sees them: a line that ends with a backslash
  # continues in the next one, and a comment starts at the start of a line or after a space.
  def logical_lines(text)
    lines = ['']
    text.split(self.class::LINE_END).each do |line|
      comment = line.match?(%r{\A[[:space:]]*#})
      if line.end_with?('\\') && !comment
        lines[-1] += line.gsub(%r{\A\\+|\\+\z}, '')
      else
        lines[-1] += comment ? " #{line}" : line
        lines << ''
      end
    end
    lines.map { |l| l.sub(%r{(\A|[[:space:]]+)#.*\z}, '').strip }.reject(&:empty?)
  end

  # The requirements and options of a requirements.txt file, one item for each
  def parse_requirements_file(file_path)
    logical_lines(requirements_text(file_path)).sort
  rescue StandardError => e
    Puppet.warning("Failed to parse requirements file #{file_path}: #{e.message}")
    []
  end

  # Calculate hash of individual requirements
  def individual_requirements_hash
    content = resource[:requirements].sort.join("\n")
    Digest::SHA256.hexdigest(content)
  end

  # Calculate expected requirements state (what should be installed).
  # Key layout is shared with the 0.1.0 state file so existing venvs can be adopted.
  def calculate_expected_state
    state = {}

    # Track requirements files with their hashes and parsed contents
    resource[:requirements_files].each do |req_file|
      raise Puppet::Error, "Requirements file does not exist: #{req_file}" unless File.exist?(req_file)
      state["file:#{req_file}"] = file_hash(req_file)
      state["file_list:#{req_file}"] = parse_requirements_file(req_file)
    end

    # Track individual requirements with their hash and actual list
    unless resource[:requirements].empty?
      state['individual_requirements'] = individual_requirements_hash
      state['individual_requirements_list'] = resource[:requirements].sort
    end

    state['system_site_packages'] = resource[:system_site_packages] ? true : false

    Puppet.debug("Calculated expected state: #{state.inspect}")
    state
  end

  # Run the RECORD verifier with the venv interpreter. Never raises; returns a Hash with 'ok'.
  # `only`: check the files of this distribution, and not those of the others
  def run_verifier(mode, only = nil)
    output = execute([python_venv_path, '-I', '-c', self.class::VERIFY_SCRIPT, mode, venv_dir, *only],
                     failonfail: false, combine: false)
    result = begin
      JSON.parse(output.to_s)
             rescue JSON::ParserError
               nil
    end
    unless result.is_a?(Hash)
      return { 'ok' => false, 'errors' => ["verifier produced no result (exit status #{output.exitstatus})"] }
    end
    result['ok'] = false unless output.exitstatus == 0
    result
  rescue StandardError => e
    { 'ok' => false, 'errors' => ["verifier could not run: #{e.message}"] }
  end

  # Realpath of the interpreter the venv should be based on
  def resolved_base_python
    exe = python_cmd
    exe = Puppet::Util.which(exe) unless Puppet::Util.absolute_path?(exe)
    raise Puppet::Error, "Python executable not found: #{python_cmd}" unless exe && File.exist?(exe)

    File.realpath(exe)
  end

  # Pure: can the new venv be much smaller than the old one? Then the size of the old one does
  # not tell how much space the build needs, and the build can be the way to get space back.
  def can_shrink?(old_inputs, new_inputs)
    return true unless old_inputs.is_a?(Hash)
    return true if old_inputs['system_site_packages'] != new_inputs['system_site_packages']

    old, new = [old_inputs, new_inputs].map { |i| classify_requirements(i) }
    !(old[:packages].keys - new[:packages].keys).empty? || !(old[:opaque] - new[:opaque]).empty?
  end

  # Policy for incremental => true (pure: no I/O). Returns nil when the new inputs can be
  # installed on top of a venv built from the old inputs, otherwise the reason why not.
  # `pip install -r` never removes a package, so a removed requirement needs a new venv.
  def incremental_blocker(old_inputs, new_inputs)
    return 'the committed state has no inputs' unless old_inputs.is_a?(Hash)
    return 'system_site_packages changed' if old_inputs['system_site_packages'] != new_inputs['system_site_packages']

    old = classify_requirements(old_inputs)
    new = classify_requirements(new_inputs)
    opaque = old[:opaque].first || new[:opaque].first
    return "requirement line cannot be compared: #{mask_login(opaque)}" if opaque
    return 'pip options in the requirements changed' if old[:options] != new[:options]

    removed = old[:packages].keys - new[:packages].keys
    return "requirements were removed: #{removed.sort.join(', ')}" unless removed.empty?

    # pip says "already satisfied" for these and changes nothing, but a new venv would differ
    markers = old[:packages].keys.reject { |name| [old, new].map { |i| i[:packages][name].map { |r| r[:marker] }.uniq.sort }.uniq.one? }
    return "the marker of a requirement changed: #{markers.sort.join(', ')}" unless markers.empty?

    if old[:loose_hash]
      # 0.1.x wrote each --hash as an item of its own, so it is not known which package it is for
      kept = new[:packages].slice(*old[:packages].keys).values.flatten.flat_map { |r| r[:hashes] }
      return 'the committed state does not tell which package a hash is for' unless (old[:hashes] ^ kept).empty?
    else
      hashes = old[:packages].keys.reject { |name| hashes_still_valid?(old[:packages][name], new[:packages][name]) }
      return "the hash of a requirement changed, and its version did not: #{hashes.sort.join(', ')}" unless hashes.empty?
    end

    # 0.1.x wrote an empty list for a file that is not UTF-8, so it can be wrong
    return 'the committed state has an empty requirements list' if old_inputs.any? { |k, v| k.start_with?('file_list:') && Array(v).empty? }

    nil
  end

  private

  # Pure: is the installed file of a package still one that the new hashes allow? Each argument
  # is a list of requirements for one package. Another version is installed again in any case.
  def hashes_still_valid?(old, new)
    new.all? do |requirement|
      same = old.select { |r| r[:version] == requirement[:version] }
      next true if same.empty? || requirement[:hashes].empty?

      hashes = same.flat_map { |r| r[:hashes] }
      !hashes.empty? && (hashes - requirement[:hashes]).empty?
    end
  end

  # Split the requirement lines of an inputs hash into packages (the name in PEP 503 form, and
  # its requirements), option lines, and lines that cannot be compared (nested files, URLs, paths).
  def classify_requirements(inputs)
    lines = inputs.select { |k, _| k.start_with?('file_list:') || k == 'individual_requirements_list' }
                  .values.flatten.grep(String).flat_map { |l| logical_lines(l) }
    result = { packages: {}, options: Set.new, opaque: Set.new, hashes: Set.new, loose_hash: false }
    lines.each do |line|
      hashes = line.scan(%r{--hash[=\s]\s*(\S+)}).flatten
      result[:hashes].merge(hashes)
      next result[:loose_hash] = true if line.start_with?('--hash')

      if line.start_with?('-')
        result[:options] << line
        result[:opaque] << line if line.match?(%r{\A-[rce]}) || long_option?(line, ['--requirement', '--constraint', '--editable'])
      elsif line.include?('://') || line.match?(%r{(\A|@\s*)[\w+.-]+:}) || line.start_with?('.', '/')
        result[:opaque] << line
      else
        name = line.split(%r{[\s;@\[(=<>!~\\]}, 2).first.to_s.downcase.gsub(%r{[-_.]+}, '-')
        next result[:opaque] << line if name.empty?

        version, marker = line.sub(%r{\s--hash.*\z}, '').gsub(%r{\s+}, '').split(';', 2)
        version = version.sub(%r{\A[\w.-]+(\[[^\]]*\])?}, '').delete('()') # without the name and the extras
        (result[:packages][name] ||= []) << { version: version, marker: marker.to_s, hashes: hashes }
      end
    end
    result
  end

  # Pure: is the line one of these options? pip accepts a short form too, such as `--requirem`.
  def long_option?(line, options)
    name = line[%r{\A--\w[\w-]*}]
    !name.nil? && options.any? { |o| o.start_with?(name) }
  end

  def compute_out_of_sync_reason
    return 'venv is missing or incomplete' unless exists?

    # Errors here (missing requirements file, missing interpreter) propagate:
    # the resource fails and nothing on disk is touched.
    expected = calculate_expected_state
    base_python = resolved_base_python

    state = load_requirements_state
    return 'state marker is missing or unreadable' if state.nil?

    unless state['format'] == self.class::STATE_FORMAT
      return self.class::LEGACY_STATE if legacy_state_matches?(state, expected)
      return 'state marker has an unknown format' unless legacy_state?(state)
    end

    inputs = committed_inputs(state)
    unless without_lists(inputs) == without_lists(expected)
      log_input_changes(expected, inputs.is_a?(Hash) ? inputs : {})
      return self.class::REQUIREMENTS_CHANGED
    end

    interpreter = state['interpreter'].is_a?(Hash) ? state['interpreter'] : {}
    return "base python changed (#{interpreter['base_executable']} -> #{base_python})" if interpreter['base_executable'] != base_python

    return nil if resource[:verify] == :none

    result = run_verifier(resource[:verify].to_s)
    return "verification failed: #{format_errors(result)}" unless result['ok']
    if result['python'] != interpreter['python'] || result['executable'] != interpreter['executable']
      return "venv interpreter changed (#{interpreter['python']} -> #{result['python']})"
    end
    return 'installed distributions differ from the committed state' if result['distributions'] != state['distributions']
    return 'files of an egg-info package differ from the committed state' if (result['unhashed'] || {}) != (state['unhashed'] || {})

    nil
  end

  # A 0.1.0 state file: same requirement keys (no system_site_packages) plus pip_freeze_hash
  def legacy_state_matches?(state, expected)
    without_lists(state).reject { |k, _| k == 'pip_freeze_hash' } == without_lists(expected).reject { |k, _| k == 'system_site_packages' }
  end

  # The inputs to compare. The list of a file is only for messages and for incremental_blocker:
  # the hash of the file tells if it changed. An older version can have read the list in another way.
  def without_lists(inputs)
    inputs.is_a?(Hash) ? inputs.reject { |k, _| k.start_with?('file_list:') } : inputs
  end

  # Is this a state file of 0.1.0? It has no format number, but keys for the requirements.
  def legacy_state?(state)
    !state.key?('format') && state.keys.any? { |k| k == 'individual_requirements' || k.start_with?('file:') }
  end

  # The inputs that the venv was built from. 0.1.0 did not write system_site_packages, but
  # python did, in pyvenv.cfg.
  def committed_inputs(state)
    return state['inputs'] unless legacy_state?(state)

    system_site_packages = File.read(pyvenv_cfg_path).match?(%r{^include-system-site-packages\s*=\s*true\s*$}i)
    state.reject { |k, _| k == 'pip_freeze_hash' }.merge('system_site_packages' => system_site_packages)
  end

  # Realpath of the interpreter that the venv is based on; 0.1.0 did not write it
  def committed_base_python(state)
    return File.realpath(python_venv_path) if legacy_state?(state)

    state['interpreter'].is_a?(Hash) ? state['interpreter']['base_executable'] : nil
  end

  # A venv created by 0.1.0 with matching inputs is kept if it passes full verification
  def adopt_legacy_state
    Puppet.info("Python venv #{venv_path}: verifying venv created by an older module version")
    result = run_verifier('hash')
    unless result['ok']
      Puppet.warning("Python venv #{venv_path}: verification failed: #{format_errors(result)}")
      return false
    end

    write_state(calculate_expected_state, result)
    Puppet.info("Python venv #{venv_path}: existing venv verified and adopted")
    true
  end

  # Build a new venv from scratch. A failed first attempt is retried once without the
  # pip cache, in case a cached wheel is corrupted.
  # * atomic => true: build next to the active venv and switch the symlink to it; the
  #   active venv is never modified, and stays in place if the build fails.
  # * atomic => false: delete the venv and build in place (one venv on disk); if the
  #   build fails, there is no venv until a later run succeeds.
  def rebuild(reason)
    refuse_mount_point
    # Computed before anything is touched, so invalid inputs never affect the venv
    expected = calculate_expected_state
    base_python = resolved_base_python

    if resource[:atomic]
      raise Puppet::Error, resource.conflicting_file_error if resource.conflicting_file

      staging = incremental_staging(reason, expected, base_python)
      remove_stale_builds(keep: staging && File.basename(staging), set_aside: true)
      dir = staging && upgrade_in_copy(staging, expected, base_python)
      unless dir
        require_space unless can_shrink?(active_inputs, expected)
        Puppet.notice("Python venv #{venv_path}: building a new venv next to the active one (#{reason})")
        dir = build_with_retry(expected, base_python) { new_build_dir(expected) }
      end
      begin
        switch_to(dir)
      rescue SystemCallError => e
        # Not when it is the active venv already: a step after the switch can fail too
        remove_failed_copy(dir) if disk_full?(e) && active_build != File.basename(dir)
        raise
      end
      remove_stale_builds
    else
      Puppet.notice("Python venv #{venv_path}: rebuilding in place (#{reason})")
      dir = build_with_retry(expected, base_python) { clear_venv_path }
      remove_old_builds_dir
    end
    @out_of_sync_reason = nil
    Puppet.info("Python venv #{venv_path}: #{dir} built, flushed to disk and verified")
  end

  # Each rebuild replaces the venv directory, and the system does not allow to rename or remove
  # a mount point. Fail before anything is built or deleted, not after it at each run.
  def refuse_mount_point
    return unless File.directory?(venv_path) && !File.symlink?(venv_path) && mount_point?(venv_path)

    raise Puppet::Error, "#{venv_path} is a mount point, and the venv directory must be replaceable. " \
                         "Mount the file system one directory higher, at #{File.dirname(venv_path)}"
  end

  # A bind mount can be on the same device as its parent, so the device number is not sufficient
  def mount_point?(dir)
    path = File.realpath(dir).b
    File.binread('/proc/self/mountinfo').each_line.any? do |line|
      line.split(' ')[4].to_s.gsub(%r{\\([0-7]{3})}n) { Regexp.last_match(1).oct.chr } == path
    end
  rescue Errno::ENOENT # no /proc
    File.stat(dir).dev != File.stat(File.dirname(dir)).dev
  end

  # The directory for an upgrade in a copy of the active venv, or nil when the venv must
  # be built from scratch. The name depends only on the inputs, so a later run finds the
  # copy of a failed run and continues in it.
  def incremental_staging(reason, expected, base_python)
    return nil unless resource[:incremental]

    name = "incremental-#{Digest::SHA256.hexdigest(JSON.generate(expected))[0, 12]}"
    blocker = incremental_precondition(reason, expected, base_python, name)
    if blocker
      # Worth a notice only when the requirements changed: all other rebuilds are from scratch
      level = (reason == self.class::REQUIREMENTS_CHANGED) ? :notice : :debug
      Puppet.send(level, "Python venv #{venv_path}: no incremental upgrade (#{blocker})")
      return nil
    end
    File.join(builds_dir, name)
  end

  def incremental_precondition(reason, expected, base_python, name)
    return reason unless reason == self.class::REQUIREMENTS_CHANGED
    return 'the venv path is a symlink to another directory' if active_venv_dir.nil?
    return 'the active build has the name of the copy' if active_build == name

    state = load_requirements_state
    return 'state marker is missing or unreadable' if state.nil?

    return 'base python changed' if committed_base_python(state) != base_python

    incremental_blocker(committed_inputs(state), expected)
  end

  # Install the new requirements in a copy of the active venv, verify and commit it.
  # Returns the committed directory, or nil when the caller must build from scratch.
  # * pip fails (network, index): raise and keep the copy. The next run continues in
  #   it. One pip call installs nothing when it fails, so the copy then has the old
  #   packages; the downloads are in the pip cache. With combined => false, the files
  #   that were installed before the failure stay installed.
  # * After MAX_INCREMENTAL_ATTEMPTS installs that did not finish, or on any other
  #   failure: delete the copy and return nil. With wheel_dir, the download is not part of
  #   an install: on a bad link it can need many runs.
  # The active venv is never modified.
  def upgrade_in_copy(staging, expected, base_python)
    return nil unless prepare_staging(staging)

    max = self.class::MAX_INCREMENTAL_ATTEMPTS
    attempt = incremental_attempts(staging) + 1
    if attempt > max
      Puppet.warning("Python venv #{venv_path}: upgrade in #{staging} failed #{max} times; building from scratch")
      remove_build(staging)
      return nil
    end

    @build_dir = staging
    Puppet.notice("Python venv #{venv_path}: upgrading a copy of the active venv in #{staging} (attempt #{attempt} of #{max})")
    begin
      # Written just before pip changes the copy, so an install that is killed counts too
      install_in_copy { File.write(incremental_attempts_file(staging), "#{attempt}\n") }
    rescue Puppet::Error, SystemCallError => e
      stop_on_full_disk(e, staging)
      raise unless e.is_a?(Puppet::Error)
      raise Puppet::Error, "#{e.message}; the copy #{staging} is kept and the upgrade continues at the next run"
    end
    commit_copy(staging, expected, base_python)
  ensure
    @build_dir = nil
  end

  # Always through `bin/python -m pip`, never through a script in bin/: a script with a
  # shebang that was not rewritten would change the active venv. `-I`: without it, `-m` puts
  # the current directory first on the module path.
  def copy_pip(staging)
    [File.join(staging, 'bin', 'python'), '-I', '-m', 'pip']
  end

  # The block runs before each pip install.
  def install_in_copy(&before_install)
    if resource[:requirements].empty? && File.exist?(individual_requirements_file)
      File.delete(individual_requirements_file)
    end
    install_all_requirements(true, pip: copy_pip(venv_dir), &before_install)
  end

  # Returns the directory, or nil (and deletes the copy) when it cannot be committed
  def commit_copy(staging, expected, base_python)
    remove_path(incremental_attempts_file(staging))
    flush_to_disk
    # Not covered by any RECORD, so not by the verifier (as after python -m venv)
    raise Puppet::Error, 'venv files are missing or zero-sized' unless venv_files_valid?

    result = run_verifier('hash')
    raise Puppet::Error, "verification failed: #{format_errors(result)}" unless result['ok']

    write_state(expected, result, base_python)
    staging
  rescue StandardError => e
    stop_on_full_disk(e, staging)
    Puppet.warning("Python venv #{venv_path}: upgraded copy #{staging} is not usable (#{e.message}); building from scratch")
    remove_failed_copy(staging)
    nil
  end

  # Make sure staging is a copy of the active venv that works at its own path and has
  # no commit marker. Returns false when there is no usable copy.
  # The copy is made under a temporary name and renamed when it is complete, so an
  # interrupted copy is never used (it is removed as a stale build).
  def prepare_staging(staging)
    if File.directory?(staging)
      problem = kept_copy_problem(staging)
      if problem.nil?
        Puppet.info("Python venv #{venv_path}: continuing the upgrade in #{staging}")
        return true
      end
      Puppet.notice("Python venv #{venv_path}: cannot continue in #{staging} (#{problem}), making a new copy")
      remove_build(staging)
    end

    require_space
    result = run_verifier('hash')
    unless result['ok']
      Puppet.notice("Python venv #{venv_path}: no incremental upgrade (active venv failed verification: #{format_errors(result)})")
      return false
    end
    drift = active_drift(result)
    if drift
      Puppet.notice("Python venv #{venv_path}: no incremental upgrade (#{drift})")
      return false
    end

    source = active_venv_dir
    tmp = "#{staging}.copying"
    begin
      FileUtils.mkdir_p(builds_dir)
      remove_path(tmp)
      execute(['cp', '-a', source, tmp], failonfail: true, combine: true)
      File.delete(File.join(tmp, '.requirements_state'))
      execute([File.join(tmp, 'bin', 'python'), '-I', '-c', self.class::RELOCATE_SCRIPT, tmp, source, staging],
              failonfail: true, combine: true)
      File.rename(tmp, staging)
      true
    rescue Puppet::ExecutionFailure, SystemCallError => e
      stop_on_full_disk(e, tmp)
      Puppet.warning("Python venv #{venv_path}: could not copy the active venv (#{e.message}); building from scratch")
      remove_failed_copy(tmp)
      false
    end
  end

  # Why no pip step can work in a copy that an earlier run left, or nil. A run was killed while pip
  # replaced itself, or the disk lost a file of pip. A pip that starts can still fail before an
  # install, and only an install counts as an attempt, so without this check each run would fail.
  # Not a check of all packages: a stopped install leaves a mix, and the next one repairs it.
  def kept_copy_problem(staging)
    return 'pip does not work' unless pip_version(copy_pip(staging))

    @build_dir = staging
    result = run_verifier('hash', 'pip')
    result['ok'] ? nil : format_errors(result)
  ensure
    @build_dir = nil
  end

  # What differs between the active venv and its commit marker, or nil. A copy would keep a
  # package that was installed or changed by hand, and the new marker would accept it.
  # A marker of 0.1.0 has no such data.
  def active_drift(result)
    state = load_requirements_state
    return nil if state.nil? || legacy_state?(state)

    interpreter = state['interpreter'].is_a?(Hash) ? state['interpreter'] : {}
    if result['python'] != interpreter['python'] || result['executable'] != interpreter['executable']
      return 'the interpreter of the active venv differs from the committed state'
    end
    return 'installed distributions of the active venv differ from the committed state' if result['distributions'] != state['distributions']
    return 'files of an egg-info package differ from the committed state' if (result['unhashed'] || {}) != (state['unhashed'] || {})

    nil
  end

  def incremental_attempts_file(staging)
    File.join(staging, '.incremental_attempts')
  end

  # The number of installs that started in this copy and did not finish
  def incremental_attempts(staging)
    file = incremental_attempts_file(staging)
    File.exist?(file) ? File.read(file).to_i : 0
  end

  # Refuse a build that needs a second venv, before it writes anything, when the disk has not
  # enough space for one of the same size and some more. Otherwise each run would fill the disk
  # and wear the flash. No check without an active venv, or when `df` gives no number.
  def require_space
    return unless File.directory?(venv_path)

    free = free_space(File.dirname(venv_path))
    needed = (disk_usage(File.realpath(venv_path)) * self.class::SPACE_FACTOR).ceil
    return if free.nil? || free >= needed

    raise self.class::DiskFull, "not enough disk space for a new build of #{venv_path}: it needs about #{needed >> 20} MB " \
                                "(the size of the active venv and 10 % more), and #{free >> 20} MB are free. The active venv stays"
  end

  # The free bytes on the filesystem of a directory, or nil
  def free_space(dir)
    line = execute(['df', '-Pk', dir], failonfail: true, combine: false).to_s.lines.last.to_s
    kilobytes = line[%r{\s(\d+)\s+\d+%\s}, 1]
    kilobytes && (kilobytes.to_i * 1024)
  rescue Puppet::ExecutionFailure
    nil
  end

  # The bytes that a directory uses on the disk. An application can delete a file at any time.
  def disk_usage(dir)
    Find.find(dir).sum do |f|
      File.lstat(f).blocks * 512
    rescue Errno::ENOENT
      0
    end
  end

  # The inputs that the active venv was built from, or nil
  def active_inputs
    state = File.directory?(venv_path) ? load_requirements_state : nil
    state && committed_inputs(state)
  rescue SystemCallError # a damaged venv of 0.1.0 has no pyvenv.cfg
    nil
  end

  # On a full disk: delete the copy, so that the device has its space back until the next run,
  # and raise. pip, python and cp write the same text as Ruby.
  def stop_on_full_disk(error, copy)
    return unless disk_full?(error)

    remove_failed_copy(copy)
    raise self.class::DiskFull, "#{error.message}; the disk is full: the active venv stays, and the unfinished copy is deleted"
  end

  def disk_full?(error)
    error.message.match?(%r{No space left on device|Disk quota exceeded})
  end

  def remove_failed_copy(dir)
    remove_build(dir)
  rescue StandardError => e
    Puppet.warning("Python venv #{venv_path}: could not remove #{dir}: #{e.message}")
  end

  # The block returns the directory to build in
  def build_with_retry(expected, base_python)
    build(yield, expected, base_python, use_cache: true)
  rescue self.class::DownloadError
    raise
  rescue Puppet::Error => e
    raise if disk_full?(e)

    Puppet.warning("Python venv #{venv_path}: build failed (#{e.message}); retrying without pip cache")
    build(yield, expected, base_python, use_cache: false)
  end

  # Build and commit a complete venv in dir; returns dir. dir is removed if anything fails.
  def build(dir, expected, base_python, use_cache:)
    @build_dir = dir

    create_venv
    install_all_requirements(use_cache)
    flush_to_disk

    result = run_verifier('hash')
    raise Puppet::Error, "Verification of #{dir} failed after install: #{format_errors(result)}" unless result['ok']

    write_state(expected, result, base_python)
    dir
  rescue StandardError
    begin
      remove_path(dir)
    rescue StandardError => e
      Puppet.warning("Python venv #{venv_path}: could not remove failed build #{dir}: #{e.message}")
    end
    raise
  ensure
    @build_dir = nil
  end

  # For an in-place rebuild: remove the commit marker durably, then everything at
  # venv_path (a directory, or a symlink left by atomic => true). Returns venv_path.
  def clear_venv_path
    marker = File.join(venv_path, '.requirements_state')
    if File.exist?(marker)
      File.delete(marker)
      fsync_dir(File.dirname(marker))
    end
    remove_path(venv_path)
    venv_path
  end

  # Builds left over from atomic => true are not needed after an in-place rebuild
  def remove_old_builds_dir
    remove_path(builds_dir)
  rescue StandardError => e
    Puppet.warning("Python venv #{venv_path}: could not remove #{builds_dir}: #{e.message}")
  end

  # A unique, not yet existing build directory (unique so that a corrupted active
  # build can be replaced without touching it)
  def new_build_dir(expected)
    FileUtils.mkdir_p(builds_dir)
    inputs = Digest::SHA256.hexdigest(JSON.generate(expected))[0, 12]
    File.join(builds_dir, "#{inputs}-#{Time.now.utc.strftime('%Y%m%dT%H%M%S')}-#{SecureRandom.hex(4)}")
  end

  # Atomically point venv_path at build_dir: rename a new symlink over the old one.
  # One rename cannot replace a real directory (a venv created by 0.1.0 or with
  # atomic => false). Then the symlink and the directory exchange their names, in one
  # system call, or with two renames if the system cannot do that.
  def switch_to(build_dir)
    point_path_to(build_dir) do |link|
      next unless File.directory?(venv_path) && !File.symlink?(venv_path)

      retired = File.join(builds_dir, "#{self.class::RETIRED_PREFIX}#{File.basename(build_dir)}")
      if exchange(link, venv_path)
        File.rename(link, retired) # `link` is the old directory now
      else
        replace_in_two_steps(link, retired)
      end
    end
  end

  # For a moment there is nothing at venv_path. If the second rename does not succeed, the
  # directory gets its name back. If the run is killed there, or the power goes off,
  # finish_interrupted_switch repairs it at the next run.
  def replace_in_two_steps(link, retired)
    Puppet.warning("Python venv #{venv_path}: this system cannot replace a directory with a symlink in one step. " \
                   'Two renames are used, once. If the run stops between them, the venv is missing until the next run')
    File.rename(venv_path, retired)
    File.rename(link, venv_path)
  ensure
    File.rename(retired, venv_path) if File.directory?(retired) && !File.symlink?(venv_path) && !File.exist?(venv_path)
  end

  # The block gets the path of the new symlink, just before it gets the name venv_path.
  # It can put the symlink there itself.
  def point_path_to(build_dir)
    parent = File.dirname(venv_path)
    link = File.join(parent, "#{link_prefix}#{Process.pid}")

    old_links.each { |f| remove_or_set_aside(f) }
    File.symlink(File.join(File.basename(builds_dir), File.basename(build_dir)), link)
    yield link if block_given?
    File.rename(link, venv_path) if File.symlink?(link)
    fsync_dir(parent)
  ensure
    File.delete(link) if link && File.symlink?(link)
  end

  def link_prefix
    ".#{File.basename(venv_path)}.link."
  end

  # From interrupted runs: a symlink that did not get its name, or the old directory after
  # an exchange
  def old_links
    parent = File.dirname(venv_path)
    own = %r{\A#{Regexp.escape(link_prefix)}\d+\z} # not `.<name>.link.x.builds` of another venv
    Dir.children(parent).grep(own).map { |f| File.join(parent, f) }
  end

  # With atomic => true: all that is not the active venv. When the active venv is in sync,
  # it is from a run that stopped (for example just after the switch), or a copy for
  # requirements that are not declared now.
  def leftovers
    return [] unless resource[:atomic]

    builds = File.directory?(builds_dir) ? Dir.children(builds_dir) - [active_build] : []
    builds = builds.reject { |f| f.start_with?(self.class::SET_ASIDE) }
    builds.map { |f| File.join(builds_dir, f) } + old_links
  end

  # This is a change of the resource on purpose: if the run stopped after the switch, the
  # services did not get the notification, and still run with the old venv.
  def remove_leftovers
    @out_of_sync_reason = nil
    files = leftovers
    return if files.empty?

    Puppet.notice("Python venv #{venv_path}: removing the files of an interrupted run")
    files.each { |f| remove_or_set_aside(f) }
  end

  # Exchange the names of a symlink and a directory in one step (Linux 3.15). Returns false
  # when this system or file system does not support it; then nothing changed. The disk
  # shows if a call succeeded: a second call after a success would undo it.
  def exchange(link, dir)
    [:exchange_with_ruby, :exchange_with_python].any? do |call|
      begin
        send(call, link, dir)
      rescue StandardError, NotImplementedError => e
        Puppet.debug("Python venv #{venv_path}: #{call} failed (#{e.class}: #{e.message})")
      end
      File.symlink?(dir)
    end
  end

  def exchange_with_ruby(link, dir)
    number = self.class::RENAMEAT2.find { |cpu, _| RbConfig::CONFIG['host_cpu'].start_with?(cpu) }&.last
    return unless number && RUBY_PLATFORM.include?('linux')

    cwd = self.class::AT_FDCWD
    syscall(number, cwd, link, cwd, dir, self.class::RENAME_EXCHANGE)
  end

  def exchange_with_python(link, dir)
    execute([python_cmd, '-I', '-c', self.class::EXCHANGE_SCRIPT, link, dir], failonfail: true, combine: true)
  end

  # A run that stopped in switch_to can leave no venv at venv_path. Both venvs are then
  # complete in builds_dir. Point venv_path at the new one if it is committed; if not, move
  # the old one back. This uses no network. The caller checks the result as usual.
  # Returns true when there is something at venv_path again.
  def finish_interrupted_switch
    return false if File.exist?(venv_path) || File.symlink?(venv_path) || !File.directory?(builds_dir)

    prefix = self.class::RETIRED_PREFIX
    retired = Dir.children(builds_dir).select { |f| f.start_with?(prefix) }.max_by { |f| File.lstat(File.join(builds_dir, f)).ctime }
    return false if retired.nil?

    build = File.join(builds_dir, retired.delete_prefix(prefix))
    if File.size?(File.join(build, '.requirements_state'))
      Puppet.notice("Python venv #{venv_path}: finishing the interrupted switch to #{build}")
      point_path_to(build)
    else
      Puppet.notice("Python venv #{venv_path}: moving the previous venv back after an interrupted switch")
      File.rename(File.join(builds_dir, retired), venv_path)
      fsync_dir(File.dirname(venv_path))
    end
    true
  end

  # The build venv_path points to, or nil
  def active_build
    return nil unless File.symlink?(venv_path)

    target = File.expand_path(File.readlink(venv_path), File.dirname(venv_path))
    # expand_path on both sides: a path as `/opt//app/venv` is the same directory
    (File.dirname(target) == File.expand_path(builds_dir)) ? File.basename(target) : nil
  end

  # The directory that has the files of the active venv: a build, or venv_path itself (a venv
  # created by 0.1.0 or with atomic => false). nil for a symlink to another place.
  def active_venv_dir
    return File.join(builds_dir, active_build) if active_build

    venv_path if File.directory?(venv_path) && !File.symlink?(venv_path)
  end

  # Remove every build except the active one (failed or interrupted builds, previous
  # builds). `keep` names one more build to keep: the copy of an incremental upgrade.
  # `set_aside`: try again to delete the files that an earlier run could not delete.
  def remove_stale_builds(keep: nil, set_aside: false)
    return unless File.directory?(builds_dir)

    active = active_build
    Dir.children(builds_dir).each do |entry|
      next if entry == active || entry == keep
      next if !set_aside && entry.start_with?(self.class::SET_ASIDE)

      begin
        remove_build(File.join(builds_dir, entry))
      rescue StandardError => e
        Puppet.warning("Python venv #{venv_path}: could not remove old build #{entry}: #{e.message}")
      end
    end
  end

  # Rename, then remove: a build that is removed only in part (Puppet was killed) has a name
  # that no run uses again.
  def remove_build(dir)
    return unless File.exist?(dir) || File.symlink?(dir)

    trash = File.join(builds_dir, "trash-#{SecureRandom.hex(4)}")
    File.rename(dir, trash)
    remove_or_set_aside(trash)
  end

  # A file that cannot be deleted (for example a mount point in an old build) gets a name that is
  # not a leftover: otherwise each run would report a change, and restart the services. The next
  # rebuild tries again. Raises when the file cannot be renamed too.
  def remove_or_set_aside(path)
    remove_path(path)
  rescue SystemCallError => e
    FileUtils.mkdir_p(builds_dir)
    aside = File.join(builds_dir, "#{self.class::SET_ASIDE}#{SecureRandom.hex(4)}")
    File.rename(path, aside)
    Puppet.warning("Python venv #{venv_path}: could not delete all files of an old build (#{e.message}). They are in #{aside}; the next rebuild tries again")
  end

  # Raises if anything cannot be removed (unlike rm_rf, which ignores errors).
  # A symlink is removed itself, not its target.
  def remove_path(path)
    FileUtils.rm_r(path) if File.exist?(path) || File.symlink?(path)
  end

  def create_venv
    cmd = [python_cmd, '-m', 'venv']
    cmd << '--system-site-packages' if resource[:system_site_packages]
    cmd << venv_dir

    Puppet.info("Creating Python virtual environment at #{venv_path}")

    begin
      execute(cmd, failonfail: true, combine: true)
    rescue Puppet::ExecutionFailure => e
      raise Puppet::Error, "Failed to create virtual environment at #{venv_path}: #{e.message}#{full_disk_text}"
    end

    # Verify venv was created successfully
    unless File.directory?(venv_dir) && File.executable?(python_venv_path) && File.executable?(pip_path)
      raise Puppet::Error, "Virtual environment creation appeared to succeed but #{venv_path} is not functional"
    end

    # Check for invalid venv with zero-sized files
    unless venv_files_valid?
      raise Puppet::Error, "Failed to create valid virtual environment at #{venv_path}: venv files are zero-sized (corrupted creation)"
    end

    # Upgrade pip to ensure we have latest features
    upgrade_pip
  end

  # `python -m venv` does not show why ensurepip failed. The files of the failed venv are still
  # there, so on a full disk a write fails too. Returns the text of that error, or ''.
  def full_disk_text
    File.binwrite(File.join(venv_dir, '.space'), SecureRandom.random_bytes(1 << 20))
    ''
  rescue Errno::ENOSPC, Errno::EDQUOT => e
    "; #{e.message}"
  rescue SystemCallError
    ''
  end

  # Best effort: a failed upgrade keeps the bundled pip, and a pip broken by a partial
  # upgrade is caught by the RECORD verification before the venv is committed.
  # With wheel_dir, pip comes from there, and a build does not wait for the network: if pip
  # is not there, it is downloaded only when the index is necessary (see fill_wheel_dir).
  def upgrade_pip
    if resource[:wheel_dir]
      upgrade_pip_from_wheel_dir([pip_path]) if pip_in_wheel_dir?
      return
    end

    Puppet.debug("Upgrading pip in #{venv_dir}")
    execute([pip_path, 'install', '--upgrade', 'pip'], failonfail: true, combine: true)
  rescue Puppet::ExecutionFailure => e
    # On a full disk, pip can fail to restore its own script. Then no pip is left for the install,
    # and to download one would hide the reason.
    raise Puppet::Error, "Failed to upgrade pip in #{venv_dir}: #{mask_login(e.message)}" if disk_full?(e) && pip_version([pip_path]).nil?

    Puppet.warning("Failed to upgrade pip in #{venv_path}: #{e.message}")
  end

  def pip_in_wheel_dir?
    File.directory?(resource[:wheel_dir]) && Dir.children(resource[:wheel_dir]).any? { |f| f.match?(%r{\Apip-\d.*\.whl\z}) }
  end

  def upgrade_pip_from_wheel_dir(pip)
    execute(pip + ['install', '--upgrade', '--no-index', '--find-links', resource[:wheel_dir], 'pip'], failonfail: true, combine: true)
  end

  # Store the newest pip for this python in wheel_dir, with resume, and install it. The old
  # pip does not download it, as it cannot continue after a network failure.
  def renew_pip(pip)
    store_files('--pip')
    # With `--no-index` no index is asked, so there can be no pip to install
    upgrade_pip_from_wheel_dir(pip) if pip_in_wheel_dir? || !resource[:pip_args].include?('--no-index')
  rescue Puppet::ExecutionFailure => e
    raise self.class::DownloadError, "Failed to upgrade pip in #{venv_dir}: #{mask_login(e.message)}"
  end

  # Install all requirements. With combined => true (default) one pip invocation gets all
  # files, so a single resolver sees all of them; otherwise each file gets its own
  # invocation, in order, so `--hash` lines in one file do not require hashes in the others.
  # `pip` is the command prefix; the default is the pip script of the venv.
  # The block runs before each install, when wheel_dir has all files for it.
  def install_all_requirements(use_cache, pip: [pip_path])
    files_to_install = resource[:requirements_files].dup

    unless resource[:requirements].empty?
      write_file_durably(individual_requirements_file, resource[:requirements].join("\n") + "\n")
      files_to_install << individual_requirements_file
    end

    return if files_to_install.empty?

    groups = resource[:combined] ? [files_to_install] : files_to_install.map { |f| [f] }
    groups.each do |files|
      if resource[:wheel_dir]
        require_pip_for_wheel_dir(pip)
        fill_wheel_dir(files.flat_map { |f| ['-r', f] }, pip, hashes: hash_checking?(files))
      end
      yield if block_given?
      pip_install_requirements(files, use_cache, pip)
    end
  end

  # pip options that name a package source, and take a value
  const_set(:PIP_SOURCE_OPTIONS, ['--index-url', '-i', '--extra-index-url', '--find-links', '-f'].freeze)
  # pip options for the connection to a package source, and take a value. `pip wheel`
  # knows these and the source options, but not all options of `pip install`.
  const_set(:PIP_CONNECTION_OPTIONS, ['--cert', '--client-cert', '--trusted-host', '--proxy', '--timeout', '--retries'].freeze)

  # pip_args for a pip call that must use wheel_dir only: every package source in
  # pip_args is removed (an index, and also `--find-links`, which `--no-index` does not
  # turn off), then wheel_dir is the one source. Without wheel_dir: pip_args as they are.
  # `hashes`: does pip check a hash for each package? Then the wheels that were built here are
  # not a source: a requirement has the hash of the source archive, not of such a wheel.
  # `sources`: can pip take a source archive? It then builds the package itself, or takes an old
  # build from its cache, and nothing checks that wheel. So an install takes only wheels.
  def install_pip_args(hashes: false, sources: hashes)
    return resource[:pip_args] unless resource[:wheel_dir]

    args = local_only_args(resource[:pip_args]) + ['--no-index', '--find-links', resource[:wheel_dir]] + built_wheels_args(hashes)
    # With --no-binary, the user does not want a wheel, and wheel_dir can have one for another venv
    return args if sources || args.any? { |a| a.start_with?('--no-binary') }

    args + ['--only-binary', ':all:']
  end

  # Wheels that build_wheel made from source archives. They are not in wheel_dir itself: pip
  # prefers a wheel, and an install with hashes would then fail on a hash that is not the same.
  def built_wheels_dir
    File.join(resource[:wheel_dir], '.built')
  end

  def built_wheels_args(hashes)
    (!hashes && File.directory?(built_wheels_dir)) ? ['--find-links', built_wheels_dir] : []
  end

  # Pure: args without `--no-index` and without the source options and their values
  def local_only_args(args)
    split_args(args, self.class::PIP_SOURCE_OPTIONS).last - ['--no-index']
  end

  # Pure: [args that are one of `options` with their values, all other args]. Each option
  # takes a value. pip accepts `--opt value`, `--opt=value`, `-o value`, `-ovalue`, and a long
  # option cut short (`--extra-index`), so each of these forms counts.
  def split_args(args, options)
    take_value = false
    args.partition do |arg|
      if take_value
        take_value = false
        true
      else
        name, value = option_and_value(arg, options)
        take_value = !name.nil? && value.nil?
        !name.nil?
      end
    end
  end

  # Pure: [the full name of the option that `arg` is, its value if `arg` has it] or nil
  def option_and_value(arg, options)
    if arg.start_with?('--')
      given, value = arg.split('=', 2)
      found = options.include?(given) ? [given] : options.select { |o| o.start_with?('--') && given.length > 2 && o.start_with?(given) }
      (found.size == 1) ? [found.first, value] : nil
    elsif arg.match?(%r{\A-[a-zA-Z]}) && options.include?(arg[0, 2])
      [arg[0, 2], (arg.length > 2) ? arg[2..] : nil]
    end
  end

  # Pure: the package sources of pip_args as `--option value` pairs with full option names
  def source_pairs(args)
    names = { '-i' => '--index-url', '-f' => '--find-links' }
    pending = nil
    split_args(args, self.class::PIP_SOURCE_OPTIONS).first.each_with_object([]) do |arg, pairs|
      if pending
        pairs << pending << arg
        pending = nil
      else
        name, value = option_and_value(arg, self.class::PIP_SOURCE_OPTIONS)
        name = names.fetch(name, name)
        value.nil? ? (pending = name) : (pairs << name << value)
      end
    end
  end

  # Make sure wheel_dir has every file that `pip install <targets>` needs. `hashes`: does pip
  # check a hash for each package?
  # 1. Offline first: if pip can resolve from the wheels in wheel_dir, there is nothing to
  #    do, and no network is used.
  # 2. If only the build of a source archive is missing, pip resolves from wheel_dir too.
  # 3. Otherwise pip resolves with the index (pip_args).
  # For 2 and 3, pip writes a report with the URL and hash of each file. FETCH_SCRIPT stores
  # the missing files, and a wheel is built from each source archive.
  def fill_wheel_dir(targets, pip, hashes:)
    wheel_dir = resource[:wheel_dir]
    resolve = pip + ['install', '--dry-run', '--quiet'] + targets
    remove_damaged_wheels unless hashes

    if command_ok?(resolve + install_pip_args(hashes: hashes))
      Puppet.debug("Python venv #{venv_path}: all packages are in #{wheel_dir}")
      return
    end

    report = File.join(venv_dir, '.wheel_report.json')
    begin
      unless !hashes && source_without_wheel? && command_ok?(resolve + install_pip_args(sources: true) + ['--report', report])
        use_resolver_pip(pip)
        resolve_with_index(resolve + resource[:pip_args] + ['--find-links', wheel_dir] + built_wheels_args(hashes) + ['--report', report])
      end
      result = store_files(report)
    ensure
      File.delete(report) if File.exist?(report)
    end

    # pip compares the hash of the file that it installs, and a local wheel has another one
    return if hashes

    Array(result['sources']).each { |source| build_wheel(source, pip) }
  end

  # Has wheel_dir a source archive that no wheel was built from? A run stopped before the build,
  # or the user put it there. A wrong answer is no fault: it costs or saves one try to resolve.
  def source_without_wheel?
    names = ->(dir) { File.directory?(dir) ? Dir.children(dir).reject { |f| f.start_with?('.') } : [] }
    key = ->(name, version) { "#{name}-#{version}".downcase.gsub(%r{[-_.]+}, '-') }
    built = names.call(built_wheels_dir).map { |f| key.call(*f.split('-').first(2)) }
    sources = names.call(resource[:wheel_dir]).reject { |f| f.end_with?('.whl') }
    sources.any? { |f| !built.include?(key.call(*f.sub(%r{\.(zip|tgz|tar(\.\w+)?)\z}, '').rpartition('-').values_at(0, 2))) }
  end

  # There is no hash for a wheel that was built here, and pip prefers it to the source archive. So
  # a damaged one would stop each later run. Without it, the wheel is built again.
  def remove_damaged_wheels
    return unless File.directory?(built_wheels_dir) && Dir.children(built_wheels_dir).any?

    Array(run_fetch(built_wheels_dir, '--built')['damaged']).each do |wheel|
      Puppet.warning("Python venv #{venv_path}: #{wheel} in #{built_wheels_dir} is damaged. It is deleted, and built again")
      File.delete(File.join(built_wheels_dir, wheel))
    end
  end

  # Run the fetch step for a pip report, or for --pip. It creates wheel_dir when necessary.
  # Raises when a file is missing after it.
  def store_files(report)
    wheel_dir = resource[:wheel_dir]
    result = run_fetch(wheel_dir, report)
    { 'downloaded' => 'downloaded', 'cached' => 'copied from the pip cache' }.each do |key, text|
      names = Array(result[key])
      Puppet.notice("Python venv #{venv_path}: #{text} #{names.size} files to #{wheel_dir}: #{names.join(', ')}") unless names.empty?
    end
    return result if result['ok']

    raise (result['refused'] ? self.class::RefusedError : self.class::DownloadError),
          "Failed to download packages to #{wheel_dir}: #{format_errors(result)}; " \
          'complete files are kept, and the download continues at the next run'
  end

  # Build a wheel from a source archive in wheel_dir, and store it there. To install a
  # source archive, pip needs its build requirements (for example `setuptools`), which
  # are not in wheel_dir. pip prefers the wheel, so a later install needs no network and
  # no build. pip takes the build requirements from the index.
  # As with a download, the file gets its name in wheel_dir only when it is complete.
  def build_wheel(source, pip)
    wheel_dir = resource[:wheel_dir]
    tmp = File.join(wheel_dir, '.incoming', 'build')
    remove_path(tmp) # from an interrupted run
    FileUtils.mkdir_p(tmp)

    index_args = split_args(resource[:pip_args], self.class::PIP_SOURCE_OPTIONS + self.class::PIP_CONNECTION_OPTIONS).first
    index_args << '--no-index' if resource[:pip_args].include?('--no-index') # then the build requirements are in the sources too
    execute(pip + ['wheel', '--quiet', '--no-deps', '--wheel-dir', tmp, *index_args, '--find-links', wheel_dir, File.join(wheel_dir, source)],
            failonfail: true, combine: true)
    wheel = Dir.children(tmp).find { |f| f.end_with?('.whl') }
    raise Puppet::Error, "Failed to build a wheel from #{source}: pip made no wheel" unless wheel

    built = File.join(tmp, wheel)
    File.chmod(0o644, built)
    result = run_fetch(built, "--source=#{File.join(wheel_dir, source)}")
    unless result['ok']
      # pip has this wheel in its cache too, and would install it in the next run without a build
      execute(pip + ['cache', 'remove', wheel.delete_suffix('.whl')], failonfail: false, combine: true)
      raise self.class::DownloadError, "Failed to build a wheel from #{source}: #{format_errors(result)}; the source archive is kept, and the next run builds again"
    end
    File.open(built, File::RDONLY, &:fsync)
    FileUtils.mkdir_p(built_wheels_dir)
    File.rename(built, File.join(built_wheels_dir, wheel))
    fsync_dir(built_wheels_dir)
    Puppet.notice("Python venv #{venv_path}: built #{wheel} from #{source} in #{built_wheels_dir}")
  rescue Puppet::ExecutionFailure => e
    # The message has the command line, and that can have the login of an index
    raise self.class::DownloadError, "Failed to build a wheel from #{source}: #{mask_login(e.message)}; the source archive is kept, and the next run builds again"
  ensure
    remove_path(tmp)
  end

  # Does pip check a hash for each package? One `--hash` in a file is sufficient.
  def hash_checking?(files)
    resource[:pip_args].include?('--require-hashes') ||
      files.any? { |f| requirements_text(f).match?(%r{(\A|\s)--(hash|require-hashes)\b}) }
  end

  # Before the index is used: renew a pip that downloads whole files to resolve. When the index
  # refuses it, continue with the old pip, as each later run gets the same answer. A network
  # failure stops the run: the next one continues the small download of pip, and the old pip
  # would download the large files without that.
  def use_resolver_pip(pip)
    wanted = self.class::RESOLVER_PIP
    return if pip_at_least?(pip, wanted)

    refused = nil
    begin
      renew_pip(pip)
    rescue self.class::RefusedError => e
      refused = " (#{e.message})"
    end
    return if pip_at_least?(pip, wanted)

    Puppet.warning("Python venv #{venv_path}: no pip #{wanted} or newer for this python#{refused}. To resolve a file that has no metadata " \
                   'on the index, pip downloads it completely, and that download does not continue after a network failure')
  end

  # The bundled pip, or the pip in a copy of an old venv, can be too old: then renew it first
  def require_pip_for_wheel_dir(pip)
    min = self.class::MIN_PIP_FOR_WHEEL_DIR
    return if pip_at_least?(pip, min)

    # Offline first: a pip wheel in wheel_dir needs no index
    begin
      upgrade_pip_from_wheel_dir(pip) if pip_in_wheel_dir?
    rescue Puppet::ExecutionFailure => e
      # The index cannot help on a full disk
      raise Puppet::Error, "Failed to upgrade pip in #{venv_dir}: #{mask_login(e.message)}" if disk_full?(e)

      Puppet.debug("Python venv #{venv_path}: no usable pip in #{resource[:wheel_dir]} (#{mask_login(e.message)})")
    end
    return if pip_at_least?(pip, min)

    renew_pip(pip)
    return if pip_at_least?(pip, min)

    raise self.class::DownloadError, "wheel_dir needs pip #{min} or newer in #{venv_dir}, found #{pip_version(pip) || 'no pip version'}"
  end

  def pip_at_least?(pip, min)
    version = pip_version(pip)
    !version.nil? && Puppet::Util::Package.versioncmp(version, min) >= 0
  end

  def pip_version(pip)
    execute(pip + ['--version'], failonfail: false, combine: false).to_s[%r{\Apip (\d+(\.\d+)*)}, 1]
  end

  def command_ok?(cmd)
    execute(cmd, failonfail: false, combine: true).exitstatus == 0
  end

  # `fast-deps` makes pip read the metadata of a wheel with HTTP Range requests when the
  # index has no metadata file for it (PEP 658), so a large wheel is not downloaded only
  # to resolve it. All large downloads then go through FETCH_SCRIPT, which continues
  # after a network failure.
  # If resolution fails (for example on a network failure), the resource fails and the
  # next run resolves again: this step moves little data. pip downloads whole files
  # without `fast-deps`, and such a download does not continue at the next run. Thus it
  # is used only when this pip does not know the feature, and with a warning.
  def resolve_with_index(cmd)
    output = execute(cmd + ['--use-feature=fast-deps'], failonfail: false, combine: true)
    return if output.exitstatus == 0

    unless output.to_s.include?('--use-feature: invalid choice')
      raise self.class::DownloadError, "Failed to resolve requirements for #{venv_path}: #{output.to_s.strip}; " \
                           'the next run resolves again'
    end

    Puppet.warning("Python venv #{venv_path}: this pip has no fast-deps feature. To resolve a file that has no " \
                   'metadata on the index, pip downloads it completely, and that download does not continue after a network failure')
    execute(cmd, failonfail: true, combine: true)
  rescue Puppet::ExecutionFailure => e
    raise self.class::DownloadError, "Failed to resolve requirements for #{venv_path}: #{mask_login(e.message)}"
  end

  # Run FETCH_SCRIPT with the venv interpreter. Never raises; returns a Hash with 'ok'.
  def run_fetch(wheel_dir, report)
    cmd = [python_venv_path, '-I', '-c', self.class::FETCH_SCRIPT, wheel_dir, report, pip_cert.to_s]
    # Not in argv: the URLs can have a login, and Puppet logs the command
    environment = { 'PYTHON_VENV_SOURCES' => JSON.generate(source_pairs(resource[:pip_args])) }
    environment['PYTHON_VENV_NO_INDEX'] = '1' if resource[:pip_args].include?('--no-index')
    output = execute(cmd, failonfail: false, combine: false, custom_environment: environment)
    result = JSON.parse(output.to_s)
    return { 'ok' => false, 'errors' => ['wheel fetch produced no result'] } unless result.is_a?(Hash)

    result['ok'] = false unless output.exitstatus == 0
    result
  rescue StandardError => e
    { 'ok' => false, 'errors' => ["wheel fetch could not run: #{e.message}"] }
  end

  # The CA file given to pip (`--cert <file>` or `--cert=<file>` in pip_args), or nil
  def pip_cert
    args = resource[:pip_args]
    index = args.index('--cert')
    return args[index + 1] if index

    args.map { |a| a[%r{\A--cert=(.+)\z}, 1] }.compact.first
  end

  def pip_install_requirements(files, use_cache, pip)
    cmd = pip + ['install']
    files.each { |f| cmd << '-r' << f }
    cmd += install_pip_args(hashes: resource[:wheel_dir] ? hash_checking?(files) : false)
    cmd << '--no-cache-dir' unless use_cache || cmd.include?('--no-cache-dir')

    Puppet.info("Executing pip install: #{mask_login(cmd.join(' '))}")

    begin
      output = execute(cmd, failonfail: true, combine: true)
      Puppet.debug("Pip install output: #{output}")
    rescue Puppet::ExecutionFailure => e
      raise Puppet::Error, "Failed to install requirements in #{venv_path}: #{mask_login(e.message)}"
    end
  end

  # Wait until everything written so far reaches the disk.
  # `sync -f` (syncfs) limits it to the venv's filesystem; plain `sync` is the fallback.
  def flush_to_disk
    execute(['sync', '-f', venv_dir], failonfail: true, combine: true)
  rescue Puppet::ExecutionFailure
    begin
      execute(['sync'], failonfail: true, combine: true)
    rescue Puppet::ExecutionFailure => e
      raise Puppet::Error, "Failed to flush #{venv_path} to disk: #{e.message}"
    end
  end

  def write_state(expected, result, base_python = resolved_base_python)
    state = {
      'format' => self.class::STATE_FORMAT,
      'inputs' => expected,
      'interpreter' => {
        'python' => result['python'],
        'executable' => result['executable'],
        'base_executable' => base_python,
      },
      'distributions' => result['distributions'],
      'unhashed' => result['unhashed'] || {},
      'files' => result['files'],
    }
    legacy = Array(result['legacy'])
    unless legacy.empty?
      Puppet.warning("Python venv #{venv_path}: no hashes for #{legacy.join(', ')} (egg-info): only the presence and the size of the files are checked")
    end
    write_file_durably(requirements_state_file, JSON.pretty_generate(state) + "\n")
    Puppet.debug("Saved requirements state: #{state.inspect}")
  end

  # Write to a temp file, fsync it, rename over the target, fsync the directory. Raises when the
  # file does not have the content: pip takes an empty list of requirements as a success.
  def write_file_durably(path, content)
    tmp = "#{path}.tmp.#{Process.pid}"
    File.open(tmp, File::WRONLY | File::CREAT | File::TRUNC, 0o644) do |f|
      f.write(content)
      f.flush
      f.fsync
    end
    raise Puppet::Error, "#{path} does not have the text that was written to it" unless File.binread(tmp) == content.b

    File.rename(tmp, path)
    fsync_dir(File.dirname(path))
  ensure
    File.delete(tmp) if tmp && File.exist?(tmp)
  end

  def fsync_dir(dir)
    File.open(dir, File::RDONLY, &:fsync)
  end

  def format_errors(result)
    errors = Array(result['errors'])
    return 'unknown error' if errors.empty?

    count = result['error_count'] || errors.size
    shown = errors.first(5).join('; ')
    (count > 5) ? "#{shown}; ... (#{count} errors total)" : shown
  end

  # Log what changed in the declared inputs
  def log_input_changes(expected_state, actual_state)
    Puppet.info("Python venv #{venv_path}: Changes detected")

    keys = (expected_state.keys + actual_state.keys).uniq
    keys.each do |key|
      expected_value = expected_state[key]
      actual_value = actual_state[key]
      next if expected_value == actual_value

      if key.start_with?('file:')
        file_path = key.sub('file:', '')
        file_list_key = "file_list:#{file_path}"
        if expected_value.nil?
          Puppet.info("  - Requirements file removed: #{file_path}")
        elsif expected_state[file_list_key] && actual_state[file_list_key]
          log_requirement_list_changes("Requirements file: #{file_path}", expected_state[file_list_key], actual_state[file_list_key])
        else
          Puppet.info("  - Requirements file changed: #{file_path}")
        end
      elsif key == 'individual_requirements'
        log_requirement_list_changes('Individual requirements',
                                     expected_state['individual_requirements_list'] || [],
                                     actual_state['individual_requirements_list'] || [])
      elsif key == 'system_site_packages'
        Puppet.info("  - system_site_packages changed: #{actual_value.inspect} => #{expected_value.inspect}")
      end
    end
  end

  # Common method to log changes between two requirement lists
  def log_requirement_list_changes(label, expected_list, actual_list)
    # Convert to sets for comparison
    expected_set = Set.new(expected_list)
    actual_set = Set.new(actual_list)

    added = expected_set - actual_set
    removed = actual_set - expected_set

    # Detect version changes (same package, different version)
    changed = []
    added.each do |new_req|
      new_pkg = parse_package_name(new_req)
      removed.each do |old_req|
        old_pkg = parse_package_name(old_req)
        if old_pkg == new_pkg
          changed << [old_req, new_req]
          break
        end
      end
    end

    # Remove changed items from added/removed sets
    changed.each do |old_req, new_req|
      added.delete(new_req)
      removed.delete(old_req)
    end

    Puppet.info("  - #{label} changed:")
    added.each { |req| Puppet.info("      + #{mask_login(req)}") }
    removed.each { |req| Puppet.info("      - #{mask_login(req)}") }
    changed.each { |old_req, new_req| Puppet.info("      ~ #{mask_login(old_req)} => #{mask_login(new_req)}") }
  end

  # A requirement line can have a URL with a login. Log messages go to the Puppet report.
  def mask_login(line)
    line.gsub(%r{://[^/\s]+@}, '://****@')
  end

  # Parse package name from requirement string (e.g., "httpx==1.0.0" => "httpx")
  def parse_package_name(requirement)
    # Handle common requirement specifiers: ==, >=, <=, >, <, !=, ~=
    requirement.split(%r{[=<>!~]+}).first.strip.downcase
  end
end
