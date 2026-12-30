#!/usr/bin/env python3
"""End-to-end fuzz test of python_venv on a disk that loses data: real puppet, python and pip.

  empty  one written file is empty, and the write reported success. The test takes each kind of
         file that a run writes, not each file.
  power  the power goes off at a random write, or just after the run. Files that are not on the
         disk yet (fsync, sync) are empty after that, but not always all of them.

After each fault, the test looks at the venv with its own check. It does not use the check of the
module:

  SUCCESS   a run that reports success gives the declared packages, with each file complete
  WORKS     after another end of the run, the old venv or the new one is complete
  CONVERGES the next run without a fault repairs everything, and the run after it changes nothing

Needs network for pip and setuptools from PyPI, and a C compiler:

  docker run --rm -v "$PWD:/app" -w /app <image with puppet + python3-venv + gcc> \\
    spec/e2e/lossy_disk.py [--shard 1/4] [--power 40] [--seed 1] [--keep-going]
"""
import argparse, base64, collections, functools, hashlib, http.server, json, os, random, re, shutil
import subprocess, sys, tarfile, tempfile, threading, zipfile

HERE = os.path.dirname(os.path.realpath(__file__))
MODULE = os.path.dirname(os.path.dirname(HERE))
NAMES = ['app', 'lib', 'srconly']
# Broken rules that the module has now: (rule, path of the empty file, reason)
KNOWN = [
    ('SUCCESS', r'/bin/\w+-run(\.relocate\.tmp)?$', 'pip takes the hash of a script from the disk, so RECORD has the hash of the empty script'),
    ('SUCCESS', r'/bin/(activate\.(csh|fish)|Activate\.ps1)(\.relocate\.tmp)?$', 'no RECORD has these files, and sh does not use them'),
    ('SUCCESS', r'/tmp/pip-[^/]+/srconly/', 'the source was empty when pip built the wheel, so the wheel has the hash of the empty file'),
    ('CONVERGES', r'/incremental-\w+\.copying/lib/[^/]+/site-packages/pip/', 'pip in the copy does not work, and only an install counts as an attempt'),
]


class Broken(Exception):
    pass


class Index:
    """A local index: app 1 and 2, lib 1, srconly 1 (only a source archive), pip and setuptools."""

    def __init__(self, work):
        self.root = os.path.join(work, 'www', 'simple')
        self.files = {}  # {(name, version): {path in site-packages: content}}
        for name, version in ('app', '1'), ('app', '2'), ('lib', '1'):
            self.wheel(name, version)
        self.source('srconly', '1')
        tools = os.path.join(work, 'tools')
        subprocess.run([sys.executable, '-m', 'venv', tools], check=True)
        for name in 'pip', 'setuptools':
            folder = self.folder(name)
            subprocess.run([os.path.join(tools, 'bin', 'pip'), '--quiet', 'download', '--no-deps', '--dest', folder, name], check=True)
        pip = os.listdir(self.folder('pip'))[0]
        with zipfile.ZipFile(os.path.join(self.folder('pip'), pip)) as z:
            self.files['pip', pip.split('-')[1]] = {n: z.read(n) for n in z.namelist() if not n.endswith('RECORD')}
        for name in os.listdir(self.root):
            links = ['<a href="%s#sha256=%s">%s</a>' % (f, digest(os.path.join(self.root, name, f)), f) for f in sorted(os.listdir(self.folder(name)))]
            with open(os.path.join(self.root, name, 'index.html'), 'w') as page:
                page.write('\n'.join(links))
        handler = functools.partial(Quiet, directory=os.path.dirname(self.root))
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.url = 'http://127.0.0.1:%d/simple' % server.server_address[1]

    def folder(self, name):
        path = os.path.join(self.root, name)
        os.makedirs(path, exist_ok=True)
        return path

    def wheel(self, name, version):
        info = '%s-%s.dist-info/' % (name, version)
        files = {'%s/__init__.py' % name: 'from .data import VERSION\n', '%s/data.py' % name: 'VERSION = %r\n\n\ndef main():\n    print(VERSION)\n' % version,
                 '%s/empty.py' % name: '',  # an empty file is not always a fault
                 info + 'METADATA': 'Metadata-Version: 2.1\nName: %s\nVersion: %s\n' % (name, version),
                 info + 'WHEEL': 'Wheel-Version: 1.0\nGenerator: x\nRoot-Is-Purelib: true\nTag: py3-none-any\n',
                 info + 'entry_points.txt': '[console_scripts]\n%s-run = %s.data:main\n' % (name, name)}
        with zipfile.ZipFile(os.path.join(self.folder(name), '%s-%s-py3-none-any.whl' % (name, version)), 'w') as z:
            for path, text in files.items():
                z.writestr(path, text)
            rows = ['%s,sha256=%s,%d' % (path, record_hash(text.encode()), len(text)) for path, text in files.items()]
            z.writestr(info + 'RECORD', '\n'.join(rows + [info + 'RECORD,,', '']))
        self.files[name, version] = {path: text.encode() for path, text in files.items()}

    def source(self, name, version):
        text = {'setup.py': 'from setuptools import setup; setup(name=%r, version=%r, packages=[%r])\n' % (name, version, name),
                'PKG-INFO': 'Metadata-Version: 1.0\nName: %s\nVersion: %s\n' % (name, version),
                name + '/__init__.py': 'VERSION = %r\n' % version}
        with tempfile.TemporaryDirectory() as tmp:
            top = os.path.join(tmp, '%s-%s' % (name, version))
            for path, content in text.items():
                os.makedirs(os.path.dirname(os.path.join(top, path)), exist_ok=True)
                with open(os.path.join(top, path), 'w') as f:
                    f.write(content)
            with tarfile.open(os.path.join(self.folder(name), '%s-%s.tar.gz' % (name, version)), 'w:gz') as t:
                t.add(top, os.path.basename(top))
        self.files[name, version] = {name + '/__init__.py': text[name + '/__init__.py'].encode()}


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


def record_hash(content):
    return base64.urlsafe_b64encode(hashlib.sha256(content).digest()).rstrip(b'=').decode()


def digest(path):
    with open(path, 'rb') as f:
        return hashlib.sha256(f.read()).hexdigest()


class Lab:
    def __init__(self, work):
        self.work = work
        self.disk = os.path.join(work, 'disk')
        self.venv = os.path.join(self.disk, 'app', 'venv')
        self.log = os.path.join(work, 'events')
        self.library = os.path.join(work, 'lossy_disk.so')
        subprocess.run(['cc', '-shared', '-fPIC', '-O1', '-Wall', '-Werror', '-o', self.library, os.path.join(MODULE, 'spec', 'support', 'lossy_disk.c'), '-ldl'], check=True)
        os.makedirs(os.path.join(work, 'modules'))
        os.symlink(MODULE, os.path.join(work, 'modules', 'pythonvenv'))
        self.index = Index(work)
        bare = os.path.join(work, 'bare')
        subprocess.run([sys.executable, '-m', 'venv', bare], check=True)
        # The files of a venv that belong to no package, with the path of the venv as VENV
        self.core = {f: read(os.path.join(bare, f)).replace(bare.encode(), b'VENV') for f in ['pyvenv.cfg'] + ['bin/' + n for n in os.listdir(bare + '/bin') if n.startswith(('activate', 'Activate'))]}

    def clear(self):
        shutil.rmtree(self.disk, ignore_errors=True)
        for folder in 'app', 'tmp', 'cache':
            os.makedirs(os.path.join(self.disk, folder))

    def save(self, name):
        subprocess.run(['cp', '-a', self.disk, os.path.join(self.work, name)], check=True)

    def load(self, name):
        shutil.rmtree(self.disk, ignore_errors=True)
        subprocess.run(['cp', '-a', os.path.join(self.work, name), self.disk], check=True)

    def puppet(self, declared, **fault):
        """The exit code of one run. fault: empty=<number of a write>, file=<end of a path>, or
        power=<number of a write>"""
        for path in self.log, self.log + '.count', self.log + '.chosen':
            if os.path.exists(path):
                os.remove(path)
        manifest = "python_venv { '%s': requirements => %s, wheel_dir => '%s/whls', pip_args => ['--index-url', '%s'] }" % (
            self.venv, json.dumps(['%s==%s' % p for p in sorted(declared.items())]).replace('"', "'"), self.disk, self.index.url)
        env = dict(os.environ, TMPDIR=os.path.join(self.disk, 'tmp'), PIP_CACHE_DIR=os.path.join(self.disk, 'cache'), PIP_DISABLE_PIP_VERSION_CHECK='1')
        env.update({'DISK_ROOT': self.disk + '/', 'DISK_LOG': self.log, 'LD_PRELOAD': self.library})
        env.update({'DISK_' + kind.upper(): str(number) for kind, number in fault.items()})
        command = 'DISK_MAIN=$$ exec puppet apply --detailed-exitcodes --modulepath "$0" -e "$1"'
        with open(os.path.join(self.work, 'puppet.log'), 'wb') as out:
            return subprocess.run(['sh', '-c', command, os.path.join(self.work, 'modules'), manifest], env=env, stdout=out, stderr=out, timeout=300).returncode

    def events(self):
        with open(self.log, encoding='utf-8', errors='replace') as f:
            return [line.rstrip('\n').split(' ', 3) for line in f]

    def writes(self):
        return [(int(e[1]), e[3]) for e in self.events() if e[0] == 'W']

    def lose_unsynced(self, share, rand):
        """After a power failure: files that are not on the disk are empty. Returns their paths."""
        unsynced = set()
        for event in self.events():
            if event[0] == 'W':
                unsynced.add(int(event[2]))
            elif event[0] == 'S':
                unsynced.discard(int(event[1]))
            else:
                unsynced.clear()
        lost = []
        for folder, _, names in os.walk(self.disk):
            for path in sorted(os.path.join(folder, n) for n in names):
                if not os.path.islink(path) and os.stat(path).st_ino in unsynced and rand.random() < share:
                    os.truncate(path, 0)
                    lost.append(path)
        return lost

    def problem(self, declared):
        """None when the venv has exactly the declared packages, and each file is complete"""
        python = os.path.join(self.venv, 'bin', 'python')
        try:
            real = os.path.realpath(self.venv)
            for name, content in self.core.items():
                found = re.sub(rb'[^\s"\'()=]*/app/(\.venv\.builds/[\w.-]+|venv)', b'VENV', read(os.path.join(real, name)))
                if normal(found) != normal(content):
                    return '%s is not correct (%d bytes)' % (name, len(found))
            show = 'import json, importlib.metadata as m, sysconfig as s; print(json.dumps([s.get_path("purelib"), {d.metadata["Name"]: d.version for d in m.distributions()}]))'
            done = subprocess.run([python, '-I', '-c', show], capture_output=True, timeout=60)
            if done.returncode != 0:
                return 'python does not work: %s' % done.stderr.decode()[-200:]
            site, found = json.loads(done.stdout)
            packages = {n: v for n, v in found.items() if n in NAMES}
            if packages != declared:
                return 'the packages are %s' % packages
            for name, version in list(declared.items()) + [('pip', found.get('pip'))]:
                # A pip of python (not from the index) has no known files
                for path, content in self.index.files.get((name, version), {}).items():
                    if read(os.path.join(site, path)) != content:
                        return '%s of %s is not correct' % (path, name)
            scripts = [os.path.join(self.venv, 'bin', n + '-run') for n in declared if n != 'srconly']
            for command in [[python, '-I', '-m', 'pip', '--version'], [os.path.join(self.venv, 'bin', 'pip'), '--version']] + [[s] for s in scripts]:
                done = subprocess.run(command, capture_output=True, timeout=60)
                if done.returncode != 0:
                    return '%s does not work: %s' % (command[-2:], done.stderr.decode()[-200:])
        except (OSError, ValueError) as e:
            return repr(e)
        return None

    def clean_runs(self, declared):
        """CONVERGES"""
        code = self.puppet(declared)
        if code not in (0, 2) or self.problem(declared):
            raise Broken('CONVERGES: the next run gives exit code %d, %s' % (code, self.problem(declared) or 'and the venv is correct'))
        if self.puppet(declared) != 0:
            raise Broken('CONVERGES: the second run changes something again')

    def check(self, code, before, declared):
        now = self.problem(declared)
        if code in (0, 2) and now:
            raise Broken('SUCCESS: exit code %d, but %s' % (code, now))
        if code not in (0, 2) and now and before and self.problem(before):
            raise Broken('WORKS: exit code %d, and the old venv does not work: %s' % (code, self.problem(before)))


def read(path):
    with open(path, 'rb') as f:
        return f.read()


def normal(text):
    """Without the lines that name the program that made the venv, and the name in the prompt"""
    return re.sub(rb'(?m)^(command|executable|home) = .*$|\((VENV|venv|bare|[\w.-]+)\) |"\((venv|bare|[\w.-]+)\) "|VIRTUAL_ENV_PROMPT.*$', b'', text)


def kind_of(path, disk):
    """The same text for files that the same code writes"""
    path = os.path.relpath(path, disk)
    path = re.sub(r'\.venv\.builds/[^/]+', '<build>', path)
    if '/__pycache__/' in path:
        return '<build> *.pyc' if '<build>' in path else 'tmp *.pyc'
    package = re.search(r'site-packages/(pip|setuptools|pkg_resources|_distutils_hack)/', path)
    if package:
        return '%s: %s *%s' % (path.split('/')[0], package.group(1), os.path.splitext(path)[1])
    if path.startswith('tmp/'):
        return 'tmp *' + os.path.splitext(path)[1]
    return re.sub(r'\d+(\.\d+)*|[0-9a-f]{16,}', '#', re.sub(r'cache/.*', 'cache/*', path))


def choose(numbers, count, rand):
    """The first number, and a random choice of the others"""
    return (numbers[:1] + rand.sample(numbers[1:], min(max(count - 1, 0), len(numbers) - 1)))[:count]


SCENARIOS = {  # the packages before, and the declared ones
    'first install': ({}, {'app': '1', 'lib': '1', 'srconly': '1'}),
    'upgrade': ({'app': '1', 'lib': '1', 'srconly': '1'}, {'app': '2', 'lib': '1', 'srconly': '1'}),
    'removal': ({'app': '1', 'lib': '1', 'srconly': '1'}, {'app': '1', 'srconly': '1'}),
}


def main():
    options = argparse.ArgumentParser()
    options.add_argument('--shard', default='1/1', help='run part i of n')
    options.add_argument('--each', type=int, default=2, help='the number of files for each kind')
    options.add_argument('--power', type=int, default=40, help='the number of power failures for each scenario')
    options.add_argument('--seed', type=int, default=1)
    options.add_argument('--scenario', action='append', choices=list(SCENARIOS))
    options.add_argument('--keep-going', action='store_true', help='show all broken rules, not only the first one')
    args = options.parse_args()
    shard, shards = map(int, args.shard.split('/'))
    work = tempfile.mkdtemp(prefix='lossy.')
    lab = Lab(work)
    lab.clear()
    lab.save('none')
    old = SCENARIOS['upgrade'][0]
    if lab.puppet(old) != 2 or lab.problem(old):
        sys.exit('the first venv: %s\n%s' % (lab.problem(old), read(work + '/puppet.log').decode()[-3000:]))
    lab.save('old')

    results = collections.Counter()
    faults = []
    for scenario in args.scenario or SCENARIOS:
        before, declared = SCENARIOS[scenario]
        base = 'old' if before else 'none'
        lab.load(base)
        code = lab.puppet(declared)
        if code != 2 or lab.problem(declared):
            sys.exit('%s without a fault: exit code %d, %s\n%s' % (scenario, code, lab.problem(declared), read(work + '/puppet.log').decode()[-3000:]))
        writes = lab.writes()
        kinds = collections.defaultdict(list)
        for number, path in writes:
            kinds[kind_of(path, lab.disk)].append(number)
        rand = random.Random('%d %s' % (args.seed, scenario))
        walks = [('empty', number, kind) for kind, numbers in sorted(kinds.items()) for number in choose(numbers, args.each, rand)]
        walks += [('power', rand.randint(1, len(writes)), '') for _ in range(args.power)] + [('power', 0, 'after the run')]
        print('%s: %d files written, %d kinds, %d faults' % (scenario, len(writes), len(kinds), len(walks)), flush=True)
        for number, (fault, write, kind) in enumerate(walks):
            if number % shards != shard - 1:
                continue
            lab.load(base)
            lost = ''
            code = lab.puppet(declared, **{fault: write})
            try:
                if fault == 'power' and (code == -9 or write == 0):
                    rand = random.Random('%d %s %d' % (args.seed, scenario, number))
                    files = lab.lose_unsynced(rand.choice([0.1, 0.5, 1]) if write else 1, rand)
                    lost = '%d files lost, such as %s' % (len(files), sorted({kind_of(f, lab.disk) for f in files})[:4])
                else:
                    lost = 'empty: %s' % next((p for n, p in lab.writes() if n == write), 'no file')
                log = read(work + '/puppet.log').decode(errors='replace')
                lab.check(code, before, declared)
                lab.clean_runs(declared)
                results['%s, exit code %d' % (fault, code)] += 1
            except Broken as e:
                rule = str(e).split(':')[0]
                reasons = [reason for r, path, reason in KNOWN if r == rule and re.search(path, lost)]
                if reasons:
                    results['known, %s: %s' % (rule, reasons[0])] += 1
                    continue
                results['BROKEN %s' % rule] += 1
                faults.append(e)
                print('BROKEN %s, %s at write %d (%s)\n  %s\n  %s\n  %s' % (scenario, fault, write, kind, e, lost, '\n  '.join(log.splitlines()[-4:])[:1500]), flush=True)
                if not args.keep_going:
                    break
    print('; '.join('%s: %d' % r for r in sorted(results.items())))
    shutil.rmtree(work, ignore_errors=True)
    sys.exit(1 if faults else 0)


if __name__ == '__main__':
    main()
